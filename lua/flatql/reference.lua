-- Reference types (the standard's S041, S043; 9075-2 4.9, 6.20 to 6.23): a value of REF(person)
-- names a row of a table of the type person, by what its self-referencing column has. With a scope,
-- REF(person) SCOPE people, r->name is that row's column and DEREF(r) the row as a person.
--
-- To the rest of flatql REF(person) is a distinct type (distinct.lua) with ref set, whose source
-- type is what CREATE TYPE person says references are made of: integers (REF IS SYSTEM GENERATED,
-- the default), a type (REF USING varchar(10)), or attributes (REF FROM (a, b): the value of one,
-- a JSON array of several). It has no row in the catalog: Catalog:domain describes it from the row
-- of the structured type (M.describe). Its scope is in its designator, so that whatever an
-- expression's type goes through keeps it: values of two scopes together have none (9.5 SR 3 k).
--
-- r->a is made the subquery the standard says it is (6.21 SR 6), when it is compiled: M.arrow.
local E = require("flatql.error")
local T = require("flatql.types")
local overload = require("flatql.overload")

local NULL = T.NULL
local lower = string.lower
local M = {}

local REFERENCE = 13 -- the place in a row of flatql.types

local function quoted(name)
  return '"' .. name:gsub('"', '""') .. '"'
end

-- The type as the catalog has it ----------------------------------------------------------

---How the references to a type are made, of a row of flatql.types: { using = a type }, { from = {
---attributes } }, {} (by the system); false when it is none of them.
---@param row table
---@return table|false
function M.representation(row)
  local v = row[REFERENCE]
  if type(v) ~= "string" then
    return (v == nil or v == NULL) and {} or false
  end
  local using = v:match("^USING (.+)$")
  if using then
    local to_ref, to_type
    using = using:gsub(" CAST TO REF (%S+)", function(n)
      to_ref = n
      return ""
    end)
    using = using:gsub(" CAST TO TYPE (%S+)", function(n)
      to_type = n
      return ""
    end)
    return { using = using, to_ref = to_ref, to_type = to_type }
  end
  local tree = v:match("^FROM (.+)$")
  tree = tree and require("flatql.jsonvalue").parse(tree, true)
  if not tree or tree.t ~= "a" then
    return false
  end
  local from = {}
  for i = 1, tree.n or #tree do
    from[i] = tree[i].v
  end
  return from[1] and { from = from } or false
end

---What flatql.types has for the options of CREATE TYPE.
---@param s table the parser's: reference { using?, from? }, to_ref, to_type
---@return any
function M.written(s)
  local r = s.reference or {}
  if r.using then
    return "USING "
      .. r.using
      .. (s.to_ref and " CAST TO REF " .. s.to_ref or "")
      .. (s.to_type and " CAST TO TYPE " .. s.to_type or "")
  elseif r.from then
    local tree = { t = "a", n = #r.from }
    for i, a in ipairs(r.from) do
      tree[i] = { t = "s", v = a }
    end
    return "FROM " .. require("flatql.jsonvalue").encode(tree, true)
  end
  return NULL
end

-- The rows of a structured type and of those above it, the farthest first.
local function chain(cat, row)
  local out, seen = {}, {}
  while row and not seen[row] do
    seen[row] = true
    table.insert(out, 1, row)
    row = type(row[9]) == "string" and cat:domain_row(row[1], row[9]) or nil
  end
  return out
end

-- Whether a database has a table: asked of its rows, for a table's definition describes the types
-- of its columns.
local function has_table(cat, schema, name)
  for _, r in ipairs(cat.rows.tables) do
    if r[1] == schema and lower(tostring(r[2])) == lower(name) then
      return true
    end
  end
  return false
end

---What Catalog:domain gives for REF(t) [SCOPE s], r of T.ref_type; nil when t is no structured type
---of the database.
---@param cat table
---@param schema string
---@param r table
---@return table?
function M.describe(cat, schema, r)
  local row, distinct = cat:domain_row(schema, r.of)
  if not (row and distinct and type(row[6]) == "string") then
    return nil
  end
  local rows = chain(cat, row)
  local rep = M.representation(rows[1]) or {}
  local path = {}
  for i, u in ipairs(rows) do
    path[i] = { key = cat:type_key(u), schema = u[1], name = u[2] }
  end
  local base = rep.using or "INTEGER"
  if rep.from then
    base = "TEXT"
    for _, a in ipairs(#rep.from == 1 and require("flatql.structured").attributes(rows[1]) or {}) do
      if lower(a.name) == lower(rep.from[1]) then
        local dom = cat:domain(rows[1][1], a.type)
        base = dom and dom.base or a.type
      end
    end
  end
  local scope
  if r.scope then
    local at, name = r.scope[1], r.scope[2]
    if not at then
      at = schema
      if schema == "temp" and not has_table(cat, "temp", name) then
        at = "main"
      end
    end
    scope = { schema = at, name = name }
  end
  local key = "REF(" .. path[#path].key .. ")"
  local dom = {
    schema = row[1],
    name = T.make_ref_type(r.of, r.scope),
    base = base,
    notnull = false,
    checks = {},
    distinct = true,
    ref = true,
    key = scope and key .. "\2" .. lower(scope.schema .. "." .. scope.name):gsub(" ", "\3") or key,
    path = path,
    cat = cat,
    of = row[2],
    scope = scope,
    rep = rep,
  }
  dom.plain = scope and cat:domain(row[1], T.make_ref_type(row[2])) or dom
  local up = rows[#rows - 1]
  dom.super = up and cat:domain(up[1], T.make_ref_type(up[2])) or nil
  if rep.using then
    -- (the names of the two functions are each type's own: 11.51 SR 8 h, j)
    dom.to_distinct = lower(rows[#rows] == rows[1] and rep.to_ref or row[2])
    dom.to_source = lower(rep.to_type or require("flatql.distinct").source_name(rep.using))
  end
  return dom
end

---The nearest reference type two are both subtypes of, its scope theirs when it is the same: its
---designator, nil when they are of two families.
---@param x table
---@param y table
---@return string?
function M.supertype(x, y)
  local n = 0
  while x.path[n + 1] and y.path[n + 1] and x.path[n + 1].key == y.path[n + 1].key do
    n = n + 1
  end
  if n == 0 then
    return nil
  end
  local dom = x.plain
  while #dom.path > n do
    dom = dom.super
  end
  local a, b = x.scope, y.scope
  if a and b and lower(a.schema .. "." .. a.name) == lower(b.schema .. "." .. b.name) then
    local p = dom.path[n]
    dom = x.cat:domain(p.schema, T.make_ref_type(p.name, { a.schema, a.name })) or dom
  end
  return overload.key(dom)
end

---Whether a value of a reference type goes where one of another is: that one's referenced type is a
---supertype (9075-2 4.9.1), whatever their scopes; how many types it is above.
---@param from table
---@param to table
---@return integer?
function M.above(from, to)
  local p = from.path[#to.path]
  return p and p.key == to.path[#to.path].key and #from.path - #to.path or nil
end

-- The scoped table ------------------------------------------------------------------------

---A typed table's self-referencing column (11.3 SR 11 c), nil without one: { name, generation }.
---@param def table
---@return table?
function M.self_column(def)
  if def.view then
    local shape = def.of_type and require("flatql.typedview").shape(def)
    return shape and { name = shape.columns[1].name, generation = shape.generation } or nil
  end
  local c = def.of_type and def.columns[1]
  if not c or not c.domain or not c.domain.ref then
    return nil
  end
  for _, a in ipairs(def.of_attributes) do
    if lower(a.name) == lower(c.name) then
      return nil
    end
  end
  return {
    name = c.name,
    generation = c.identity and "SYSTEM GENERATED" or c.generated and "DERIVED" or "USER GENERATED",
  }
end

---The table in a reference type's scope: the session's name of its database, its definition, its
---self-referencing column.
---@param session table
---@param dom table
---@return string schema
---@return table def
---@return table column
function M.table_of(session, dom)
  local scope = dom.scope
  for _, u in ipairs(require("flatql.distinct").units(session)) do
    if u.catalog == dom.cat then
      local def = u.catalog:def(scope.schema, scope.name)
      if not def then
        E.raise("ERROR", "no such table: %s", scope.name)
      end
      local column = M.self_column(def)
      if column and def.view then
        def = require("flatql.typedview").shape(def)
      end
      local of = column and def.columns[1].domain
      if not column or not of or of.path[#of.path].key ~= dom.path[#dom.path].key then
        E.raise("ERROR", "table %s is no table of the type %s with references", def.name, dom.of)
      end
      return session.dbs:name_of(u, scope.schema), def, column --[[@as table]]
    end
  end
  E.raise("ERROR", "no such table: %s", scope.name)
  error("unreachable")
end

---A declared type's references are to structured types, their scopes to tables of these. own: the
---name of the table being made, which is its own scope.
---@param session table
---@param typename string?
---@param schema string? the database of what is declared with it
---@param own string?
function M.check(session, typename, schema, own)
  if not T.refs or type(typename) ~= "string" then
    return
  end
  local of = T.collection_type(typename)
  if of then
    return M.check(session, of, schema, own)
  end
  local row = T.row_type(typename)
  for _, t in ipairs(row and row.types or {}) do
    M.check(session, t, schema, own)
  end
  local r = T.ref_type(typename)
  if not r then
    return
  end
  local dom
  if schema then
    local d, sc = session.dbs:unit_of(schema)
    dom = d.catalog and d.catalog:domain(sc, typename)
  else
    dom = require("flatql.domain").of_cast(session, typename)
  end
  if not dom then
    local other = require("flatql.domain").of_cast(session, r.of)
    if not other then
      E.raise("ERROR", 'type "%s" does not exist', r.of)
    elseif not other.structured then
      E.raise("ERROR", "type %s is no structured type", other.name)
    end
    E.raise("ERROR", 'type "%s" is of another database', r.of)
  end
  ---@cast dom table
  if dom.scope and not (own and lower(own) == lower(dom.scope.name)) then
    M.table_of(session, dom)
  end
end

local REPRESENTS = { SMALLINT = 1, INTEGER = 1, BIGINT = 1, DECIMAL = 1, CHAR = 1, VARCHAR = 1 }
REPRESENTS.TEXT = 1

---What CREATE TYPE says of the references of a type just made (11.51 SR 8 h, i).
---@param session table
---@param s table the parser's
---@param dom table
function M.check_made(session, s, dom)
  local r = s.reference or {}
  if r.using and not REPRESENTS[overload.designator(session, r.using) or ""] then
    E.raise("ERROR", "references are not made of the type %s", r.using)
  end
  for _, n in ipairs(r.from or {}) do
    if not require("flatql.rowvalue").place(dom.ty, n) then
      E.raise("ERROR", 'attribute "%s" of type %s does not exist', n, dom.name)
    end
  end
  if s.to_ref or s.to_type then
    local ref = dom.cat:domain(dom.schema, T.make_ref_type(dom.name))
    if not ref.to_source then
      E.raise("ERROR", "references to type %s are not made of a type's values", dom.name)
    end
  end
end

-- Scopes changed ---------------------------------------------------------------------------

-- A type with the scopes that are the table (sc, name) changed: to the name new, or to none; nil
-- when it has none of them. schema: what a scope without a database's name is in.
local function rescoped(cat, typename, schema, sc, name, new)
  local hit = false
  local out = require("flatql.domain").retyped(typename, function() end, function(scope)
    local at = scope[1] or schema
    if not scope[1] and at == "temp" and sc == "main" and not has_table(cat, "temp", scope[2]) then
      at = "main"
    end
    if lower(at) ~= lower(sc) or lower(scope[2]) ~= lower(name) then
      return scope
    end
    hit = true
    return new and { scope[1], new } or nil
  end)
  return hit and out or nil
end

-- The places in an object's text (domain.lua texts) with such a scope: { token, new text }..., the
-- last first; the text parsed, and what the tokens' places are from.
local function places(cat, x, sc, name, new)
  if not lower(x.text):find("scope", 1, true) then
    return {}
  end
  local parser = require("flatql.parser")
  local ok, tree = pcall(function()
    return x.full and parser.parse(x.text)[1]
      or parser.parse("SELECT " .. x.text)[1].columns[1].expr
  end)
  local out, seen = {}, {}
  local function walk(node)
    seen[node] = true
    for at, field in pairs(require("flatql.domain").NAMES) do
      local tok = node[at]
      if tok and type(node[field]) == "string" then
        local text = rescoped(cat, node[field], x.row[1], sc, name, new)
        out[#out + 1] = text and { tok, text } or nil
      end
    end
    for _, v in pairs(node) do
      if type(v) == "table" and getmetatable(v) == nil and not seen[v] then
        walk(v)
      end
    end
  end
  if ok then
    walk(tree)
  end
  table.sort(out, function(a, b)
    return a[1].pos > b[1].pos
  end)
  return out, tree, x.full and 0 or #"SELECT "
end

---What has a table as the scope of a reference type (9075-2 11.31 SR 8, GR 4 a), the scope changed:
---the rows' new values, { [row] = { [column] = value } }, and what the first is but for the
---table's own columns, nil without one. new: the table's new name; nil: no scope.
---@param d table
---@param sc string
---@param name string
---@param new string?
---@return table edits
---@return string? user
function M.scoped(d, sc, name, new)
  local cat, edits, user = d.catalog, {}, nil
  if not T.refs then
    return edits, nil
  end
  local function edit(row, col, v, label)
    edits[row] = edits[row] or {}
    edits[row][col] = v
    user = user or label
  end
  local function changed(schema)
    local hit = false
    return function(typename)
      local t = type(typename) == "string" and rescoped(cat, typename, schema, sc, name, new)
      hit = hit or t ~= nil and t ~= false
      return t or typename
    end, function()
      return hit
    end
  end
  for _, r in ipairs(cat.rows.columns) do
    local t = type(r[5]) == "string" and rescoped(cat, r[5], r[1], sc, name, new)
    local own = r[1] == sc and lower(tostring(r[2])) == lower(name)
    if t then
      edit(r, 5, t, not own and ("column %s of table %s"):format(r[4], r[2]) or nil)
    end
  end
  local method = require("flatql.method")
  for _, r in ipairs(cat.rows.types) do
    if type(r[6]) == "string" then
      local fn, hit = changed(r[1])
      local attributes, methods = require("flatql.structured").retyped(r, fn), method.retyped(r, fn)
      if hit() then
        edit(r, 6, attributes, "type " .. r[2])
        edit(r, 10, methods)
      end
    end
  end
  for _, r in ipairs(cat.rows.casts) do
    for col = 2, 3 do
      local t = rescoped(cat, tostring(r[col]), r[1], sc, name, new)
      if t then
        edit(r, col, t, "a cast")
      end
    end
  end
  for _, x in ipairs(require("flatql.domain").texts(d, sc)) do
    local found, tree, offset = places(cat, x, sc, name, new)
    if found[1] and x.t == "routines" then
      ---@cast tree table
      for col, v in pairs(require("flatql.alter").retyped_routine(x.text, tree, found)) do
        edit(x.row, col, v, x.label)
      end
    elseif found[1] then
      local text = x.text
      for _, p in ipairs(found) do
        local from, stop = p[1].pos - offset, p[1].stop - offset
        text = text:sub(1, from - 1) .. p[2] .. text:sub(stop + 1)
      end
      edit(x.row, x.col, text)
    end
    if x.t == "tables" and type(x.row[12]) == "string" then -- (a view of a type's columns)
      local own = edits[x.row] and edits[x.row][x.col] or x.text
      local hit = false
      local text = require("flatql.typedview").rescoped(own, function(scope)
        local t = rescoped(cat, T.make_ref_type("x", scope), x.row[1], sc, name, new)
        if not t then
          return scope
        end
        hit = true
        return (T.ref_type(t) or {}).scope
      end)
      if hit then
        local mine = x.row[1] == sc and lower(x.row[2]) == lower(name)
        edit(x.row, x.col, text, not mine and x.label or nil)
      end
    end
  end
  for _, r in ipairs(cat.rows.routines) do
    if r[3] == "method" then
      local fn, hit = changed(r[1])
      local values = method.retyped_row(r, fn)
      for col, v in pairs(hit() and values or {}) do
        edit(r, col, v, "method " .. r[2])
      end
    end
  end
  return edits, user
end

---Write what M.scoped gives.
---@param session table
---@param d table
---@param edits table
function M.write(session, d, edits)
  if not next(edits) then
    return
  end
  local SYSTEM = require("flatql.catalog").SYSTEM
  local names = { "casts", "tables", "columns", "constraints", "indexes", "index_columns" }
  for _, t in ipairs({ "domains", "domain_constraints", "assertions", "routines", "types" }) do
    names[#names + 1] = t
  end
  session.journal:push(d.catalog:edit(names, function(t, r)
    if not edits[r] then
      return nil
    end
    local copy = {}
    for k = 1, #SYSTEM[t] do
      copy[k] = r[k] == nil and NULL or r[k]
    end
    for col, v in pairs(edits[r]) do
      copy[col] = v
    end
    return copy
  end))
end

---The objects that plan now; a function that gives the first that does not any more, for
---callers.drop, whatever it is: a view, a routine, a trigger, a condition, a DEFAULT. but: a kind
---of these not to look at.
---@param session table
---@param but string?
---@return fun(): table?
function M.watch(session, but)
  local each, before = require("flatql.callers").each_object, {}
  local function place(o) -- (a row whose text changes is another)
    local names = o.drop.names
    return table.concat({ o.schema, o.kind, o.label, names and names[1].name or "" }, "\0")
  end
  each(session, "", function(o, _, planned)
    before[place(o)] = planned
  end, true)
  return function()
    local found
    each(session, "", function(o, _, planned)
      if not found and not planned and o.kind ~= but and before[place(o)] then
        found = o
      end
    end, true)
    return found
  end
end

---ALTER TABLE t ALTER COLUMN c ADD SCOPE s | DROP SCOPE [RESTRICT | CASCADE] (9075-2 11.17, 11.18):
---what dereferences the column goes with its scope, or keeps it.
---@param session table
---@param s table
---@param schema string the session's name of the table's database
---@param def table
---@param d table
---@param sc string
---@param run fun(s: table) a statement of CASCADE
---@return integer
function M.alter_scope(session, s, schema, def, d, sc, run)
  local cid = def.by_name[lower(s.column)]
  local col = cid and def.columns[cid]
  if not col then
    E.raise("ERROR", 'no such column: "%s"', s.column)
  end
  ---@cast col table
  local ref = col.domain and col.domain.ref and T.ref_type(col.type)
  if not ref then
    E.raise("ERROR", 'column "%s" of type %s has no scope', col.name, col.type or "ANY")
  elseif s.scope and ref.scope then
    E.raise("ERROR", 'column "%s" has a scope already: %s', col.name, col.type)
  elseif not s.scope and not ref.scope then
    E.raise("ERROR", 'column "%s" of type %s has no scope', col.name, col.type)
  end
  ---@cast ref table
  local typename = T.make_ref_type(ref.of, s.scope)
  M.check(session, typename, schema)
  local above = def.under and def.above()
  if above and above.by_name[lower(col.name)] then -- 11.17 SR 2, 11.18 SR 2
    local what = 'the scope of column "%s" is that of supertable %s'
    E.raise("ERROR", what, col.name, above.name)
  end
  local broken = s.scope and function() end or M.watch(session)
  local tables = { [lower(def.name)] = true } -- (its subtables' columns too: their GR 2 and 1)
  for _, r in
    ipairs(def.of_type and require("flatql.subtable").proper(d.catalog, sc, def.name) or {})
  do
    tables[lower(r[2])] = true
  end
  local edits = {}
  for _, r in ipairs(d.catalog.rows.columns) do
    if r[1] == sc and tables[lower(r[2])] and lower(r[4]) == lower(col.name) then
      edits[r] = { [5] = typename }
    end
  end
  M.write(session, d, edits)
  local first = broken()
  if first and not s.cascade then
    local text = "cannot drop the scope of column %s of table %s because other objects depend on it"
    E.raise("ERROR", text, col.name, def.name)
  elseif first then
    require("flatql.declare").notify(session, "notice", "drop cascades to %s", first.label)
    require("flatql.callers").drop(session, broken, run)
  end
  return 0
end

-- Expressions -----------------------------------------------------------------------------

-- The reference type of a compiled expression, or nil.
local function ref_of(e, cx)
  local dom = overload.distinct(overload.type_of(e, cx))
  return dom and dom.ref and dom or nil
end

-- (SELECT what FROM the scoped table WHERE its self-referencing column = e): what(names) is SQL
-- over the columns by their places. Its table and its columns have names no user can write, so that
-- e's are the ones around.
local function subquery(session, dom, e, what)
  local schema, def = M.table_of(session, dom)
  local names = {}
  for i in ipairs(def.columns) do
    names[i] = quoted("\1c" .. i)
  end
  local sql = ("SELECT (SELECT %s FROM %s.%s AS %s (%s) WHERE %s = NULL)"):format(
    what(names, def, schema),
    quoted(schema),
    quoted(def.name),
    quoted("\1ref"),
    table.concat(names, ", "),
    names[1]
  )
  local node = require("flatql.parser").parse(sql)[1].columns[1].expr
  node.select.where.right = e
  return node
end

-- As subquery, where the scope is a view with subviews: what(names, def, schema, i) is said of the
-- one of them that the row is in, i its number, the view itself the first. nil for another scope;
-- second: their definitions.
local function among(session, dom, e, what)
  local schema, def = M.table_of(session, dom)
  local typedview = require("flatql.typedview")
  local view = def.view and dom.cat:def(def.schema, def.name)
  local below = view and typedview.below(view) or {}
  if not below[1] then
    return nil
  end
  local parts, defs = {}, { def }
  for i, v in ipairs(below) do
    defs[i + 1] = typedview.shape(v)
  end
  for i, v in ipairs(defs) do
    local names = {}
    for k in ipairs(v.columns) do
      names[k] = quoted("\1c" .. k)
    end
    parts[i] = ("SELECT %s AS %s, %s AS %s FROM ONLY (%s.%s) AS %s (%s)"):format(
      names[1],
      quoted("\1o"),
      what(names, v, schema, i),
      quoted("\1v"),
      quoted(schema),
      quoted(v.name),
      quoted("\1ref"),
      table.concat(names, ", ")
    )
  end
  local sql = ("SELECT (SELECT %s FROM (%s) AS %s WHERE %s = NULL)"):format(
    quoted("\1v"),
    table.concat(parts, " UNION ALL "),
    quoted("\1all"),
    quoted("\1o")
  )
  local node = require("flatql.parser").parse(sql)[1].columns[1].expr
  node.select.where.right = e
  return node, defs
end

---Whether a -> has a name at its right, as a reference's has.
---@param e table
---@return boolean
function M.named(e)
  return e.right.kind == "column" or e.right.kind == "call"
end

---Whether a node of a parsed text may read the table a reference refers to: r->a, r->m(...),
---DEREF(r). (What its operands are is not known before it is planned: also true for a member of
---JSON named by a column.)
---@param node table
---@return boolean
function M.reads(node)
  if not T.refs then
    return false
  elseif node.kind == "binary" and node.op == "->" then
    return M.named(node)
  end
  return node.kind == "call" and type(node.name) == "string" and lower(node.name) == "deref"
end

---The names of a unit's tables that references may refer to, each fn(schema, name).
---@param d table
---@param fn fun(schema: string, name: string)
function M.each_table(d, fn)
  for _, r in ipairs(d.catalog.rows.columns) do
    local ref = r[3] == 0 and type(r[5]) == "string" and T.ref_type(r[5])
    if ref and ref.scope and lower(ref.scope[2]) == lower(tostring(r[2])) then
      fn(r[1], r[2])
    end
  end
  for _, r in ipairs(d.catalog.rows.tables) do
    if r[3] == "view" and type(r[12]) == "string" then
      fn(r[1], r[2])
    end
  end
end

-- A subquery where none may be (an index's expression, a generated column).
local function allowed(cx)
  if cx.index_in then
    E.raise("ERROR", "subqueries prohibited in %s", cx.index_in)
  end
end

local function no_scope(dom)
  E.raise("ERROR", "a reference of type %s has no scope", dom.name)
end

-- The family of the table a reference type's scope is, when it has subtables (subtable.lua).
local function family_of(session, dom)
  local schema, def = M.table_of(session, dom)
  if def.view then -- (its rows are its query's: among)
    return nil
  end
  local _, _, st = session.dbs:find(schema, def.name)
  return require("flatql.subtable").family(session, schema, def, st)
end

-- The type of a member of a family, as Catalog:domain gives it.
local function type_of_member(session, m)
  local d, sc = session.dbs:unit_of(m.schema)
  return d.catalog:domain(sc, m.def.of_type)
end

-- What a reference to a row of a family gives: a value of the type of the table the row is in. f:
-- that of the supertable's type; column: the self-referencing column.
local function subrow(dom, column, cx, f, compile)
  local session = cx.session
  local fam = family_of(session, dom)
  if not fam then
    return f
  end
  local oid = compile(column, cx).f
  local subtable, rowvalue = require("flatql.subtable"), require("flatql.rowvalue")
  return function(row)
    local m, found = subtable.find(fam, oid(row))
    if not m or not found or m == fam.members[1] then
      return f(row)
    end
    local of, items = type_of_member(session, m), {}
    for i, a in ipairs(of.attributes) do
      items[i] = found[m.def.by_name[lower(a.name)]]
    end
    return rowvalue.new(items, of.ty)
  end
end

-- SQL that makes a value of a table's type of its columns, by their places.
local function value_of(names, def, schema)
  local at, name = require("flatql.catalog").type_parts(def.of_type)
  -- (ALTER TYPE puts new columns last, whatever their attributes' places are)
  local list = {}
  for i, a in ipairs(def.of_attributes) do
    list[i] = names[def.by_name[lower(a.name)]]
  end
  return ("CAST(ROW(%s) AS %s.%s)"):format(
    table.concat(list, ", "),
    quoted(at or schema),
    quoted(name or def.of_type)
  )
end

-- DEREF(e) as a node: the row as a value of the scoped table's type (6.23).
local function resolution(session, dom, e)
  if not dom.scope then
    no_scope(dom)
  end
  local whole = among(session, dom, e, value_of)
  if whole then
    return whole
  end
  local oid
  local node = subquery(session, dom, e, function(names, def, schema)
    oid = names[1]
    return value_of(names, def, schema)
  end)
  local column = require("flatql.parser").parse("SELECT " .. oid)[1].columns[1].expr
  -- (a function: the CAST is walked as a parsed node)
  node.select.columns[1].expr.subrow = function(cx, f, compile)
    return subrow(dom, column, cx, f, compile)
  end
  return node
end

-- What e.left->e.right is, e.left a reference: a node, nil when it is JSON's operator.
local function resolved(e, cx, compile)
  local left, right = e.left, e.right
  -- 'x' || r->a and -r->a are read as ('x' || r)->a and (-r)->a, for JSON's as SQLite does.
  local at = left.kind == "binary" and left.op == "||" and "right"
    or left.kind == "unary" and left.op:upper() ~= "NOT" and "expr"
  if at then
    local inner =
      resolved({ kind = "binary", op = "->", left = left[at], right = right }, cx, compile)
    local out = {}
    for k, v in pairs(inner and left or {}) do
      out[k] = v
    end
    out[at] = inner
    return inner and out
  end
  compile(left, cx)
  local dom = ref_of(left, cx)
  if not dom then
    return nil
  end
  local name = right.kind == "column" and not right.table and right.name or nil ---@type any
  if right.kind == "call" and not right.method and not right.schema and not right.star then
    local node = resolution(cx.session, dom, left)
    return require("flatql.parsetype").call(node, right.name, right.args or {}, right)
  elseif not name then
    E.raise("ERROR", "operator does not exist: %s ->", overload.name(dom.key))
  elseif not dom.scope then
    no_scope(dom)
  end
  local _, def = M.table_of(cx.session, dom)
  for _, a in ipairs(def.of_attributes) do
    if lower(a.name) == lower(name) then
      return subquery(cx.session, dom, left, function(names)
        return names[def.by_name[lower(name)]]
      end)
    end
  end
  -- (r->m without arguments is the method m: 6.20 SR 3 b)
  return require("flatql.parsetype").call(resolution(cx.session, dom, left), name, {}, right)
end

---r->a and r->m(...) (9075-2 6.20 to 6.22) compiled; nil when the left side is no reference.
---@param e table a binary node, its operator ->
---@param cx table
---@param compile function
---@return table?
function M.arrow(e, cx, compile)
  e.deref = nil
  local node = resolved(e, cx, compile)
  if not node then
    return nil
  end
  allowed(cx)
  local x = compile(node, cx)
  e.deref = node
  return x
end

---DEREF(r) (9075-2 6.23) compiled; nil when r is no reference.
---@param e table a call
---@param cx table
---@param compile function
---@return table?
function M.deref(e, cx, compile)
  compile(e.args[1], cx)
  local dom = ref_of(e.args[1], cx)
  if not dom then
    return nil
  end
  allowed(cx)
  local node = resolution(cx.session, dom, e.args[1])
  local x = compile(node, cx)
  overload.note_cast(e, overload.type_of(node, cx))
  return x
end

---TREAT(r AS REF(t)) (S162; 9075-2 6.16): r, which must refer to a row of the type t or a subtype.
---@param e table
---@param cx table
---@param compile function
---@return table
function M.treat(e, cx, compile)
  local session = cx.session
  local x = compile(e.args[1], cx)
  local from = ref_of(e.args[1], cx)
  M.check(session, e.type)
  local to = require("flatql.domain").of_cast(session, e.type, e.home or cx.home) --[[@as table]]
  if not from then
    local t = overload.type_of(e.args[1], cx)
    E.raise("ERROR", "type %s is no subtype of %s", to.name, overload.name(t))
  elseif not M.above(to, from) then
    E.raise("ERROR", "type %s is no subtype of %s", to.name, from.name)
  end
  ---@cast from table
  local f = x.f
  if from.scope and not M.above(from, to) then
    -- What the reference refers to is of the type of the table its row is in.
    local fam = family_of(session, from)
    local which, views = among(session, from, e.args[1], function(_, _, _, i)
      return tostring(i)
    end)
    local number = which and compile(which, cx).f
    -- The type of the table or the view that has the row.
    local function type_at(v, row)
      if number then
        local view = views and views[number(row)]
        return view and from.cat:domain(view.schema, view.of_type)
      end
      local m = fam and require("flatql.subtable").find(fam, v)
      return m and type_of_member(session, m)
    end
    f = function(row)
      local v = x.f(row)
      local dom = v ~= NULL and type_at(v, row)
      if v ~= NULL and not (dom and M.above(dom.ty, to)) then
        E.raise(
          "ERROR",
          "invalid target type specification: a value of type %s is not of type %s",
          from.name,
          to.name
        )
      end
      return v
    end
  end
  overload.note_cast(e, overload.key(to))
  return { f = f, aff = x.aff, coll = x.coll, distinct = to, const = x.const }
end

return M
