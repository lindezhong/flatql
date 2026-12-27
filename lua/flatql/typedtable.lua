-- Typed tables (the standard's S051; 9075-2 4.15.9, 11.3): CREATE TABLE t OF addr has a column for
-- each attribute of the structured type addr, with its type, default and collation, and what a
-- column's options give it (zip WITH OPTIONS NOT NULL).
--
-- The columns are written out in flatql.columns, so that a typed table is a table like any other;
-- its row of flatql.tables has the type's name (of_type). Its columns are not added, dropped,
-- renamed or given another type but by ALTER TYPE ... CASCADE, PostgreSQL's (altertype.lua).
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")

local NULL = T.NULL
local lower = catalog.lower
local M = {}

local OF_TYPE = 12 -- the place in a row of flatql.tables

-- What REF IS oid says of the type's references (11.3 SR 11 c iii to v), whose way is implicit
-- without it.
local function generation(dom)
  local ref = dom.cat:domain(dom.schema, T.make_ref_type(dom.name))
  return ref.rep.using and "USER GENERATED" or ref.rep.from and "DERIVED" or "SYSTEM GENERATED", ref
end

M.generation = generation

-- The self-referencing column (11.3 SR 11 c vii): UNIQUE NOT NULL, its scope the table.
local function self_column(s, dom)
  local way, ref = generation(dom)
  if s.ref.generation and s.ref.generation ~= way then
    local what = "the references to type %s are %s, not %s"
    E.raise("ERROR", what, dom.name, way, s.ref.generation)
  end
  for _, a in ipairs(dom.attributes) do
    if lower(a.name) == lower(s.ref.name) then
      E.raise("ERROR", 'column "%s" specified more than once', a.name)
    end
  end
  ---@type table
  local c = { name = s.ref.name, notnull = true, unique = true, autoincrement = false }
  c.self_ref = true
  local scope = { false, s.name } ---@type table
  c.type = T.make_ref_type(s.of.type, scope)
  if way == "SYSTEM GENERATED" then
    c.identity = { when = "always", options = { as = "integer" } }
  elseif way == "DERIVED" then
    local names = {}
    for i, n in ipairs(ref.rep.from) do
      names[i] = catalog.quote_name(n)
    end
    local sql = names[2] and "json_array(" .. table.concat(names, ", ") .. ")" or names[1]
    local expr = require("flatql.parser").parse("SELECT " .. sql)[1].columns[1].expr
    c.generated = { expr = expr, sql = sql, stored = true }
  end
  return c
end

-- A subtable's: that of its supertable, of its own type and scope (11.3 SR 11 d vii). (The numbers
-- a system generates are of the sequence of the maximal supertable's column: sequence.lua.)
local function inherited_column(s, up)
  local own = up.columns[1]
  ---@type table
  local c = { name = own.name, notnull = true, unique = true, autoincrement = false }
  c.self_ref = true
  local scope = { false, s.name } ---@type table
  c.type = T.make_ref_type(s.of.type, scope)
  c.identity = own.identity and { when = own.identity, inherited = true } or nil
  if own.generated then
    local sql = own.generated.sql
    local expr = require("flatql.parser").parse("SELECT " .. sql)[1].columns[1].expr
    c.generated = { expr = expr, sql = sql, stored = true }
  end
  return c
end

-- A derived representation's attributes are a key of the table, in their order, NOT NULL (11.3 SR
-- 11 c vi).
local function key_of_attributes(s, dom, columns)
  local _, ref = generation(dom)
  local from = ref.rep.from
  if not from then
    return
  end
  local function same(key)
    local ok = key ~= nil and #key.columns == #from
    for i, n in ipairs(from) do
      ok = ok and lower(key.columns[i].name) == lower(n)
    end
    return ok
  end
  local found = same(s.primary_key)
  local nullable
  for _, u in ipairs(not found and s.unique or {}) do
    found = found or same(u)
  end
  for _, c in ipairs(columns) do
    for _, n in ipairs(from) do
      if lower(c.name) == lower(n) and not c.notnull and not same(s.primary_key) then
        nullable = nullable or c.name
      end
    end
  end
  local list = table.concat(from, ", ")
  if not found then
    E.raise("ERROR", "table %s needs a key of the columns its references are: %s", s.name, list)
  elseif nullable then
    E.raise("ERROR", 'column "%s" must be NOT NULL: references are made of it', nullable)
  end
end

---CREATE TABLE ... OF, its columns made: the type's attributes with their options.
---@param session table
---@param s table the parser's: of, columns (the options, without a type), checks
---@param d table
---@param sc string
---@return table s
function M.columns(session, s, d, sc)
  local dom = d.catalog:domain(sc, s.of.type)
  if not dom then
    if require("flatql.domain").of_cast(session, s.of.type) then
      E.raise("ERROR", "type %s is not of the database of table %s", s.of.type, s.name)
    end
    E.raise("ERROR", 'type "%s" does not exist', s.of.type)
  elseif not dom.structured then
    E.raise("ERROR", "type %s is no structured type", dom.name)
  end
  ---@cast dom table
  local given, copies = {}, {}
  for _, c in ipairs(s.columns) do
    if given[lower(c.name)] then
      E.raise("ERROR", 'column "%s" specified more than once', c.name)
    elseif c.generated or c.identity then
      local what = c.identity and "identity" or "generated"
      E.raise("UNSUPPORTED", "%s columns are not supported on typed tables", what)
    end
    given[lower(c.name)] = c
  end
  local columns = {}
  local up = s.of.under and require("flatql.subtable").above(session, s, d, sc, dom)
  if up then
    columns[1] = inherited_column(s, up)
  elseif s.ref then
    columns[1] = self_column(s, dom)
  end
  local first = #columns
  for i, a in ipairs(dom.attributes) do
    local o = given[lower(a.name)]
    local c = { notnull = false, unique = false, autoincrement = false }
    for k, v in pairs(o or {}) do
      c[k] = v
    end
    c.name, c.type = a.name, a.type
    -- (of the supertable's column: its scope and its default, 11.3 SR 11 d vi, f iii)
    local above = up and up.columns[up.by_name[lower(a.name)] or 0]
    if above and c.scope then
      local what = 'the scope of column "%s" is that of supertable %s'
      E.raise("ERROR", what, a.name, up.name)
    elseif above then
      c.type = above.type
    end
    local default = a.default
    if above then
      default = above.default_sql
    end
    if c.scope then
      local ref = T.ref_type(a.type)
      if not ref then
        E.raise("ERROR", 'column "%s" of type %s has no scope', a.name, a.type)
      end
      ---@cast ref table
      c.type = T.make_ref_type(ref.of, c.scope)
    end
    c.collate = c.collate or a.collate
    if default and not c.default then
      c.default_sql = default
      c.default = require("flatql.parser").parse("SELECT " .. default)[1].columns[1].expr
    end
    columns[first + i], given[lower(a.name)] = c, nil
    if o then
      copies[o] = c
    end
  end
  for _, c in ipairs(s.columns) do
    if given[lower(c.name)] then
      E.raise("ERROR", 'column "%s" does not exist', c.name)
    end
  end
  local checks = {}
  for i, k in ipairs(s.checks) do
    local c = {}
    for n, v in pairs(k) do
      c[n] = v
    end
    c.column = copies[k.column]
    checks[i] = c
  end
  local known = {}
  for _, c in ipairs(columns) do
    known[lower(c.name)] = true
  end
  for _, fk in ipairs(s.foreign_keys or {}) do
    for _, n in ipairs(fk.columns or {}) do
      if not known[lower(n)] then
        E.raise("ERROR", 'unknown column "%s" in foreign key definition', n)
      end
    end
  end
  local unique = s.unique
  if columns[1] and columns[1].self_ref then
    if s.ref then
      key_of_attributes(s, dom, columns)
    end
    unique = { { columns = { { name = columns[1].name } } } }
    for _, u in ipairs(s.unique) do
      unique[#unique + 1] = u
    end
  end
  local out = {}
  for k, v in pairs(s) do
    out[k] = v
  end
  out.columns, out.checks, out.unique = columns, checks, unique
  return out
end

local represents -- below

local REFUSED = {
  add_column = "cannot add column to typed table",
  add_period = "cannot add column to typed table",
  drop_column = "cannot drop column from typed table",
  rename_column = "cannot rename column of typed table",
  set_type = "cannot alter column type of typed table",
}

-- The columns a derived self-referencing column is made of, by their numbers; nil without one.
local function made_of(def)
  local ref = def.columns[1] and def.columns[1].self_ref and def.columns[1].domain
  local out = ref and ref.rep.from and {} or nil
  for i, n in ipairs(out and ref.rep.from or {}) do
    out[i] = def.by_name[lower(n)]
  end
  return out
end

function represents(def, cid)
  for _, n in ipairs(made_of(def) or {}) do
    if n == cid then
      return true
    end
  end
  return false
end

---A key that stays with a self-referencing column (11.26 SR 9, 11): its own, and that of the
---columns it is made of.
---@param def table
---@param ix table
function M.refuse_key(def, ix)
  local cols = def.columns[1] and def.columns[1].self_ref and made_of(def)
  local own = #ix.cols == 1 and def.columns[ix.cols[1]] and def.columns[ix.cols[1]].self_ref
  local same = cols and #cols == #ix.cols
  for i, cid in ipairs(cols or {}) do
    same = same and ix.cols[i] == cid
  end
  if own or same then
    local text = 'cannot drop constraint %s: self-referencing column "%s" needs it'
    E.raise("ERROR", text, ix.constraint or ix.name, def.columns[1].name)
  end
end

---What ALTER TABLE does not do to a typed table (11.11 SR 3, 11.18 SR 2; tablecmds.c).
---@param def table
---@param s table
function M.refuse(def, s)
  local column = s.column and def.by_name[lower(s.column)]
  if column and def.columns[column].self_ref and not REFUSED[s.action] then
    -- (11.12 SR 5, 11.20 SR 3, 4.15.9)
    E.raise("ERROR", 'cannot alter self-referencing column "%s"', def.columns[column].name)
  elseif s.action == "drop_not_null" and column and represents(def, column) then
    E.raise("ERROR", 'column "%s" must be NOT NULL: references are made of it', s.column)
  end
  if def.of_type and REFUSED[s.action] and not s.by_type then
    E.raise("ERROR", "%s", REFUSED[s.action])
  elseif def.of_type and s.action == "add_identity" then
    E.raise("UNSUPPORTED", "identity columns are not supported on typed tables")
  end
end

---The rows of flatql.tables of the tables of some types.
---@param cat table the catalog
---@param set table<table, boolean> the types' rows
---@return table[]
function M.of(cat, set)
  local out = {}
  for _, r in ipairs(cat.rows.tables) do
    if type(r[OF_TYPE]) == "string" and set[cat:domain_row(r[1], r[OF_TYPE])] then
      out[#out + 1] = r
    end
  end
  return out
end

---A row of flatql.tables with its type's name changed by fn, or nil: it has none.
---@param row table
---@param fn fun(typename: string): string?
---@return any
function M.retyped(row, fn)
  return type(row[OF_TYPE]) == "string" and fn(row[OF_TYPE]) or NULL
end

---The change of a type's attribute in the tables of the type and its subtypes (ALTER TYPE ...
---CASCADE).
---@param session table
---@param x table altertype.lua's
---@param tables table[] M.of's
---@param change table ALTER TABLE's: action, ...
function M.follow(session, x, tables, change)
  for _, r in ipairs(tables) do
    local s = setmetatable({ kind = "alter_table", by_type = true }, { __index = change })
    s.schema, s.table = session.dbs:name_of(x.d, r[1]), r[2]
    require("flatql.alter").run(session, s)
  end
end

return M
