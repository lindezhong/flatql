-- Which constraint an error is about: flatql.Error's constraint_name, schema_name, table_name,
-- column_name and datatype_name (PostgreSQL's error fields, PG_DIAG_CONSTRAINT_NAME...).
--
-- What raises the error only says what it knows (M.fail's about), so a write that does not
-- fail, or whose error OR IGNORE takes, costs nothing. The executor makes the names when a
-- statement fails (M.name), before its changes are undone: the names INFORMATION_SCHEMA has.
local E = require("flatql.error")
local catalog = require("flatql.catalog")

local M = {}

---@class flatql.About
---@field def table? the table (or view)
---@field column integer? its column (NOT NULL's)
---@field item table? of def: a CHECK, a foreign key
---@field index string? of def: the name of a UNIQUE index
---@field name string? the constraint's own name, when it is known
---@field schema string? an assertion's: the session's name of its database
---@field adding table? { cids, suffix }: a constraint def has not yet, without a name
---@field domain table? the domain (Catalog:domain's)
---@field fkey string? a foreign key counted by fkey.lua, found when named: M.violated's which

---Raise a constraint's error.
---@param about flatql.About
---@param fmt string
---@param ... any
function M.fail(about, fmt, ...)
  error(M.new(about, fmt, ...), 0)
end

---@param about flatql.About
---@param fmt string
---@param ... any
---@return flatql.Error
function M.new(about, fmt, ...)
  local e = E.new("CONSTRAINT", select("#", ...) > 0 and fmt:format(...) or fmt)
  e.about = about
  return e
end

---The session's name of the database whose catalog has(catalog); sc when none has.
---@param session table
---@param sc string its name there
---@param has fun(catalog: table): any
---@return string
function M.schema_of(session, sc, has)
  local dbs = session.dbs
  if has(dbs.catalog) then
    return sc
  end
  for name, a in pairs(dbs.by_attached) do
    if a.dbs.catalog and has(a.dbs.catalog) then
      return name
    end
  end
  return sc
end

-- The name of a constraint of a table.
local function name_of(about)
  local def = about.def
  if about.name or not def then
    return about.name
  elseif about.adding then
    return catalog.made_name(def, about.adding.cids, about.adding.suffix)
  end
  for _, c in ipairs(catalog.constraints_of(def)) do
    if
      about.item and (c.check == about.item or c.fk == about.item)
      or about.index and c.index and c.index.name == about.index
      or not (about.item or about.index)
        and about.column
        and c.kind == "n"
        and c.cids[1] == about.column
    then
      return c.name
    end
  end
  return about.index -- CREATE UNIQUE INDEX's
end

---Give a statement's error its fields, while the tables are as it found them.
---@param session table
---@param e any
function M.name(session, e)
  local about = E.is(e) and rawget(e, "about")
  if not about then
    return
  end
  e.about = nil
  if about.fkey then
    about = require("flatql.fkey").violated(session, about.fkey)
    if not about then
      return
    end
  end
  local def, dom = about.def, about.domain
  e.constraint_name, e.schema_name = name_of(about), about.schema
  if def then
    e.table_name = def.name
    e.schema_name = M.schema_of(session, def.schema, function(cat)
      return cat:def(def.schema, def.name) == def
    end)
    if about.column then
      e.column_name = def.columns[about.column].name
    end
  end
  if dom then
    e.datatype_name = dom.name
    e.schema_name = e.schema_name
      or M.schema_of(session, dom.schema, function(cat)
        return cat:domain(dom.schema, dom.name) == dom
      end)
  end
end

return M
