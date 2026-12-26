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

---CREATE TABLE ... OF, its columns made: the type's attributes with their options.
---@param session table
---@param s table the parser's: of, columns (the options, without a type), checks
---@param d table
---@param sc string
---@return table s
function M.columns(session, s, d, sc)
  local structured = require("flatql.structured")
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
  for i, a in ipairs(dom.attributes) do
    local o = given[lower(a.name)]
    local c = { notnull = false, unique = false, autoincrement = false }
    for k, v in pairs(o or {}) do
      c[k] = v
    end
    c.name, c.type = a.name, a.type
    c.collate = c.collate or a.collate
    if a.default and not c.default then
      c.default_sql = a.default
      c.default = require("flatql.parser").parse("SELECT " .. a.default)[1].columns[1].expr
    end
    columns[i], given[lower(a.name)] = c, nil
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
    checks[i] = setmetatable({ column = copies[k.column] }, { __index = k })
  end
  if structured.of(dom.key) == nil then
    error("a structured type without its designator")
  end
  return setmetatable({ columns = columns, checks = checks }, { __index = s })
end

local REFUSED = {
  add_column = "cannot add column to typed table",
  add_period = "cannot add column to typed table",
  drop_column = "cannot drop column from typed table",
  rename_column = "cannot rename column of typed table",
  set_type = "cannot alter column type of typed table",
}

---What ALTER TABLE does not do to a typed table (11.11 SR 3, 11.18 SR 2; tablecmds.c).
---@param def table
---@param s table
function M.refuse(def, s)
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
