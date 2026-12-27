-- Character sets of a database's own (the standard's F451; 9075-2 11.41, 11.42): CREATE CHARACTER
-- SET c AS GET source [COLLATE x] names one there is, whose characters and octets it has, and may
-- give the texts of it a collation. DEFAULT CHARACTER SET of CREATE SCHEMA.
--
-- charset.lua knows the built-in ones by their names alone. A type that names another,
-- "varchar(5) CHARACTER SET app.label", is wherever a domain may be one without a name of its own
-- (M.domain, as xmlschema.lua's types are): the same type of the source, with the collation.
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local charset = require("flatql.charset")
local NULL, lower = T.NULL, catalog.lower

local M = {}

-- The columns of flatql.character_sets.
local C = { schema = 1, name = 2, source = 3, collation = 4 }

---What a type names a character set that is not built in by: the type without it, and the name as
---written; nil for another type.
---@param typename any
---@return string? plain
---@return string? written
function M.in_type(typename)
  if type(typename) ~= "string" then
    return nil
  end
  local plain, written = charset.split(typename)
  if written and not charset.known(written) then
    return plain, written
  end
  return nil
end

-- fn(written) for each character set of a user's own a type names; whether one gave true.
local function each(typename, fn)
  return type(typename) == "string"
      and typename:find("[sS][eE][tT]%s")
      and require("flatql.domain").mentions(typename, function(t)
        local _, written = M.in_type(t)
        return written and fn(written) or false
      end)
    or false
end
M.each = each

---The row of a name in a database: of flatql.character_sets, or of flatql.translations, whose
---names are looked for in the same way (translation.lua).
---@param cat table
---@param sc string
---@param name string
---@param of string? the system table
---@return table?
local function row_of(cat, sc, name, of)
  for _, row in ipairs(cat.rows[of or "character_sets"]) do
    if row[C.schema] == sc and lower(row[C.name]) == lower(name) then
      return row
    end
  end
  return nil
end

---The character set a name written in a statement, or in an object of the database home, means:
---found as a collation is; nil without one, or for a built-in's.
---@param session table
---@param written string
---@param home string?
---@param rows string? the system table (row_of's)
---@return table? { d, sc, row, schema }
function M.find(session, written, home, rows)
  local dbs = session.dbs
  local at, name = charset.parts(written)
  local function of(sch)
    local ok, d, sc = pcall(dbs.unit_of, dbs, sch)
    local row = ok and d.catalog and row_of(d.catalog, sc, name, rows)
    return row and { d = d, sc = sc, row = row, schema = dbs:name_of(d, sc) } or nil
  end
  if not dbs then
    return nil
  elseif at then
    return of(dbs:database(at) or at)
  end
  local path = home and require("flatql.sqlpath").of(dbs, home) or session.path
  for _, sch in ipairs(path or home and { home, "temp" } or { "temp", dbs.current }) do
    local x = of(sch)
    if x then
      return x
    end
  end
  return nil
end

M.row_of = row_of

---The same for what is declared in the database sc of a catalog: of that database, of main too for
---TEMP's.
---@param cat table
---@param sc string
---@param written string
---@return table? row
function M.within(cat, sc, written)
  local at, name = charset.parts(written)
  if at then
    return row_of(cat, lower(at), name)
  end
  return row_of(cat, sc, name) or sc == "temp" and row_of(cat, "main", name) or nil
end

local function missing(written)
  local at, name = charset.parts(written)
  E.raise("ERROR", 'character set "%s" does not exist', at and at .. "." .. name or name)
end

---The built-in character set a name written in a statement is, or has the characters of; an error
---without one.
---@param session table
---@param written string
---@param home string? the database of what is made with it, looked in first
---@return table
---@return table? own what M.find gives
function M.resolve(session, written, home)
  local x = charset.known(written)
  if x then
    return x
  end
  local own = home and M.find(session, written, home) or M.find(session, written)
  if not own then
    missing(written)
  end
  ---@cast own table
  return charset.named(own.row[C.source]), own
end

---A type that names one as Catalog:domain gives a domain; nil for another, and without one.
---@param name string
---@param schema string
---@param find fun(written: string): table?, table? its row, and its catalog
---@return table?
function M.domain(name, schema, find)
  local plain, written = M.in_type(name)
  if not written then
    return nil
  end
  local row, cat = find(written)
  if not row then
    return nil
  end
  local dom = {
    schema = schema,
    name = name,
    base = plain .. " CHARACTER SET " .. row[C.source],
    notnull = false,
    checks = {},
    unnamed = true,
    charset = { name = name, row = row },
  }
  if type(row[C.collation]) == "string" and cat then
    dom.coll_name = row[C.collation]
    dom.collation, dom.coll_row = cat:order(row[C.schema], dom.coll_name)
  end
  return dom
end

---An error when a type names a character set that is none, or one of another database than schema,
---that of what is declared with it.
---@param session table
---@param typename any
---@param schema string?
---@param home string? the database of a routine
function M.known(session, typename, schema, home)
  each(typename, function(written)
    if not M.find(session, written, schema or home) and not M.find(session, written) then
      missing(written)
    elseif schema then
      local d, sc = session.dbs:unit_of(schema)
      if d.catalog and not M.within(d.catalog, sc, written) then
        E.raise("ERROR", 'character set "%s" is of another database', written)
      end
    end
  end)
end

---The database to write before a character set's name in the text of an object of the database own
---(sqlpath.lua): nil when it is found from there.
---@param session table
---@param written string
---@param own string
---@param rows string? M.find's
---@return string?
function M.bound(session, written, own, rows)
  if not rows and charset.known(written) or charset.parts(written) then
    return nil
  end
  local x, mine = M.find(session, written, nil, rows), M.find(session, written, own, rows)
  return x and not (mine and mine.row == x.row) and x.schema or nil
end

---The type of a column of a domain, or of one's own character set, as a query of any database reads
---it: with the database before the domain's or the set's name, where it is not found without.
---@param session table
---@param dom table the column's, one of Catalog:domain's
---@param typename string
---@return string
function M.column_type(session, dom, typename)
  local plain = dom.unnamed and dom.charset and M.in_type(dom.name)
  if dom.unnamed and not plain then
    return typename
  end
  local row, name = plain and dom.charset.row, plain and C.name or 2
  for _, d in ipairs(require("flatql.distinct").units(session)) do
    local found = row and row_of(d.catalog, row[C.schema], row[C.name]) == row
    if not plain and d.catalog:domain(dom.schema, dom.name) == dom then
      found, row = true, d.catalog:domain_row(dom.schema, dom.name)
    end
    if found and row then
      local at = session.dbs:name_of(d, row[1])
      if plain then
        at = catalog.quote_name(at) .. "." .. catalog.quote_name(row[name])
        return plain .. " CHARACTER SET " .. at
      end
      local seen = require("flatql.domain").of_cast(session, typename)
      return seen == dom and typename or at .. "." .. row[name]
    end
  end
  return typename
end

---The type of a column of a table of the database home as LIKE declares it in the database schema:
---a character set of another directory's database gives way to the built-in one it is made from.
---@param session table
---@param typename string
---@param home string
---@param schema string
---@return string
function M.liked(session, typename, home, schema)
  local d, sc = session.dbs:unit_of(schema)
  return (
    require("flatql.domain").retyped(typename, function(t)
      local plain, written = M.in_type(t)
      local x = written and M.find(session, written, home)
      if not x then
        return nil
      elseif x.d ~= d then
        return plain .. " CHARACTER SET " .. x.row[C.source]
      end
      local at = x.sc ~= sc and catalog.quote_name(x.schema) .. "." or ""
      return plain .. " CHARACTER SET " .. at .. catalog.quote_name(x.row[C.name])
    end)
  )
end

---A type whose character sets have the databases M.bound tells before their names; nil when none
---has.
---@param session table
---@param typename string
---@param own string
---@return string?
function M.bound_type(session, typename, own)
  local any = false
  if not each(typename, function()
    return true
  end) then
    return nil
  end
  local name = require("flatql.domain").retyped(typename, function(t)
    local plain, written = M.in_type(t)
    local at = written and M.bound(session, written, own)
    if not at then
      return nil
    end
    any = true
    return plain .. " CHARACTER SET " .. catalog.quote_name(at) .. "." .. written
  end)
  return any and name or nil
end

-- DEFAULT CHARACTER SET of a schema (11.1) -------------------------------------------------------

---The type of a column, a domain or a type of a database as it is kept: its character types
---without a character set are of the schema's default one, when it has one.
---@param session table
---@param typename string?
---@param schema string
---@return string?
function M.declared(session, typename, schema)
  local d, sc = session.dbs:unit_of(schema)
  local default = type(typename) == "string" and d.catalog and M.default(d.catalog, sc)
  if not default then
    return typename
  end
  return require("flatql.domain").retyped(typename, function(t)
    return T.is_character(t) and t .. " CHARACTER SET " .. default or nil
  end)
end

---The name of a database's default character set as written; nil without one.
---@param cat table
---@param sc string
---@return string?
function M.default(cat, sc)
  for _, row in ipairs(cat.rows.databases) do
    if lower(tostring(row[1])) == lower(sc) then
      return type(row[4]) == "string" and row[4] or nil
    end
  end
  return nil
end

-- CREATE CHARACTER SET, DROP CHARACTER SET --------------------------------------------------------

---@param session table
---@param schema string
local function writable(session, schema)
  if session.dbs.readonly or session.dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
end
M.writable = writable

---CREATE CHARACTER SET [db.]c [AS] GET source [COLLATE x] (11.41).
---@param session table
---@param s table
---@return integer
function M.create(session, s)
  local dbs = session.dbs
  local schema = s.schema and dbs:need_database(s.schema) or dbs.current
  dbs:holds(schema, "character set")
  local d, sc = dbs:unit_of(schema)
  if not d.catalog then
    E.raise("ERROR", "cannot create a character set in database %s", schema)
  end
  writable(session, schema)
  if charset.builtin(s.name) or row_of(d.catalog, sc, s.name) then
    E.raise("ERROR", 'character set "%s" already exists', s.name)
  end
  local x, own = M.resolve(session, s.source, schema)
  local coll = s.collate and require("flatql.collation").check(session, s.collate, schema)
  if not coll and own and type(own.row[C.collation]) == "string" then
    coll = own.row[C.collation]
    local row = own.d.catalog:collation_row(own.sc, coll)
    if row and (own.d ~= d or d.catalog:collation_row(sc, coll) ~= row) then
      coll = row[1] .. "." .. row[2]
      if own.d ~= d then
        E.raise("ERROR", 'collation "%s" is of another database', coll)
      end
    end
  end
  T.charsets = true
  local row = { sc, s.name, x.name, coll or NULL }
  session.journal:push(d.catalog:insert_rows({ { "character_sets", row } }))
  return 0
end

-- Whether a node of an object's text names the character set x: in a type, or before a string.
local function names(session, node, home, x)
  local function is(written)
    local y = M.find(session, written, node.home or home)
    return y ~= nil and y.row == x.row
  end
  if node.introduced and each(node.type, is) then
    return true
  end
  for at, field in pairs(require("flatql.domain").NAMES) do
    if node[at] and type(node[field]) == "string" and each(node[field], is) then
      return true
    end
  end
  return false
end

---What names a character set (callers.drop's): columns, domains, types, collations, a schema's
---default, and the texts of views, conditions, routines and triggers.
---@param session table
---@param x table { d, sc, row }
---@return table[]
function M.uses(session, x)
  local out, seen, callers = {}, {}, require("flatql.callers")
  local cat = x.d.catalog
  local function add(row, label, drop)
    local schema = session.dbs:name_of(x.d, row[1])
    drop.schema = drop.kind == "alter_table" and schema or nil
    out[#out + 1] = { unit = x.d, row = row, schema = schema, label = label, drop = drop }
  end
  local function is(sc, written)
    return not charset.known(written) and M.within(cat, sc, written) == x.row
  end
  require("flatql.xmlschema").declared_with(cat, function(sc, typename)
    return each(typename, function(written)
      return is(sc, written)
    end)
  end, add)
  for _, r in ipairs(cat.rows.collations) do
    if type(r[5]) == "string" and is(r[1], r[5]) then
      add(r, "collation " .. r[2], { kind = "drop_collation", names = { { name = r[2] } } })
    end
  end
  for _, r in ipairs(cat.rows.translations) do
    if is(r[1], r[3]) or is(r[1], r[4]) then
      add(r, require("flatql.translation").object(r))
    end
  end
  callers.each_object(session, tostring(x.row[C.name]), function(o, tree)
    local home, found = o.schema ~= "temp" and o.schema or nil, false
    callers.each_node(tree, function(node)
      found = found or names(session, node, home, x)
    end)
    seen[o.row] = seen[o.row] or {} -- (a row may have two texts)
    if found and not seen[o.row][o.label] then
      seen[o.row][o.label], out[#out + 1] = true, o
    end
  end)
  return out
end

-- Whether a character set is the default one of a database.
local function is_default(x, but)
  for _, r in ipairs(x.d.catalog.rows.databases) do
    local set = r[1] ~= but and type(r[4]) == "string" and not charset.known(r[4]) and r[4]
    if set and M.within(x.d.catalog, lower(r[1]), set) == x.row then
      return r
    end
  end
  return nil
end

---DROP SCHEMA: no other database has a character set of this one for its default one: an error, or
---with cascade it has none any more.
---@param session table
---@param d table
---@param sc string
---@param cascade boolean?
---@return boolean whether one has it, without cascade
function M.release(session, d, sc, cascade)
  for _, row in ipairs(d.catalog.rows.character_sets) do
    local x = { d = d, sc = sc, row = row }
    local r = row[C.schema] == sc and is_default(x, sc)
    while r do
      if not cascade then
        return true
      end
      local of = r
      session.journal:push(d.catalog:edit({ "databases" }, function(_, y)
        return y == of and { y[1], y[2], y[3], NULL } or nil
      end))
      r = is_default(x, sc)
    end
  end
  return false
end

---DROP CHARACTER SET [IF EXISTS] [db.]c (11.42): never one in use.
---@param session table
---@param s table
---@return integer
function M.drop(session, s)
  local at = s.schema and session.dbs:need_database(s.schema)
  local written = (at and catalog.quote_name(at) .. "." or "") .. catalog.quote_name(s.name)
  local x = M.find(session, written)
  if not x and not at and charset.builtin(s.name) then
    E.raise("ERROR", "cannot drop character set %s because it is built in", s.name)
  elseif not x and not s.if_exists then
    E.raise("ERROR", 'character set "%s" does not exist', s.name)
  elseif not x then
    local what = 'character set "%s" does not exist, skipping'
    require("flatql.declare").notify(session, "notice", what, s.name)
    return 0
  end
  ---@cast x table
  writable(session, x.schema)
  local set = session.charset
  if set and set.row == x.row then
    E.raise("ERROR", "cannot drop character set %s: it is the session's default", x.row[C.name])
  elseif is_default(x) or #M.uses(session, x) > 0 then
    local what = "cannot drop character set %s because other objects depend on it"
    E.raise("ERROR", what, x.row[C.name])
  end
  session.journal:push(x.d.catalog:edit({ "character_sets" }, function(_, r)
    if r == x.row then
      return false
    end
    return nil
  end))
  return 0
end

return M
