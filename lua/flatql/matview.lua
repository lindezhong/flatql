-- Materialized views (PostgreSQL's CREATE MATERIALIZED VIEW: createas.c, matview.c): a
-- table its query fills, with a data file of its database as a table has. flatql.tables
-- records it as type matview, sql its CREATE MATERIALIZED VIEW (its columns named), and
-- whether REFRESH has filled it (populated). Only REFRESH writes it; reading it before it
-- is filled fails (execUtils.c ExecCheckRelationsScannable).
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local declare = require("flatql.declare")
local planner = require("flatql.planner")

local NULL = T.NULL

local M = {}

---Set by the executor: create_schema(session, s, what), check_tables(session, select,
---schema, name, seen, what) (the databases a query reads), create_table(session, s, param),
---drop_table(session, s), refill(session, schema, def, st, rows) (its rows replaced, in
---the transaction).
M.exec = nil ---@type table

local function no_param()
  E.raise("ERROR", "materialized views may not be defined using bound parameters")
end

---The text flatql.tables keeps: CREATE MATERIALIZED VIEW name (columns) AS query.
---@param name string
---@param columns string[]
---@param select_sql string
---@return string
function M.sql_of(name, columns, select_sql)
  local cols = {}
  for i, c in ipairs(columns) do
    cols[i] = catalog.quote_name(c)
  end
  return ("CREATE MATERIALIZED VIEW %s (%s) AS %s"):format(
    catalog.quote_name(name),
    table.concat(cols, ", "),
    select_sql
  )
end

---A matview's text with its name or its columns changed (ALTER MATERIALIZED VIEW ...
---RENAME): made again from its query's text.
---@param sql string
---@param name string
---@param columns string[]
---@return string
function M.renamed(sql, name, columns)
  local s = require("flatql.parser").parse(sql)[1]
  return M.sql_of(name, columns, s.select_sql)
end

---CREATE MATERIALIZED VIEW [IF NOT EXISTS] v [(columns)] [USING format] [WITH (...)] AS
---query [WITH [NO] DATA] (createas.c ExecCreateTableAs): a table of the query's columns,
---filled unless WITH NO DATA. Its query reads its database's tables, as a view's does.
---@param session table
---@param s table
---@return integer
function M.create(session, s)
  local dbs = session.dbs
  local schema = M.exec.create_schema(session, s, "materialized view")
  if schema == "temp" then
    E.raise("ERROR", "materialized views must not use temporary objects") -- analyze.c:3205
  end
  local d, sc = dbs:unit_of(schema)
  if
    dbs:exists(schema, s.name)
    or d.catalog:def(sc, s.name)
    or d.catalog:find_index(sc, s.name)
    or require("flatql.sequence").exists(session, schema, s.name)
  then
    if s.if_not_exists then
      declare.notify(session, "notice", 'relation "%s" already exists, skipping', s.name)
      return 0
    end
    E.raise("ERROR", 'relation "%s" already exists', s.name)
  end
  require("flatql.domain").refuse_name(session, schema, s.name)
  -- Its query reads its own database's tables (and flatql's), as a view's.
  M.exec.check_tables(session, s.select, schema, s.name, {}, "materialized view")
  local query =
    planner.view_query({ sql = "CREATE MATERIALIZED VIEW x AS " .. s.select_sql }, schema)
  local t = {
    kind = "create_table",
    schema = schema,
    name = s.name,
    columns = {},
    unique = {},
    checks = {},
    with = s.with,
    using = s.using,
    as_select = query,
    line = s.line,
    col = s.col,
    matview = { names = s.columns, select_sql = s.select_sql, populated = not s.no_data },
  }
  return M.exec.create_table(session, t, no_param)
end

-- The matview named so: its schema, definition and store.
local function find(session, schema, name)
  local dbs = session.dbs
  local ok, sch, def, st = pcall(dbs.find, dbs, schema, name)
  if not ok then
    error(sch, 0)
  end
  if not def.matview then
    E.raise("ERROR", '"%s" is not a materialized view', def.name)
  end
  return sch, def, st
end

-- A unique index REFRESH ... CONCURRENTLY can match rows by (matview.c
-- is_usable_unique_index): no WHERE, of columns only.
local function usable_unique(def)
  for _, ix in ipairs(def.indexes) do
    if ix.unique and not ix.partial and not ix.where_sql then
      local plain = true
      for _, cid in ipairs(ix.cols) do
        plain = plain and cid > 0
      end
      if plain then
        return true
      end
    end
  end
  return false
end

---REFRESH MATERIALIZED VIEW [CONCURRENTLY] v [WITH [NO] DATA] (matview.c
---ExecRefreshMatView): its rows replaced by its query's, in the transaction; WITH NO DATA
---empties it, unreadable until filled again. CONCURRENTLY's checks are PostgreSQL's; the
---rows are replaced the same way (no other session sees them before the commit).
---@param session table
---@param s table
---@return integer
function M.refresh(session, s)
  local schema, def, st = find(session, s.schema, s.name)
  if s.concurrently and not def.matview.populated then
    E.raise("ERROR", "CONCURRENTLY cannot be used when the materialized view is not populated")
  elseif s.concurrently and s.no_data then
    E.raise("ERROR", "REFRESH options CONCURRENTLY and WITH NO DATA cannot be used together")
  elseif s.concurrently and not usable_unique(def) then
    E.raise("ERROR", 'cannot refresh materialized view "%s.%s" concurrently', schema, def.name)
  end
  local rows = {}
  if not s.no_data then
    local query = planner.view_query({ sql = def.matview.sql }, schema)
    local plan = planner.select(session, query, no_param)
    if #plan.names ~= #def.columns then
      E.raise(
        "ERROR",
        "expected %d columns for '%s' but got %d",
        #def.columns,
        def.name,
        #plan.names
      )
    end
    rows = plan.run()
  end
  M.exec.refill(session, schema, def, st, rows)
  if def.matview.populated == not s.no_data then
    return 0
  end
  local d, sc = session.dbs:unit_of(schema)
  local lname = catalog.lower(def.name)
  session.journal:push(d.catalog:edit({ "tables" }, function(_, r)
    if r[1] == sc and r[3] == "matview" and catalog.lower(tostring(r[2])) == lname then
      local n = {}
      for i = 1, #catalog.SYSTEM.tables do
        n[i] = r[i] == nil and NULL or r[i]
      end
      n[10] = not s.no_data
      return n
    end
    return nil
  end))
  return 0
end

---DROP MATERIALIZED VIEW [IF EXISTS] v, ... [CASCADE | RESTRICT] (tablecmds.c
---RemoveRelations).
---@param session table
---@param s table
---@return integer
function M.drop(session, s)
  local dbs = session.dbs
  for _, n in ipairs(s.names) do
    local ok, _, def = pcall(dbs.find, dbs, n.schema, n.name)
    if not ok then
      if not s.if_exists then
        E.raise("ERROR", 'materialized view "%s" does not exist', n.name)
      end
      declare.notify(session, "notice", 'materialized view "%s" does not exist, skipping', n.name)
    elseif not def.matview then
      E.raise("ERROR", '"%s" is not a materialized view', def.name)
    else
      M.exec.drop_table(
        session,
        { schema = n.schema, name = n.name, matview = true, cascade = s.cascade }
      )
    end
  end
  return 0
end

return M
