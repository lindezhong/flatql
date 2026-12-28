-- Domains (PostgreSQL's CREATE DOMAIN: typecmds.c, domains.c, typcache.c): a named type
-- over a base type, with a DEFAULT, a collation and constraints (NOT NULL, CHECKs of
-- VALUE). A domain is of a database, as its tables are; a column declared with its name
-- stores the base type's values (catalog.lua Catalog:domain), and every value written to
-- it, or cast to it, passes its constraints and its base domains' (M.check).
--
-- Unlike PostgreSQL, which names a type by its oid, flatql's texts name it: a column's type
-- in flatql.columns, a domain's base in flatql.domains, a CAST in a view, a trigger, a
-- CHECK, a DEFAULT or a routine, a routine's parameters. RENAME TO changes them all; DROP is
-- refused while a text names it.
local E = require("flatql.error")
local T = require("flatql.types")
local assertion = require("flatql.assertion")
local catalog = require("flatql.catalog")
local collation = require("flatql.collation")
local constraint = require("flatql.constraint")
local declare = require("flatql.declare")
local parser = require("flatql.parser")
local planner = require("flatql.planner")
local storage = require("flatql.storage")
local xmlschema = require("flatql.xmlschema")

local NULL = T.NULL
local lower = catalog.lower

local M = {}

-- The columns of flatql.domains and flatql.domain_constraints.
local D = { schema = 1, name = 2, type = 3, collation = 4, default = 5 }
local K = { schema = 1, domain = 2, name = 3, type = 4, sql = 5, validated = 6 }
M.D, M.K = D, K

-- Type names flatql gives a meaning of its own (types.lua) or will: a domain may not take
-- them, since a declared type is not qualified (PostgreSQL finds pg_catalog's first).
local BUILTIN = {}
for w in
  (
    "int integer smallint bigint int2 int4 int8 tinyint mediumint real float float4 float8 "
    .. "double numeric decimal text varchar char character clob blob any boolean bool json "
    .. "jsonb date time timetz timestamp timestamptz interval serial bigserial smallserial "
    .. "serial2 serial4 serial8"
  ):gmatch("%S+")
do
  BUILTIN[w] = true
end

M.BUILTIN = BUILTIN

-- A domain of a database: TEMP's, then the current database's, without one named.
local function schemas(session, schema)
  if schema then
    return { session.dbs:need_database(schema) }
  end
  return { "temp", session.dbs.current }
end

local function row_in(d, sc, lname)
  for _, row in ipairs(d.catalog.rows.domains) do
    if row[D.schema] == sc and lower(tostring(row[D.name])) == lname then
      return row
    end
  end
  return nil
end

---A domain named so: { schema (the session's name of its database), d, sc, row }, or nil.
---@param session table
---@param schema string?
---@param name string
---@return table?
local function lookup(session, schema, name)
  local ln = lower(name)
  for _, sch in ipairs(schemas(session, schema)) do
    local d, sc = session.dbs:unit_of(sch)
    local row = d.catalog and row_in(d, sc, ln)
    if row then
      return { schema = sch, d = d, sc = sc, row = row }
    end
  end
  return nil
end

local function need(session, schema, name)
  local x = lookup(session, schema, name)
  if not x then
    if BUILTIN[lower(name)] then
      E.raise("ERROR", "%s is not a domain", name) -- typecmds.c checkDomainOwner
    end
    E.raise("ERROR", 'type "%s" does not exist', name)
  end
  return x
end

local function writable(session, schema)
  if session.dbs.readonly or session.dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
end

-- The schemas whose objects may name a domain of sc without its database: its own, and
-- TEMP's for main's (Catalog:domain_row).
local function near(sc, s)
  return s == sc or (sc == "main" and s == "temp")
end

-- Whether is(t) holds for a type, or for one that its elements or its fields are of, at any depth,
-- or that they refer to, unless only values count (values).
local function mentions(typename, is, values)
  while type(typename) == "string" and T.collection_type(typename) do
    typename = T.collection_type(typename)
  end
  local ty = type(typename) == "string" and T.row_type(typename)
  for _, t in ipairs(ty and ty.types or {}) do
    if mentions(t, is, values) then
      return true
    end
  end
  local ref = not ty and type(typename) == "string" and T.ref_type(typename)
  return not ty and not (ref and values) and is(ref and ref.of or typename)
end

M.mentions = mentions

-- A type with those in it renamed by fn (nil: as it is), the scopes of references by scoped (false:
-- none).
local function retyped(typename, fn, scoped)
  local of, max, kind = T.collection_type(typename)
  if of then
    return retyped(of, fn, scoped) .. " " .. kind .. (max and ("[%d]"):format(max) or "")
  end
  local ty = T.row_type(typename)
  if ty then
    local types = {}
    for i, t in ipairs(ty.types) do
      types[i] = retyped(t, fn, scoped)
    end
    return T.make_row_type(ty.names, types).name
  end
  local ref = T.ref_type(typename)
  if ref then
    local scope = ref.scope
    if scope and scoped then
      scope = scoped(scope) or nil
    end
    return T.make_ref_type(fn(ref.of) or ref.of, scope)
  end
  return fn(typename) or typename
end

M.retyped = retyped

---The type of a column of a table of the database home as LIKE declares it in the database schema:
---a domain, a distinct or a structured type of another database with that before its name; those of
---another directory cannot be named: a domain gives way to its base type.
---@param session table
---@param typename string
---@param home string
---@param schema string
---@return string
function M.liked(session, typename, home, schema)
  local d, sc = session.dbs:unit_of(schema)
  local from, inner = session.dbs:unit_of(home)
  if not (d.catalog and from.catalog) then
    return typename
  end
  return retyped(typename, function(t)
    local row, distinct = from.catalog:domain_row(inner, t)
    if not row then
      return xmlschema.liked(from.catalog, inner, t, from == d and sc or nil)
    elseif from == d and d.catalog:domain_row(sc, t) == row then
      return nil
    elseif from == d then
      return row[1] .. "." .. row[2]
    elseif distinct then
      E.raise("ERROR", 'type "%s" is of another database', t)
    end
    return M.liked(session, tostring(row[3]), home, schema)
  end)
end

-- Whether a type is the one of the domain's row or has it in it.
local function made_of(cat, schema, typename, row)
  return mentions(typename, function(t)
    return cat:domain_row(schema, t) == row
  end)
end

-- The rows of flatql.columns declared with the domain's row, or with a type that has it in it.
-- deep: or with a structured type whose values may have it in an attribute: the type's, those
-- of the types it is under, those of its subtypes.
local function column_users(d, row, deep)
  local cat, out = d.catalog, {}
  local seen = {}
  local function within(schema, typename)
    return mentions(typename, function(t)
      local r, distinct = cat:domain_row(schema, t)
      if r == row then
        return true
      end
      if not (deep and distinct) or seen[r] then
        return false
      end
      seen[r] = true
      for _, u in ipairs(require("flatql.structured").family(cat, r)) do
        for _, a in ipairs(require("flatql.structured").attributes(u) or {}) do
          if within(u[1], a.type) then
            return true
          end
        end
      end
      return false
    end, deep)
  end
  for _, c in ipairs(cat.rows.columns) do
    seen = {}
    if within(c[1], c[5]) then
      out[#out + 1] = c
    end
  end
  return out
end

-- Those of column_users but a typed table's columns, which go with their type's attribute.
local function own_columns(d, row)
  local out = {}
  for _, c in ipairs(column_users(d, row)) do
    local def = d.catalog:def(c[1], c[2])
    out[#out + 1] = not (def and def.of_type) and c or nil
  end
  return out
end

-- The domains over the domain's row.
local function domain_users(d, row)
  local cat, out = d.catalog, {}
  for _, r in ipairs(cat.rows.domains) do
    if r ~= row and made_of(cat, r[D.schema], r[D.type], row) then
      out[#out + 1] = r
    end
  end
  return out
end

-- The structured types with an attribute of the type of the row, or of one that has it in it, or a
-- method with a parameter or a result of it.
local function attribute_users(d, row)
  local cat, out = d.catalog, {}
  for _, r in ipairs(cat.rows.types) do
    local types = r ~= row and require("flatql.method").types_of(r) or {}
    for _, a in ipairs(r ~= row and require("flatql.structured").attributes(r) or {}) do
      types[#types + 1] = a.type
    end
    for _, t in ipairs(types) do
      if made_of(cat, r[1], t, row) then
        out[#out + 1] = r
        break
      end
    end
  end
  return out
end

-- The domain and the domains over it, at any depth (each once).
local function chain(d, row)
  local out, seen = { row }, { [row] = true }
  local k = 1
  while out[k] do
    for _, r in ipairs(domain_users(d, out[k])) do
      if not seen[r] then
        seen[r], out[#out + 1] = true, r
      end
    end
    k = k + 1
  end
  return out
end

-- The SQL texts that may name a type of a database: { t, row, col, text, full (a whole
-- statement, else an expression), label, near (whether without the database's name) }.
local function texts(d, sc)
  local cat, out = d.catalog, {}
  local function add(t, row, col, full, label)
    local v = row[col]
    if type(v) == "string" then
      local x = { t = t, row = row, col = col, text = v, full = full, label = label }
      x.near = near(sc, row[1])
      out[#out + 1] = x
    end
  end
  for _, r in ipairs(cat.rows.tables) do
    if r[3] == "view" or r[3] == "trigger" or r[3] == "matview" then
      local what = r[3] == "matview" and "materialized view" or r[3]
      add("tables", r, 6, true, what .. " " .. r[2])
    end
  end
  for _, r in ipairs(cat.rows.columns) do
    add("columns", r, 7, false, "default value for column " .. r[4] .. " of table " .. r[2])
    add("columns", r, 13, false, "column " .. r[4] .. " of table " .. r[2])
  end
  for _, r in ipairs(cat.rows.constraints) do
    if r[4] == "c" then
      add("constraints", r, 5, false, "constraint on table " .. r[2])
    end
  end
  for _, r in ipairs(cat.rows.indexes) do
    add("indexes", r, 9, false, "index " .. r[4])
  end
  for _, r in ipairs(cat.rows.index_columns) do
    add("index_columns", r, 9, false, "index " .. r[3])
  end
  for _, r in ipairs(cat.rows.domains) do
    add("domains", r, D.default, false, "type " .. r[2])
  end
  for _, r in ipairs(cat.rows.domain_constraints) do
    add("domain_constraints", r, K.sql, false, "constraint " .. r[3] .. " of type " .. r[2])
  end
  for _, r in ipairs(cat.rows.assertions) do
    add("assertions", r, 3, false, "assertion " .. r[2])
  end
  for _, r in ipairs(cat.rows.routines) do
    add("routines", r, 9, true, r[3] .. " " .. r[2] .. "()")
  end
  return out
end

M.texts = texts

-- What names a type in a parsed text, by where it does: a CAST, a routine's parameter or
-- column, JSON_TABLE's column; JSON's RETURNING; a function's RETURNS.
local NAMES = { tytok = "type", returning_tok = "returning", returns_tok = "returns" }

M.NAMES = NAMES

-- The places in a text that name the type (lname, of the database sc): { pos, stop, quoted }
-- in the text, the last first, each with its token (tok), and whether it has the database's
-- name (at, as written), or the type that has it in it (typename) and what is it there (is);
-- second, the text parsed. calls(node): whether a call is of the type's function.
local function casts_in(x, sc, lname, calls)
  if not lower(x.text):find(lname, 1, true) then
    return {}
  end
  local ok, tree = pcall(function()
    if x.full then
      return parser.parse(x.text)[1]
    end
    return parser.parse("SELECT " .. x.text)[1].columns[1].expr
  end)
  if not ok then
    return {}
  end
  local offset = x.full and 0 or #"SELECT "
  local found, seen = {}, {}
  local function is(t)
    t = lower(t)
    return t == lower(sc) .. "." .. lname or t == lname and x.near
  end
  local function walk(node)
    seen[node] = true
    local called = calls and (node.tok or node.method_tok)
    if called and calls(node) then
      local place = { pos = called.pos - offset, stop = called.stop - offset }
      place.tok, place.quoted, found[#found + 1] = called, called.quoted, place
    end
    for at, name in pairs(NAMES) do
      local tok = node[at]
      local typename = tok and type(node[name]) == "string" and lower(node[name])
      local far = typename == lower(sc) .. "." .. lname
      if typename and (far or typename == lname and x.near) then
        local place = { pos = tok.pos - offset, stop = tok.stop - offset, quoted = tok.quoted }
        place.tok, place.at = tok, far and node[name]:sub(1, #sc) or nil
        found[#found + 1] = place
      elseif typename and mentions(node[name], is) then
        local place = { pos = tok.pos - offset, stop = tok.stop - offset, tok = tok, is = is }
        place.typename = node[name]
        found[#found + 1] = place
      end
    end
    for _, v in pairs(node) do
      if type(v) == "table" and getmetatable(v) == nil and not seen[v] then
        walk(v)
      end
    end
  end
  walk(tree)
  table.sort(found, function(a, b)
    return a.pos > b.pos
  end)
  return found, tree
end

-- The texts that name any of the domains' rows: { x, toks }. calls(node, sc): as casts_in's, in an
-- object of the database sc.
local function cast_users(d, sc, rows, calls)
  local out = {}
  for _, x in ipairs(texts(d, sc)) do
    for _, row in ipairs(rows) do
      local toks, tree =
        casts_in(x, row[D.schema], lower(tostring(row[D.name])), calls and function(node)
          return calls(node, x.row[1])
        end)
      if #toks > 0 then
        out[#out + 1] = { x = x, toks = toks, row = row, tree = tree }
      end
    end
  end
  return out
end

---Refuse a name a table, a view or a domain would take from a domain of its database
---(PostgreSQL: a table's and a view's row type is a type of their name).
---@param session table
---@param schema string
---@param name string
function M.refuse_name(session, schema, name)
  local d, sc = session.dbs:unit_of(schema)
  if d.catalog and row_in(d, sc, lower(name)) then
    E.raise("ERROR", 'type "%s" already exists', name)
  end
end

-- Whether a name is taken from a new domain (or a renamed one) of a database: flatql's
-- types, an extension's, a domain's, a table's or a view's (their row types), and a type
-- a column or a domain of the database already declares (it would become the domain's).
-- distinct: a distinct type's name (distinct.lua), which a table may have too.
local function taken(session, schema, d, sc, name, distinct)
  local ln = lower(name)
  local function is_name(t)
    return type(t) == "string" and lower(t) == ln
  end
  if BUILTIN[ln] or row_in(d, sc, ln) then
    return true
  end
  for _, row in ipairs(d.catalog.rows.types) do
    if row[1] == sc and lower(tostring(row[2])) == ln then
      return true
    end
  end
  local types = d.catalog.types
  if types and types.resolve(name) then
    return true
  end
  if not distinct and pcall(session.dbs.find, session.dbs, schema, name) then
    return true
  end
  for _, c in ipairs(d.catalog.rows.columns) do
    if near(sc, c[1]) and type(c[5]) == "string" and mentions(c[5], is_name) then
      return true
    end
  end
  for _, r in ipairs(d.catalog.rows.domains) do
    if near(sc, r[D.schema]) and mentions(tostring(r[D.type]), is_name) then
      return true
    end
  end
  return false
end

M.taken = taken

-- The definition VALUE is a column of, in a domain's CHECKs.
local function value_def(sc, base, coll, types)
  local col = {
    name = "VALUE",
    type = base,
    affinity = T.affinity(base),
    collation = coll,
    notnull = false,
    pk = 0,
  }
  local xt = types and types.resolve(base)
  if xt then
    col.xtype, col.affinity = xt, xt.affinity
  end
  -- A name no table has: VALUE is not qualified (typecmds.c: no table references).
  return { schema = sc, name = "\0", columns = { col }, by_name = { value = 1 }, indexes = {} }
end

-- The CHECKs of VALUE compiled ({ name, sql, expr?, schema: the session's name of the
-- domain's database }): fn(v) gives the name of the first that fails. Whether one has a
-- subquery: it is compiled for the catalogs as they are (Dbs:generation).
local function compile_checks(session, def, list)
  local fns, any = {}, false
  for i, c in ipairs(list) do
    local e, sub = planner.parse_check(c.sql)
    if sub then
      any = true
      local f
      assertion.apart(session, function() -- not of the statement's WITH, NEW, parameters
        f = planner.subquery_check(session, def, c.schema, { sql = c.sql })
      end, session.runs)
      fns[i] = function(row)
        local v = f(row)
        return v ~= NULL and T.truth(v) == false and c.name or nil
      end
    else
      local check = { name = c.name, sql = c.sql, schema = c.schema, expr = c.expr or e }
      fns[i] = planner.checks(session, def, { check })
    end
  end
  return function(v)
    local row = { v }
    for _, fn in ipairs(fns) do
      local bad = fn(row, true)
      if bad then
        return bad
      end
    end
  end,
    any
end

-- A domain's CHECKs compiled, kept with it.
local function checks_of(session, dom)
  local fn = dom.check_fn
  if
    not fn
    or dom.check_east ~= T.east
    or (dom.check_gen and dom.check_gen ~= session.dbs:generation())
  then
    local dbs, schema = session.dbs, dom.schema
    if dbs.catalog:domain(schema, dom.name) ~= dom then
      for _, a in ipairs(dbs.attached) do
        if a.dbs.catalog and a.dbs.catalog:domain(schema, dom.name) == dom then
          schema = a.name
        end
      end
    end
    local list = {}
    for i, c in ipairs(dom.checks) do
      -- (a TEMP domain's base may be main's)
      local at = c.schema == dom.schema and schema or c.schema
      list[i] = { name = c.name, sql = c.sql, schema = at }
    end
    local sub
    local def = value_def(dom.schema, dom.base, dom.collation)
    fn, sub = compile_checks(session, def, list)
    dom.check_fn, dom.check_gen = fn, sub and session.dbs:generation() or nil
    dom.check_east = T.east
  end
  return fn
end

---A value made one of a domain (domains.c domain_check): its NOT NULL, then its CHECKs
---(a base domain's first); a CHECK that gives NULL passes. Of an array, a multiset or a row with
---domains in it: each element and field, NULLs too, as in PostgreSQL.
---@param session table
---@param dom table Catalog:domain's
---@param v any
---@param valid boolean? whether its XML values are known to be valid by their types' schemas
function M.check(session, dom, v, valid)
  if dom.structured then
    dom = require("flatql.structured").actual(dom, v)
  elseif dom.source then
    M.check(session, dom.source, v, valid)
  end
  if dom.xmlschema then
    if v ~= NULL and not valid then
      require("flatql.xmlvalid").check(dom.xmlschema, v)
    end
  elseif dom.checked and v ~= NULL then
    ---@cast v table
    for i = 1, v.n do
      local of = dom.fields and dom.fields[i] or not dom.fields and dom.element
      if of then
        M.check(session, of, v[i], valid)
      end
    end
  end
  if v == NULL and dom.notnull then
    local about = { domain = dom, name = dom.notnull_name }
    constraint.fail(about, "domain %s does not allow null values", dom.name)
  end
  if dom.checks[1] then
    local bad = checks_of(session, dom)(v)
    if bad then
      local about = { domain = dom, name = bad }
      constraint.fail(about, 'value for domain %s violates check constraint "%s"', dom.name, bad)
    end
  end
end

-- fn(x) for each XML type of a schema in a type, whether there is one.
local function each_schema(dom, fn)
  if dom.xmlschema then
    fn(dom.xmlschema)
    return true
  end
  local any = false
  for _, of in pairs(dom.fields or { dom.source or dom.element }) do
    any = each_schema(of, fn) or any
  end
  return any
end

-- A value with its XML values of such types as XMLVALIDATE gives them.
local function validated(dom, v)
  if v == NULL then
    return v
  elseif dom.xmlschema then
    return require("flatql.xmlvalid").validate(require("flatql.xmlvalid").of_type(dom.xmlschema), v)
  elseif dom.source then
    return validated(dom.source, v)
  end
  local out = v
  for i = 1, v.n do
    local of = dom.fields and dom.fields[i] or not dom.fields and dom.element
    local x = v[i]
    if of and each_schema(of, function() end) then
      x = validated(of, x)
    end
    if not rawequal(x, v[i]) then
      if out == v then
        out = setmetatable({}, getmetatable(v))
        for k, y in pairs(v) do
          out[k] = y
        end
      end
      out[i] = x
    end
  end
  return out
end

---What makes a value of its base type one of a domain by CAST: checked, and an XML value with what
---validation by its type's schema adds (9075-14 6.5 GR 3 b).
---@param session table
---@param dom table
---@return fun(v: any): any
function M.caster(session, dom)
  local valid = not dom.structured and each_schema(dom, require("flatql.xmlvalid").of_type)
  return function(v)
    if valid then
      v = validated(dom, v)
    end
    M.check(session, dom, v, valid)
    return v
  end
end

---What names a domain, in any database: texts, then the columns and domains of it, which a
---CHECK of theirs may name too. Each { unit, row, schema, label, drop }, for callers.drop. A
---distinct type's also what calls its function (distinct.lua): calls(node, home).
---@param session table
---@param x table { d, sc, row }
---@param calls (fun(node: table, home: string?): boolean)?
---@param word string? the function's name
---@return table[]
function M.uses(session, x, calls, word)
  local callers, dbs = require("flatql.callers"), session.dbs
  local d, out, seen = x.d, {}, {}
  local dom = d.catalog:domain(x.sc, tostring(x.row[D.name]))
  local function look(o, tree)
    local home, found = o.schema ~= "temp" and o.schema or nil, false
    callers.each_node(tree, function(node)
      for at, name in pairs(NAMES) do
        if not found and node[at] and type(node[name]) == "string" then
          found = mentions(node[name], function(t)
            return M.of_cast(session, t, node.home or home) == dom
          end)
        end
      end
      found = found or calls ~= nil and calls(node, home)
    end)
    seen[o.row] = seen[o.row] or {} -- (a row may have two texts)
    if found and not seen[o.row][o.label] then
      seen[o.row][o.label], out[#out + 1] = true, o
    end
  end
  callers.each_object(session, tostring(x.row[D.name]), look)
  if word and word ~= lower(tostring(x.row[D.name])) then
    callers.each_object(session, word, look)
  end
  local function add(row, label, drop)
    local schema = dbs:name_of(d, row[1])
    out[#out + 1] = { unit = d, row = row, schema = schema, label = label, drop = drop }
  end
  for _, r in ipairs(require("flatql.typedtable").of(d.catalog, { [x.row] = true })) do
    local names = { { name = r[2] } }
    if r[3] ~= "view" then -- (a view's text names it)
      add(r, "table " .. r[2], { kind = "drop_table", name = r[2], names = names, tables = names })
    end
  end
  for _, c in ipairs(own_columns(d, x.row)) do
    local drop = { kind = "alter_table", action = "drop_column", table = c[2], column = c[4] }
    add(c, "column " .. c[4] .. " of table " .. c[2], drop)
  end
  for _, r in ipairs(domain_users(d, x.row)) do
    local drop = { kind = "drop_domain", names = { { name = r[D.name] } } }
    add(r, "type " .. r[D.name], drop)
  end
  for _, r in ipairs(attribute_users(d, x.row)) do
    local drop = { kind = "drop_type", names = { { name = r[2] } }, cascade = true }
    add(r, "type " .. r[2], drop)
  end
  for _, r in ipairs(d.catalog.rows.routines) do -- (methods, whose texts may not name their types)
    local label, names = r[3] .. " " .. r[2] .. "()", false
    for _, t in ipairs(require("flatql.method").types_in(r)) do
      names = names or made_of(d.catalog, r[1], t, x.row)
    end
    if names and not (seen[r] and seen[r][label]) and not (session.dropping or {})[r] then
      local specific = { name = require("flatql.routine").specific(r), specific = true }
      add(r, label, { kind = "drop_routine", routine = r[3], names = { specific } })
    end
  end
  for _, r in ipairs(d.catalog.rows.types) do -- (its subtypes)
    if type(r[9]) == "string" and d.catalog:domain_row(r[1], r[9]) == x.row then
      local drop = { kind = "drop_type", names = { { name = r[2] } }, cascade = true }
      add(r, "type " .. r[2], drop)
    end
  end
  return out
end

---The domain CAST(x AS name) converts to, or nil: of the database of a DEFAULT being
---computed (planner.default_value), or the object's with the CAST (home), then TEMP's; in a
---statement's own CAST TEMP's, then the current database's. A distinct type (distinct.lua)
---is found along the SQL path (sqlpath.lua), or in the database it names.
---@param session table
---@param typename any
---@param home string? the session's name of a database
---@return table?
function M.of_cast(session, typename, home)
  if type(typename) ~= "string" then
    return nil
  elseif T.row_type(typename) then
    return catalog.row_domain(typename, function(t)
      return M.of_cast(session, t, home)
    end)
  end
  local element = T.collection_type(typename)
  if element then
    local dom = M.of_cast(session, element, home)
    return dom and catalog.collection_of(dom, typename) or nil
  end
  local ref = T.ref_type(typename)
  if ref then
    -- Of the database its type is found in, a scope without another's name too.
    local dom = M.of_cast(session, ref.of, home)
    if not dom then
      return nil
    end
    ---@cast dom table
    for _, u in ipairs(require("flatql.distinct").units(session)) do
      local found = u.catalog:domain(dom.schema, dom.name)
      if found and found.key == dom.key then
        local at = ref.scope and ref.scope[1]
        local ok, d, sc = pcall(session.dbs.unit_of, session.dbs, at or dom.schema)
        local scope = ref.scope and { at and ok and d == u and sc or at, ref.scope[2] }
        return u.catalog:domain(dom.schema, T.make_ref_type(dom.name, scope))
      end
    end
    return nil
  end
  local u = session.default_unit
  if xmlschema.type_of(typename) then
    local made = u and u.d.catalog and u.d.catalog:domain(u.sc, typename)
    return made
      or xmlschema.domain(typename, home or session.dbs.current, function(clause)
        return xmlschema.find(session, clause, home)
      end)
  end
  local usercharset = require("flatql.usercharset")
  if usercharset.in_type(typename) then
    local made = u and u.d.catalog and u.d.catalog:domain(u.sc, typename)
    return made
      or usercharset.domain(typename, home or session.dbs.current, function(written)
        local x = usercharset.find(session, written, home)
        return x and x.row, x and x.d.catalog
      end)
  end
  if u and u.d.catalog then
    local dom = u.d.catalog:domain(u.sc, typename)
    if dom then
      return dom
    end
  end
  local dbs = session.dbs
  local function of(sch, name)
    local ok, d, sc = pcall(dbs.unit_of, dbs, sch)
    return ok and d.catalog and d.catalog:domain(sc, name) or nil
  end
  local path = home and require("flatql.sqlpath").of(dbs, home) or session.path
  for _, sch in ipairs(home and { home, "temp" } or { "temp", dbs.current }) do
    local dom = of(sch, typename)
    if dom and not (dom.distinct and path) then
      return dom
    end
  end
  for _, sch in ipairs(path or {}) do
    local dom = of(sch, typename)
    if dom and dom.distinct then
      return dom
    end
  end
  local at, name = catalog.type_parts(typename)
  return at and of(dbs:database(at) or at, name) or nil
end

---A type's name with a database's names a domain or a distinct type there, or it is an
---error: other types have none.
---@param session table
---@param typename string?
---@param schema string? the database of the column declared with it: only its unit's
---@param home string? the database of the routine declared with it
function M.known(session, typename, schema, home)
  if xmlschema.in_type(typename) then
    xmlschema.known(session, typename, schema)
  end
  require("flatql.usercharset").known(session, typename, schema, home)
  if type(typename) == "string" and T.ref_type(typename) then
    return require("flatql.reference").check(session, typename, schema)
  elseif type(typename) ~= "string" or T.row_type(typename) or not catalog.type_parts(typename) then
    return
  elseif not M.of_cast(session, typename) then
    E.raise("ERROR", 'type "%s" does not exist', typename)
  elseif schema then
    local d, sc = session.dbs:unit_of(schema)
    if d.catalog and not d.catalog:domain(sc, typename) then
      E.raise("ERROR", 'type "%s" is of another database', typename)
    end
  end
end

-- An extension's type, or a domain over one, is refused in an array, a multiset or a row (what).
local function refuse_extension(session, typename, what)
  local xtype = require("flatql.xtype")
  local dom = M.of_cast(session, typename)
  if
    xtype.resolve(session.realm, typename)
    or dom and not dom.key and xtype.resolve(session.realm, dom.base)
  then
    E.raise("UNSUPPORTED", "%s the type %s is not supported", what, typename)
  end
end

---The type a column, a domain or a distinct type is declared with: known, and its length or
---precision one the type has (9075-2 6.1).
---@param session table
---@param typename string?
---@param schema string? as known's
---@param own string? the name of the table being made
function M.declared(session, typename, schema, own)
  local of = typename
  while T.collection_type(of) do
    local inner, _, kind = T.collection_type(of)
    of = inner
    refuse_extension(session, of, (kind == "ARRAY" and "an array" or "a multiset") .. " of")
  end
  for _, t in ipairs((T.row_type(of) or {}).types or {}) do
    local inner = t
    while T.collection_type(inner) do
      inner = T.collection_type(inner)
    end
    refuse_extension(session, inner, "a row with a field of")
    M.declared(session, t, schema, own)
  end
  if not T.refs then
    M.known(session, typename, schema)
  else
    require("flatql.reference").check(session, typename, schema, own)
    if not T.ref_type(typename) then
      M.known(session, typename, schema)
    end
  end
  if
    type(typename) == "string" and not require("flatql.xtype").resolve(session.realm, typename)
  then
    T.check_parameters(typename)
  end
end

-- A DEFAULT's text, as a column's is kept: in parentheses unless a value; nil for NULL
-- (typecmds.c: a NULL constant is no default). Compiled first: constant, as a column's.
local function default_text(session, name, e, sql)
  if e.kind == "literal" and e.value == NULL then
    return nil
  end
  local cx = planner.context(session, nil, function()
    return NULL
  end)
  cx.default_of = name
  planner.compile(e, cx)
  return require("flatql.alter").plain_default(e) and sql or ("(" .. sql .. ")")
end

-- A name for a domain's constraint (pg_constraint.c ChooseConstraintName): d_label, else
-- with 1, 2... after it, among its database's constraints.
local function choose_name(d, sc, dname, label)
  local function used(n)
    local ln = lower(n)
    for _, r in ipairs(d.catalog.rows.domain_constraints) do
      if r[1] == sc and lower(tostring(r[K.name])) == ln then
        return true
      end
    end
    for _, r in ipairs(d.catalog.rows.constraints) do
      if r[1] == sc and type(r[3]) == "string" and lower(r[3]) == ln then
        return true
      end
    end
    return false
  end
  local base = dname .. "_" .. label
  local name, n = base, 0
  while used(name) do
    n = n + 1
    name = base .. n
  end
  return name
end

-- The constraints' rows of a domain.
local function constraints_of(d, row)
  local out = {}
  local ln = lower(tostring(row[D.name]))
  for _, r in ipairs(d.catalog.rows.domain_constraints) do
    if r[K.schema] == row[D.schema] and lower(tostring(r[K.domain])) == ln then
      out[#out + 1] = r
    end
  end
  return out
end

local function constraint_named(d, row, name)
  local ln = lower(name)
  for _, r in ipairs(constraints_of(d, row)) do
    if lower(tostring(r[K.name])) == ln then
      return r
    end
  end
  return nil
end

-- A domain's new constraint's row, its name checked or chosen (typecmds.c
-- domainAddCheckConstraint, domainAddNotNullConstraint); a CHECK compiled first.
local function constraint_row(session, d, sc, row, c)
  local dname = tostring(row[D.name])
  local name = c.name
  if name then
    if constraint_named(d, row, name) then
      E.raise("ERROR", 'constraint "%s" for domain "%s" already exists', name, dname)
    end
  else
    name = choose_name(d, sc, dname, c.kind == "n" and "not_null" or "check")
  end
  if c.kind == "c" then
    local base = d.catalog:domain(sc, dname)
    local def = value_def(sc, base and base.base or tostring(row[D.type]), base and base.collation)
    local schema = session.dbs:name_of(d, sc)
    compile_checks(session, def, { { expr = c.expr, sql = c.sql, name = name, schema = schema } })
  end
  return { sc, dname, name, c.kind, c.kind == "c" and c.sql or NULL, not c.not_valid }
end

---CREATE DOMAIN [db.]d [AS] type [COLLATE c] [DEFAULT e] [constraints] (typecmds.c
---DefineDomain): over a domain, its DEFAULT and collation unless given.
---@param session table
---@param s table
---@return integer
function M.create(session, s)
  local dbs = session.dbs
  local schema = s.schema and dbs:need_database(s.schema) or dbs.current
  dbs:holds(schema, "domain")
  local d, sc = dbs:unit_of(schema)
  if not d.catalog then
    E.raise("ERROR", "cannot create a domain in database %s", schema)
  end
  writable(session, schema)
  if taken(session, schema, d, sc, s.name) then
    E.raise("ERROR", 'type "%s" already exists', s.name)
  end
  if T.row_type(s.type) then
    E.raise("ERROR", '"%s" is not a valid base type for a domain', s.type) -- 9075-2 11.34
  end
  s.type = require("flatql.usercharset").declared(session, s.type, schema)
  M.declared(session, s.type, schema)
  if require("flatql.sequence").SERIALS[lower(s.type)] then
    E.raise("ERROR", 'type "%s" does not exist', s.type) -- PostgreSQL's serial is no type
  end
  local base = d.catalog:domain(sc, s.type)
  if base and base.distinct then
    E.raise("ERROR", '"%s" is not a valid base type for a domain', s.type)
  end
  local coll = s.collate
  if coll then
    coll = collation.check(session, coll, schema) -- no such collation sequence
  else
    coll = base and base.coll_name and collation.declared(session, base, schema)
  end
  local dflt
  if s.default then
    dflt = default_text(session, s.name, s.default, s.default_sql)
  else
    dflt = base and base.default
  end
  local row = { sc, s.name, s.type, coll or NULL, dflt or NULL }
  session.journal:push(d.catalog:insert_rows({ { "domains", row } }))
  for _, c in ipairs(s.constraints) do
    local r = constraint_row(session, d, sc, row, c)
    session.journal:push(d.catalog:insert_rows({ { "domain_constraints", r } }))
  end
  -- A comment a version without domains left (catalog.lua drop_table_comments).
  local undo = d.catalog:edit({ "comments" }, function(_, r)
    if r[1] == sc and r[3] == "domain" and lower(tostring(r[2])) == lower(s.name) then
      return false
    end
    return nil
  end)
  session.journal:push(undo)
  return 0
end

-- The session's name of the database of a column's row (a table's schema for dbs:find).
local function table_schema(session, x, c)
  if x.d == session.dbs then
    return c[1]
  end
  return x.schema
end

-- The tables with a column of the domain or of a domain over it, with their stores:
-- { schema, def, st, cids }; views and foreign tables have no rows of their own. read: the
-- stores are only read.
local function stores(session, x, rows, read)
  local by, out = {}, {}
  for _, row in ipairs(rows) do
    for _, c in ipairs(column_users(x.d, row, true)) do
      local schema = table_schema(session, x, c)
      local key = schema .. "\0" .. lower(c[2])
      local t = by[key]
      if not t then
        local ok, sch, def, st = pcall(session.dbs.find, session.dbs, schema, c[2])
        if ok and def and not def.view and not def.foreign then
          if st and not read then
            session.dbs:materialize(st)
          end
          t = { schema = sch, def = def, st = st, cids = {}, own = {} }
          by[key] = t
          out[#out + 1] = t
        end
      end
      if t then
        t.cids[#t.cids + 1] = c[3] + 1
      end
    end
  end
  return out
end

-- Whether test holds for a value of a domain of doms in v, a value of the type dom, at any depth.
local function any_value(dom, v, doms, test)
  if dom.structured then
    dom = require("flatql.structured").actual(dom, v)
  end
  if doms[dom] and test(v) then
    return true
  elseif v ~= NULL and (dom.element or dom.structured) then
    ---@cast v table
    for i = 1, v.n do
      local of = dom.fields and dom.fields[i] or not dom.fields and dom.element
      if of and any_value(of, v[i], doms, test) then
        return true
      end
    end
  end
  return false
end

-- The domain and those over it (not of arrays of it), as Catalog:domain gives them: [dom] = true.
local function over(d, row)
  local cat, list, doms = d.catalog, { row }, {}
  for _, r in ipairs(list) do
    doms[cat:domain(r[D.schema], tostring(r[D.name]))] = true
    for _, other in ipairs(cat.rows.domains) do
      if other ~= r and cat:domain_row(other[D.schema], other[D.type]) == r then
        list[#list + 1] = other
      end
    end
  end
  return doms
end

---Refuse to drop a structured type that a column of one of its supertypes has a value of, at any
---depth: nothing could read it.
---@param session table
---@param x table { d, sc, row, schema }
function M.refuse_values(session, x)
  local cat = x.d.catalog
  local dom = cat:domain(x.sc, tostring(x.row[2]))
  local above, up = {}, cat:domain_row(x.row[1], x.row[9])
  while up do
    above[#above + 1], up = up, cat:domain_row(up[1], up[9])
  end
  local function always()
    return true
  end
  for _, t in ipairs(above[1] and stores(session, x, above, true) or {}) do
    for _, row in ipairs(t.st and require("flatql.sysversion").all(t.st) or {}) do
      for _, cid in ipairs(t.cids) do
        local col = t.def.columns[cid]
        if any_value(col.domain, row[cid], { [dom] = true }, always) then
          E.raise(
            "ERROR",
            "cannot drop type %s because column %s of table %s has values of it",
            dom.name,
            col.name,
            t.def.name
          )
        end
      end
    end
  end
end

-- The rows there must pass a new constraint (typecmds.c validateDomainNotNullConstraint,
-- validateDomainCheckConstraint): those of every column of the domain and of domains over
-- it.
local function validate(session, x, c)
  local test
  if c.kind == "n" then
    test = function(v)
      return v == NULL
    end
  else
    local dom = x.d.catalog:domain(x.sc, tostring(x.row[D.name]))
    local fn = compile_checks(
      session,
      value_def(x.sc, dom.base, dom.collation),
      { { expr = c.expr, sql = c.sql, name = "c", schema = x.schema } }
    )
    test = function(v)
      return fn(v) ~= nil
    end
  end
  local doms = over(x.d, x.row)
  for _, t in ipairs(stores(session, x, chain(x.d, x.row))) do
    for _, row in ipairs(t.st and t.st.rows or {}) do
      for _, cid in ipairs(t.cids) do
        if any_value(t.def.columns[cid].domain, row[cid], doms, test) then
          constraint.fail(
            { def = t.def, column = cid, name = c.name },
            c.kind == "n" and 'column "%s" of table "%s" contains null values'
              or 'column "%s" of table "%s" contains values that violate the new constraint',
            t.def.columns[cid].name,
            t.def.name
          )
        end
      end
    end
  end
end

---The rows of every column of a domain and of domains over it pass one of its CHECKs, whose
---subquery reads a table that was written (assertion.lua), or the statement fails.
---@param session table
---@param d table the domain's unit
---@param r table the CHECK's row of flatql.domain_constraints
---@param plans table where the CHECK compiled is kept
function M.recheck(session, d, r, plans)
  local sc = r[K.schema]
  local row = d.catalog:domain_row(sc, r[K.domain])
  if not row then
    return
  end
  local schema = session.dbs:name_of(d, sc)
  local x = { d = d, sc = sc, row = row, schema = schema }
  local dom = d.catalog:domain(sc, tostring(r[K.domain]))
  local c = { sql = tostring(r[K.sql]), name = tostring(r[K.name]), schema = schema }
  local fn = plans[r] or compile_checks(session, value_def(sc, dom.base, dom.collation), { c })
  plans[r] = fn
  local doms = over(d, row)
  for _, t in ipairs(stores(session, x, chain(d, row), true)) do
    for _, values in ipairs(t.st and t.st.rows or {}) do
      for _, cid in ipairs(t.cids) do
        if any_value(t.def.columns[cid].domain, values[cid], doms, fn) then
          constraint.fail(
            { domain = dom, name = c.name },
            'value for domain %s violates check constraint "%s"',
            dom.name,
            c.name
          )
        end
      end
    end
  end
end

---A domain's CHECK with a subquery planned (alter.lua): tree its text's.
---@param session table
---@param d table
---@param r table
---@param tree table
function M.plan_check(session, d, r, tree)
  local dom = d.catalog:domain(r[K.schema], tostring(r[K.domain]))
  local def = value_def(r[K.schema], dom.base, dom.collation)
  local c = { sql = r[K.sql], expr = tree }
  planner.subquery_check(session, def, session.dbs:name_of(d, r[K.schema]), c)
end

-- A domain's NOT NULL added (SET NOT NULL, ADD [CONSTRAINT n] NOT NULL): nothing when it
-- has one (AlterDomainNotNull, AlterDomainAddConstraint).
local function add_not_null(session, x, name)
  for _, r in ipairs(constraints_of(x.d, x.row)) do
    if r[K.type] == "n" then
      return
    end
  end
  local r = constraint_row(session, x.d, x.sc, x.row, { kind = "n", name = name })
  validate(session, x, { kind = "n" })
  session.journal:push(x.d.catalog:insert_rows({ { "domain_constraints", r } }))
end

local function remove_constraint(session, x, r)
  session.journal:push(x.d.catalog:edit({ "domain_constraints" }, function(_, row)
    if row == r then
      return false
    end
    return nil
  end))
end

-- SET DEFAULT e | DROP DEFAULT (AlterDomainDefault): the catalog's only. A JSON or YAML
-- record without the key of a column of the domain read it as the old DEFAULT (design
-- 7.6): it is written with that value, as ALTER COLUMN ... SET DEFAULT does.
local function set_default(session, x, s)
  local text = NULL
  if s.action == "set_default" then
    text = default_text(session, tostring(x.row[D.name]), s.default, s.default_sql) or NULL
  end
  local tables = stores(session, x, { x.row })
  local row = x.row
  session.journal:push(x.d.catalog:edit({ "domains" }, function(_, r)
    if r == row then
      local n = { r[1], r[2], r[3], r[4], text }
      return n
    end
    return nil
  end))
  for _, t in ipairs(tables) do
    if t.st then
      local d, sc = session.dbs:unit_of(t.schema)
      local ndef = assert(d.catalog:def(sc, t.def.name))
      local map = {}
      for cid = 1, #ndef.columns do
        map[cid] = cid
      end
      local nst = storage.altered(t.st, ndef, map, nil, nil)
      for _, cid in ipairs(t.cids) do
        if not ndef.columns[cid].default_sql then
          storage.write_missing(nst, cid)
        end
      end
      session.journal:push(session.dbs:replace_store(t.schema, t.def.name, nst))
    end
  end
end

-- RENAME TO new (typecmds.c RenameType): the texts that name it changed with it. calls: of a type
-- (CREATE TYPE), as cast_users'.
local function rename(session, x, new, calls)
  local d, sc, row = x.d, x.sc, x.row
  if taken(session, x.schema, d, sc, new, calls ~= nil) then
    E.raise("ERROR", 'type "%s" already exists', new)
  end
  local old = lower(tostring(row[D.name]))
  local columns, domains = {}, {}
  -- Its new name as a type's was written: with its database's, or not.
  local function renamed(schema, typename)
    return retyped(typename, function(t)
      if d.catalog:domain_row(schema, t) ~= row then
        return nil
      end
      local at = lower(t) ~= old and catalog.type_parts(t)
      return at and at .. "." .. new or new
    end)
  end
  for _, c in ipairs(column_users(d, row)) do
    columns[c] = true
  end
  for _, r in ipairs(domain_users(d, row)) do
    domains[r] = true
  end
  local attributed = {}
  for _, r in ipairs(attribute_users(d, row)) do
    local function fn(typename)
      return renamed(r[1], typename)
    end
    attributed[r] = {
      [6] = require("flatql.structured").retyped(r, fn),
      [10] = require("flatql.method").retyped(r, fn),
    }
  end
  local constructors = {}
  if calls and type(row[6]) == "string" then
    local function fn(typename)
      return renamed(row[1], typename)
    end
    attributed[row] = { [6] = row[6], [10] = require("flatql.method").retyped(row, fn, new) }
    for _, m in ipairs(require("flatql.method").specs(row) or {}) do
      constructors[lower(m.specific)] = m.kind == "constructor" or nil
    end
  end
  -- The texts that name it, as { [row] = { [col] = text } }.
  local edits = {}
  for _, u in ipairs(cast_users(d, sc, { row }, calls)) do
    local text, places = u.x.text, {}
    for k, tok in ipairs(u.toks) do
      local quoted = tok.quoted and not tok.at
      local name = quoted and ('"' .. new:gsub('"', '""') .. '"') or catalog.quote_name(new)
      name = tok.at and catalog.quote_name(tok.at) .. "." .. name or name
      if tok.typename then
        name = retyped(tok.typename, function(t)
          local at = catalog.type_parts(t)
          if tok.is(t) then
            return (at and catalog.quote_name(at) .. "." or "") .. catalog.quote_name(new)
          end
          local r = not at and d.catalog:domain_row(sc, t) -- (a name as SQL writes it)
          return r and catalog.quote_name(t) or nil
        end)
      end
      text = text:sub(1, tok.pos - 1) .. name .. text:sub(tok.stop + 1)
      places[k] = { tok.tok, name }
    end
    edits[u.x.row] = edits[u.x.row] or {}
    if u.x.t == "routines" then
      edits[u.x.row] = require("flatql.alter").retyped_routine(u.x.text, u.tree, places)
    else
      edits[u.x.row][u.x.col] = text
    end
  end
  for _, r in ipairs(d.catalog.rows.routines) do
    if r[3] == "method" and constructors[lower(tostring(r[12]))] and r[1] == sc then
      edits[r] = edits[r] or {}
      edits[r][2] = new
    end
    for col, v in
      pairs(r[3] == "method" and require("flatql.method").retyped_row(r, function(t)
        return renamed(r[1], t)
      end) or {})
    do
      if v ~= r[col] then
        edits[r] = edits[r] or {}
        edits[r][col] = v
      end
    end
  end
  local names = { "casts", "tables", "columns", "constraints", "indexes", "index_columns" }
  local more = { "domains", "domain_constraints", "comments", "assertions", "routines", "types" }
  for _, t in ipairs(more) do
    names[#names + 1] = t
  end
  session.journal:push(d.catalog:edit(names, function(t, r)
    local n
    local function copy()
      if not n then
        n = {}
        for i = 1, #catalog.SYSTEM[t] do
          n[i] = r[i]
        end
      end
      return n
    end
    for col, text in pairs(edits[r] or {}) do
      copy()[col] = text
    end
    if t == "tables" and calls and type(r[12]) == "string" then
      copy()[12] = require("flatql.typedtable").retyped(r, function(typename)
        return renamed(r[1], typename)
      end)
    end
    if t == "columns" and columns[r] then
      copy()[5] = renamed(r[1], r[5])
    elseif t == "domains" and r == row then
      copy()[D.name] = new
    elseif t == "domains" and domains[r] then
      copy()[D.type] = renamed(r[D.schema], r[D.type])
    elseif
      t == "domain_constraints"
      and r[K.schema] == sc
      and lower(tostring(r[K.domain])) == old
    then
      copy()[K.domain] = new
    elseif t == "comments" and r[1] == sc and r[3] == "domain" and lower(tostring(r[2])) == old then
      copy()[2] = new
    elseif t == "types" and attributed[r] then
      copy()[6], copy()[10] = attributed[r][6], attributed[r][10]
    end
    if t == "types" and calls then
      if r == row then
        copy()[2] = new
      elseif type(r[9]) == "string" and d.catalog:domain_row(r[1], r[9]) == row then
        copy()[9] = renamed(r[1], r[9])
      end
    elseif calls and t == "casts" then
      copy()[2], copy()[3] = renamed(r[1], r[2]), renamed(r[1], r[3])
    end
    return n
  end))
end

---ALTER TYPE [db.]t RENAME TO new: what names it, and what calls its function or its constructor.
---@param session table
---@param x table { schema, d, sc, row, dom }
---@param new string
function M.rename_type(session, x, new)
  local distinct, structured = require("flatql.distinct"), require("flatql.structured")
  rename(session, x, new, function(node, sc)
    if node.of and node.method_kind == "constructor" then -- (CREATE CONSTRUCTOR METHOD t)
      return x.d.catalog:domain_row(sc, node.of.type) == x.row
    elseif node.kind ~= "call" or type(node.name) ~= "string" then
      return false
    elseif lower(node.name) ~= lower(x.dom.name) then
      return false
    end
    local home = sc ~= "temp" and session.dbs:name_of(x.d, sc) or nil
    local dom = distinct.called(session, node, home) or structured.called(session, node, home)
    return dom ~= nil and dom.key == x.dom.key
  end)
end

---ALTER DOMAIN [db.]d ... (typecmds.c AlterDomainDefault, AlterDomainNotNull,
---AlterDomainAddConstraint, AlterDomainDropConstraint, AlterDomainValidateConstraint;
---RenameType, RenameConstraint).
---@param session table
---@param s table
---@return integer
function M.alter(session, s)
  local x = need(session, s.schema, s.name)
  writable(session, x.schema)
  local a = s.action
  local dname = tostring(x.row[D.name])
  if a == "set_default" or a == "drop_default" then
    set_default(session, x, s)
  elseif a == "set_not_null" then
    add_not_null(session, x, nil)
  elseif a == "drop_not_null" then
    for _, r in ipairs(constraints_of(x.d, x.row)) do
      if r[K.type] == "n" then
        remove_constraint(session, x, r)
      end
    end
  elseif a == "add_constraint" then
    local c = s.constraint
    if c.kind == "n" then
      add_not_null(session, x, c.name)
    else
      local r = constraint_row(session, x.d, x.sc, x.row, c)
      if not c.not_valid then
        validate(session, x, c)
      end
      session.journal:push(x.d.catalog:insert_rows({ { "domain_constraints", r } }))
    end
  elseif a == "drop_constraint" then
    local r = constraint_named(x.d, x.row, s.constraint)
    if r then
      remove_constraint(session, x, r)
    elseif s.if_exists then
      declare.notify(
        session,
        "notice",
        'constraint "%s" of domain "%s" does not exist, skipping',
        s.constraint,
        dname
      )
    else
      E.raise("ERROR", 'constraint "%s" of domain "%s" does not exist', s.constraint, dname)
    end
  elseif a == "rename_constraint" then
    local r = constraint_named(x.d, x.row, s.constraint)
    if not r then
      E.raise("ERROR", 'constraint "%s" for domain %s does not exist', s.constraint, dname)
    end
    local other = constraint_named(x.d, x.row, s.new)
    if other and other ~= r then
      E.raise("ERROR", 'constraint "%s" for domain %s already exists', s.new, dname)
    end
    session.journal:push(x.d.catalog:edit({ "domain_constraints" }, function(_, row)
      if row == r then
        return { row[1], row[2], s.new, row[4], row[5], row[6] }
      end
      return nil
    end))
  elseif a == "validate_constraint" then
    local found = constraint_named(x.d, x.row, s.constraint)
    if not found then
      E.raise("ERROR", 'constraint "%s" of domain "%s" does not exist', s.constraint, dname)
    end
    local r = assert(found)
    if r[K.type] ~= "c" then
      E.raise(
        "ERROR",
        'constraint "%s" of domain "%s" is not a check constraint',
        s.constraint,
        dname
      )
    end
    if r[K.validated] ~= true then
      local e = parser.parse("SELECT " .. tostring(r[K.sql]))[1].columns[1].expr
      validate(session, x, { kind = "c", expr = e, sql = tostring(r[K.sql]) })
      session.journal:push(x.d.catalog:edit({ "domain_constraints" }, function(_, row)
        if row == r then
          return { row[1], row[2], row[3], row[4], row[5], true }
        end
        return nil
      end))
    end
  elseif a == "rename" then
    rename(session, x, s.new)
  end
  return 0
end

-- DROP of one domain: the columns and the domains that use it, with CASCADE (dependency.c
-- reportDependentObjects' notices); a text that names one of them keeps it.
local function drop_one(session, x, cascade, run)
  local d, sc = x.d, x.sc
  local rows = chain(d, x.row)
  local deps = {}
  for _, row in ipairs(rows) do
    if row ~= x.row then
      deps[#deps + 1] = { label = "type " .. tostring(row[D.name]) }
    end
    for _, c in ipairs(own_columns(d, row)) do
      deps[#deps + 1] = { label = "column " .. c[4] .. " of table " .. c[2], column = c }
    end
    for _, r in ipairs(attribute_users(d, row)) do
      deps[#deps + 1] = { label = "type " .. r[2], type = r }
    end
  end
  local name = tostring(x.row[D.name])
  if #deps > 0 and not cascade or #cast_users(d, sc, rows) > 0 then
    E.raise("ERROR", "cannot drop type %s because other objects depend on it", name)
  end
  if #deps == 1 then
    declare.notify(session, "notice", "drop cascades to %s", deps[1].label)
  elseif #deps > 1 then
    declare.notify(session, "notice", "drop cascades to %d other objects", #deps)
  end
  local alter = require("flatql.alter")
  for _, dep in ipairs(deps) do
    local c = dep.column
    if dep.type then
      local names = { { schema = session.dbs:name_of(d, dep.type[1]), name = dep.type[2] } }
      run({ kind = "drop_type", if_exists = true, names = names, cascade = true })
    elseif c then
      alter.run(session, {
        kind = "alter_table",
        action = "drop_column",
        schema = table_schema(session, x, c),
        table = c[2],
        column = c[4],
      })
    end
  end
  local gone, names = {}, {}
  for _, row in ipairs(rows) do
    gone[row] = true
    names[row[D.schema] .. "\0" .. lower(tostring(row[D.name]))] = true
  end
  session.journal:push(
    d.catalog:edit({ "domains", "domain_constraints", "comments" }, function(t, r)
      local drop
      if t == "domains" then
        drop = gone[r]
      elseif t == "domain_constraints" then
        drop = names[r[K.schema] .. "\0" .. lower(tostring(r[K.domain]))]
      elseif r[3] == "domain" and type(r[1]) == "string" then
        drop = names[r[1] .. "\0" .. lower(tostring(r[2]))]
      end
      if drop then
        return false
      end
      return nil
    end)
  )
end

---DROP DOMAIN [IF EXISTS] [db.]d, ... [CASCADE | RESTRICT] (typecmds.c, dropcmds.c).
---@param session table
---@param s table
---@param run fun(s: table)
---@return integer
function M.drop(session, s, run)
  for _, n in ipairs(s.names) do
    local x = lookup(session, n.schema, n.name)
    if not x then
      if not s.if_exists then
        need(session, n.schema, n.name)
      end
      declare.notify(session, "notice", 'type "%s" does not exist, skipping', n.name)
    else
      writable(session, x.schema)
      drop_one(session, x, s.cascade, run)
    end
  end
  return 0
end

---A domain named so, for COMMENT ON DOMAIN and obj_description: { schema, d, sc, row },
---raising when there is none (raise false: nil).
---@param session table
---@param schema string?
---@param name string
---@param raise boolean?
---@return table?
function M.find(session, schema, name, raise)
  if raise == false then
    return lookup(session, schema, name)
  end
  return need(session, schema, name)
end

return M
