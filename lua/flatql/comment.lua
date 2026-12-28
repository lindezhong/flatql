-- COMMENT ON (PostgreSQL's comment.c CommentObject) and its readers obj_description and
-- col_description: an object's comment, kept in flatql.comments (pg_description) by the
-- unit of the object's database, and dropped or renamed with the object (catalog.lua).
local E = require("flatql.error")
local catalog = require("flatql.catalog")
local lower = catalog.lower
local M = {}

-- The schemas a name of an index or a trigger is looked for in: the named one, else TEMP's
-- then the current database's (as DROP INDEX and DROP TRIGGER look).
local function schemas(session, schema)
  if schema then
    return { session.dbs:need_database(schema) }
  end
  return { "temp", session.dbs.current }
end

local function writable(session, schema)
  if session.dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
end

-- A relation's columns: a table's, or a view's as a query of it sees them.
local function columns_of(session, schema, def)
  if def.view then
    return require("flatql.planner").view_def(session, schema, def)
  end
  return def
end

-- A relation's comment: a table's, a view's, a materialized view's, a foreign table's, or
-- a column's (objectaddress.c
-- get_relation_by_qualified_name, get_object_address_attribute).
local function relation(session, s, text)
  local dbs = session.dbs
  local schema, def = dbs:find(s.schema, s.name)
  local ot = s.objtype
  if def.system then
    E.raise("ERROR", 'permission denied: "%s" is a system catalog', def.name)
  elseif ot == "table" and (def.view or def.foreign or def.matview) then
    E.raise("ERROR", '"%s" is not a table', def.name)
  elseif ot == "materialized view" and not def.matview then
    E.raise("ERROR", '"%s" is not a materialized view', def.name)
  elseif ot == "view" and not def.view then
    E.raise("ERROR", '"%s" is not a view', def.name)
  elseif ot == "foreign table" and not def.foreign then
    E.raise("ERROR", '"%s" is not a foreign table', def.name)
  end
  local column
  if ot == "column" then
    local cols = columns_of(session, schema, def)
    local cid = cols.by_name[lower(s.column)]
    if not cid then
      E.raise("ERROR", 'column "%s" of relation "%s" does not exist', s.column, def.name)
    end
    column = cols.columns[cid].name
  end
  writable(session, schema)
  local d, sc = dbs:unit_of(schema)
  return d.catalog:set_comment(sc, def.name, ot, column, text)
end

local function index_comment(session, s, text)
  local dbs = session.dbs
  for _, schema in ipairs(schemas(session, s.schema)) do
    local d, sc = dbs:unit_of(schema)
    local found = d.catalog:find_index(sc, s.name)
    if found then
      writable(session, schema)
      return d.catalog:set_comment(sc, found.table, "index", found.name, text)
    end
  end
  E.raise("ERROR", "no such index: %s", (s.schema and (s.schema .. ".") or "") .. s.name)
end

-- A trigger ON its table (trigger.c get_trigger_oid): the table first, then the trigger.
local function trigger_comment(session, s, text)
  local dbs = session.dbs
  local _, def = dbs:find(s.table_schema, s.table)
  for _, schema in ipairs(schemas(session, s.schema)) do
    local d, sc = dbs:unit_of(schema)
    local row = d.catalog:find_trigger(sc, s.name)
    if row then
      local ts = require("flatql.parser").parse(tostring(row[6]))[1]
      if lower(ts.table) == lower(def.name) then
        writable(session, schema)
        return d.catalog:set_comment(sc, def.name, "trigger", row[2], text)
      end
    end
  end
  E.raise("ERROR", 'trigger "%s" for table "%s" does not exist', s.name, def.name)
end

-- A sequence's (sequence.lua): tbl_name its name.
local function sequence_comment(session, s, text)
  local seq = require("flatql.sequence")
  local found = seq.find(session, s.schema, s.name)
  writable(session, found.schema)
  local name = tostring(found.row[seq.C.name])
  return found.d.catalog:set_comment(found.sc, name, "sequence", nil, text)
end

-- A domain's (domain.lua): tbl_name its name, as a sequence's.
local function domain_comment(session, s, text)
  local found = assert(require("flatql.domain").find(session, s.schema, s.name))
  writable(session, found.schema)
  return found.d.catalog:set_comment(found.sc, tostring(found.row[2]), "domain", nil, text)
end

-- A server's or a wrapper's, in the current database's unit (med.lua's objects).
local function med_comment(session, s, text)
  local med = require("flatql.med")
  local d = med.unit(session)
  local row
  if s.objtype == "server" then
    row = med.server(d, s.name)
    if not row then
      E.raise("ERROR", 'server "%s" does not exist', s.name)
    end
  else
    row = med.wrapper(d, s.name)
    if not row then
      E.raise("ERROR", 'foreign-data wrapper "%s" does not exist', s.name)
    end
  end
  return d.catalog:set_comment(nil, nil, s.objtype, assert(row)[1], text)
end

---COMMENT ON object IS 'text' | NULL: an empty text is NULL, which drops the comment
---(comment.c CreateComments).
---@param session table
---@param s table the comment statement
---@return integer
function M.run(session, s)
  local text = s.text
  if text == "" then
    text = nil
  end
  local ot = s.objtype
  local undo
  if ot == "index" then
    undo = index_comment(session, s, text)
  elseif ot == "trigger" then
    undo = trigger_comment(session, s, text)
  elseif ot == "server" or ot == "foreign data wrapper" then
    undo = med_comment(session, s, text)
  elseif ot == "sequence" then
    undo = sequence_comment(session, s, text)
  elseif ot == "domain" then
    undo = domain_comment(session, s, text)
  else
    undo = relation(session, s, text)
  end
  session.journal:push(undo)
  return 0
end

-- The catalogs obj_description takes (PostgreSQL's names of its system catalogs): which
-- objects a name is looked for among.
local CATALOGS = {
  pg_class = { "table", "view", "materialized view", "foreign table", "index", "sequence" },
  pg_trigger = { "trigger" },
  pg_type = { "domain" },
  pg_foreign_server = { "server" },
  pg_foreign_data_wrapper = { "foreign data wrapper" },
}

-- A name of a relation as text, [db.]name, into its schema and name (nil: none such).
local function split(session, text)
  local a, b = text:match("^([^.]+)%.([^.]+)$")
  local db = a and session.dbs:database(a)
  if db then
    return db, b
  end
  return nil, text
end

-- The comment of a table, a view or a foreign table named so (by its database's unit).
local function relation_comment(session, text, column)
  local schema, name = split(session, text)
  local ok, found, def = pcall(session.dbs.find, session.dbs, schema, name)
  if not ok then
    return nil, false
  end
  local d, sc = session.dbs:unit_of(found)
  local ot = def.view and "view"
    or def.foreign and "foreign table"
    or def.matview and "materialized view"
    or "table"
  local own = def.comments -- (an undeclared table's, in its file's $schema)
  if column == nil then
    return own and own.table or d.catalog:comment(sc, def.name, ot), true
  end
  local cols = columns_of(session, found, def)
  local cid = type(column) == "number" and column or cols.by_name[lower(tostring(column))]
  local c = cid and cols.columns[cid]
  if not c then
    return nil, true
  end
  local described = own and own.columns[lower(c.name)]
  return described or d.catalog:comment(sc, def.name, "column", c.name), true
end

---obj_description(name [, catalog]): the comment of the object of that name, NULL when it
---has none or there is none. catalog is one of PostgreSQL's names, pg_class by default (a
---table, a view, a foreign table or an index); pg_trigger, pg_foreign_server,
---pg_foreign_data_wrapper.
---@param session table
---@param text string
---@param cat string?
---@return string?
function M.object(session, text, cat)
  local kinds = CATALOGS[lower(cat or "pg_class")]
  if not kinds then
    return nil
  end
  local dbs = session.dbs
  if kinds[1] == "server" or kinds[1] == "foreign data wrapper" then
    local d = dbs:unit_of(dbs.current)
    return d.catalog:comment(nil, nil, kinds[1], text)
  elseif kinds[1] == "domain" then
    local schema, name = split(session, text)
    local found = require("flatql.domain").find(session, schema, name, false)
    return found and found.d.catalog:comment(found.sc, tostring(found.row[2]), "domain") or nil
  end
  if kinds[1] == "table" then
    local found, is = relation_comment(session, text)
    if is then
      return found
    end
  end
  local schema, name = split(session, text)
  for _, sch in ipairs(schemas(session, schema)) do
    local d, sc = dbs:unit_of(sch)
    local ot = kinds[1] == "trigger" and "trigger" or "index"
    local found = d.catalog:comment(sc, nil, ot, name)
    if found then
      return found
    end
    if kinds[1] == "table" and require("flatql.sequence").exists(session, sch, name) then
      return d.catalog:comment(sc, name, "sequence")
    end
  end
  return nil
end

---col_description(table, column): a column's comment; the column by its name or its
---number (from 1), NULL when it has none or there is none.
---@param session table
---@param tbl string
---@param column string|integer
---@return string?
function M.column(session, tbl, column)
  return (relation_comment(session, tbl, column))
end

return M
