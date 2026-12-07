-- The executor (ARCHITECTURE.md#a-statement): runs one parsed statement on a session's
-- databases. SELECT runs the planner's plan; INSERT, UPDATE and DELETE change a table's
-- rows and indexes, checking its declared types (STRICT), NOT NULL, CHECK, PRIMARY KEY and
-- UNIQUE; CREATE and DROP TABLE and VIEW change the catalog. Every change pushes its undo
-- on the session's journal, so a statement that fails leaves nothing behind (txn.lua).
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local planner = require("flatql.planner")
local databases = require("flatql.databases")
local storage = require("flatql.storage")

local NULL = T.NULL
local truth = T.truth

local function writable(session, schema, def, store)
  if def.view then
    E.raise("ERROR", "cannot modify %s because it is a view", def.name)
  elseif store.readonly then
    E.raise("ERROR", "table %s.%s may not be modified", schema, def.name)
  elseif session.dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  session.dbs:materialize(store)
end

local function default_of(session, def, cid)
  return planner.default_value(session, def, cid)
end

-- A value checked against its column's declared type (STRICT: converted without loss, or
-- refused; design 7.7).
local function store_value(def, cid, v, session)
  local col = def.columns[cid]
  local c = T.coerce(v, col.affinity)
  if c == nil and def.inferred then
    -- An inferred type widens instead of refusing (design 7.7): INTEGER to REAL, else to
    -- ANY (TEXT in CSV, which holds any value as text).
    local old = col.affinity
    local wide = (old == "INTEGER" and T.coerce(v, "REAL") ~= nil) and "REAL"
      or (def.text and "TEXT" or "ANY")
    col.affinity = wide
    if session then
      session.journal:push(function()
        col.affinity = old
      end)
    end
    c = T.coerce(v, wide)
  end
  if c == nil then
    E.raise(
      "MISMATCH",
      "cannot store %s value in %s column %s.%s",
      T.typeof(v):upper(),
      col.type or col.affinity,
      def.name,
      col.name
    )
  end
  return c
end

-- NOT NULL, then CHECK (insert.c sqlite3GenerateConstraintChecks); UNIQUE comes after.
local function check_row(session, def, row)
  for cid, col in ipairs(def.columns) do
    if col.notnull and row[cid] == NULL then
      E.raise("CONSTRAINT", "NOT NULL constraint failed: %s.%s", def.name, col.name)
    end
  end
  local checks = planner.checks(session, def)
  if checks then
    checks(row)
  end
end

-- The largest INTEGER PRIMARY KEY in a store (cached; nil after a delete).
local function maxid(st)
  if st.maxid == nil then
    local m = 0
    local cid = st.def.rowid
    for _, row in ipairs(st.rows) do
      local v = row[cid]
      if type(v) == "number" and v > m then
        m = v
      end
    end
    st.maxid = m
  end
  return st.maxid
end

local function insert_row(session, def, st, row)
  local cid = def.rowid
  local saved_max, saved_seq = st.maxid, st.seq
  if cid and row[cid] == NULL then
    -- The next integer, as SQLite's rowid (AUTOINCREMENT: never one used before).
    local n = maxid(st)
    if def.autoincrement and (st.seq or 0) > n then
      n = st.seq
    end
    if n >= T.MAXINT then
      E.raise("ERROR", "database or disk is full")
    end
    row[cid] = n + 1
  end
  for i = 1, #def.columns do
    row[i] = store_value(def, i, row[i], session)
  end
  check_row(session, def, row)
  databases.add_keys(st, row)
  st.rows[#st.rows + 1] = row
  session.dbs:touch(st)
  if cid then
    local id = row[cid]
    if id > maxid(st) then
      st.maxid = id
    end
    if def.autoincrement and id > (st.seq or 0) then
      st.seq = id
    end
  end
  session.journal:push(function()
    st.rows[#st.rows] = nil
    databases.remove_keys(st, row)
    st.maxid, st.seq = saved_max, saved_seq
  end)
end

local function run_insert(session, s, param)
  local schema, def, st = session.dbs:find(s.schema, s.table)
  writable(session, schema, def, st)
  local ncols = #def.columns
  local targets = {}
  if s.columns then
    for i, name in ipairs(s.columns) do
      local cid = def.by_name[name:lower()]
      if not cid then
        E.raise("ERROR", "table %s has no column named %s", def.name, name)
      end
      targets[i] = cid
    end
  else
    for i = 1, ncols do
      targets[i] = i
    end
  end
  local sources
  if s.default_values then
    sources = { {} }
    targets = {}
  elseif s.rows then
    local cx = planner.context(session, nil, param)
    sources = {}
    for r, exprs in ipairs(s.rows) do
      if #exprs ~= #targets then
        if s.columns then
          E.raise("ERROR", "%d values for %d columns", #exprs, #targets)
        end
        E.raise(
          "ERROR",
          "table %s has %d columns but %d values were supplied",
          def.name,
          ncols,
          #exprs
        )
      end
      local vals = {}
      for i, e in ipairs(exprs) do
        vals[i] = planner.value(e, cx)
      end
      sources[r] = vals
    end
  else
    local plan = planner.select(session, s.select, param)
    if #plan.names ~= #targets then
      if s.columns then
        E.raise("ERROR", "%d values for %d columns", #plan.names, #targets)
      end
      E.raise(
        "ERROR",
        "table %s has %d columns but %d values were supplied",
        def.name,
        ncols,
        #plan.names
      )
    end
    sources = plan.run()
  end
  for _, vals in ipairs(sources) do
    local row, given = {}, {}
    for i, cid in ipairs(targets) do
      row[cid], given[cid] = vals[i], true
    end
    for cid = 1, ncols do
      if not given[cid] then
        row[cid] = default_of(session, def, cid)
      end
    end
    insert_row(session, def, st, row)
  end
  return #sources
end

-- The rows of a table a WHERE selects: by index when it can, else by scan.
local function selected(session, s, def, st, schema, param)
  local scope = { def = def, schema = schema, alias = s.alias, store = st }
  local cx = planner.context(session, scope, param)
  cx.clause = "where"
  local where = s.where and planner.compile(s.where, cx)
  local only = planner.lookup(s.where, cx, st)
  local set
  if only then
    set = {}
    for _, r in ipairs(only) do
      set[r] = true
    end
  end
  return cx,
    function(row)
      if set and not set[row] then
        return false
      end
      return not where or truth(where.f(row)) == true
    end
end

local function run_update(session, s, param)
  local schema, def, st = session.dbs:find(s.schema, s.table)
  writable(session, schema, def, st)
  local cx, match = selected(session, s, def, st, schema, param)
  cx.clause = "set"
  local sets = {}
  for i, a in ipairs(s.set) do
    local cid = def.by_name[a.column:lower()]
    if not cid then
      E.raise("ERROR", "no such column: %s", a.column)
    end
    sets[i] = { cid = cid, x = planner.compile(a.expr, cx) }
  end
  local n = 0
  local rows = st.rows
  for pos = 1, #rows do
    local old = rows[pos]
    if match(old) then
      local new = {}
      for i = 1, #old do
        new[i] = old[i]
      end
      for _, a in ipairs(sets) do
        new[a.cid] = a.x.f(old) -- every SET reads the row as it was
      end
      for _, a in ipairs(sets) do
        new[a.cid] = store_value(def, a.cid, new[a.cid], session)
      end
      check_row(session, def, new)
      databases.remove_keys(st, old)
      local ok, err = pcall(databases.add_keys, st, new)
      if not ok then
        databases.add_keys(st, old)
        error(err, 0)
      end
      rows[pos] = new
      storage.replaced(st, old, new)
      session.dbs:touch(st)
      local saved_max = st.maxid
      if def.rowid then
        st.maxid = nil
      end
      session.journal:push(function()
        databases.remove_keys(st, new)
        databases.add_keys(st, old)
        rows[pos] = old
        st.maxid = saved_max
      end)
      n = n + 1
    end
  end
  return n
end

local function run_delete(session, s, param)
  local schema, def, st = session.dbs:find(s.schema, s.table)
  writable(session, schema, def, st)
  local _, match = selected(session, s, def, st, schema, param)
  local old, kept, removed = st.rows, {}, {}
  for _, row in ipairs(old) do
    if match(row) then
      removed[#removed + 1] = row
    else
      kept[#kept + 1] = row
    end
  end
  if #removed == 0 then
    return 0
  end
  for _, row in ipairs(removed) do
    databases.remove_keys(st, row)
  end
  local saved_max = st.maxid
  st.rows, st.maxid = kept, nil
  session.dbs:touch(st)
  session.journal:push(function()
    st.rows, st.maxid = old, saved_max
    for _, row in ipairs(removed) do
      databases.add_keys(st, row)
    end
  end)
  return #removed
end

local create_schema

local function run_create_table(session, s)
  local dbs = session.dbs
  local schema = create_schema(session, s, "table")
  local unit = dbs.unit
  if unit.kind == "file" and schema == "main" and s.name:lower() ~= unit.table:lower() then
    E.raise("ERROR", "a database of one file has one table: %s", unit.table)
  end
  local old = dbs.catalog:def(schema, s.name)
  if old then
    if s.if_not_exists then
      return 0
    end
    E.raise("ERROR", "%s %s already exists", old.view and "view" or "table", s.name)
  end
  -- A file of that name not yet recorded is adopted: the declaration then checks its data
  -- (design 7.5); else the table's format is USING's, or the handle's (json by default).
  local file = dbs:data_file(schema, s.name)
  local format
  if file then
    if s.using and s.using:lower() ~= file.ext then
      E.raise("ERROR", "the file %s is %s, not %s", file.file, file.ext, s.using)
    end
    format = file.ext
  elseif unit.kind ~= "memory" and schema ~= "temp" then
    format = (s.using or (unit.kind == "file" and dbs.dirs.main.single.ext) or dbs.format):lower()
    if not storage.format(format) then
      E.raise("ERROR", "unknown format %s (json, jsonc, csv, yaml, yml)", s.using)
    end
    local info = dbs.dirs[schema]
    local path = info.single and info.single.path
      or databases.join(info.path, s.name .. "." .. format)
    if dbs.fs.exists(path) then
      E.raise("ERROR", "the file %s already exists", path)
    end
  end
  -- Collations exist, DEFAULTs are constant.
  for _, c in ipairs(s.columns) do
    if c.collate then
      session.realm:collation(c.collate)
    end
    if c.default then
      local cx = planner.context(session, nil, function()
        return NULL
      end)
      cx.default_of = c.name
      planner.compile(c.default, cx)
    end
  end
  for _, u in ipairs(s.primary_key and { s.primary_key } or {}) do
    for _, k in ipairs(u.columns) do
      if k.collate then
        session.realm:collation(k.collate)
      end
    end
  end
  for _, u in ipairs(s.unique) do
    for _, k in ipairs(u.columns) do
      if k.collate then
        session.realm:collation(k.collate)
      end
    end
  end
  session.journal:push(dbs.catalog:add_table(schema, s, format))
  -- CHECKs name the table's columns, hold no subquery or parameter.
  planner.checks(session, assert(dbs.catalog:def(schema, s.name)), s.checks)
  if file then
    -- Read the adopted file under its new declaration now: data that does not fit fails
    -- this statement, CHECKs too.
    local undo = dbs:drop_cached(schema, s.name)
    session.journal:push(undo)
    local _, d, st = dbs:find(schema, s.name)
    local checks = planner.checks(session, d)
    if checks then
      for _, row in ipairs(st.rows) do
        checks(row)
      end
    end
  end
  return 0
end

-- The database of a CREATE (TABLE or VIEW): temp, the one named, else the current one.
function create_schema(session, s, what)
  local dbs = session.dbs
  local schema
  if s.temp then
    if s.schema and dbs:database(s.schema) ~= "temp" then
      E.raise("ERROR", "temporary %s name must be unqualified", what)
    end
    schema = "temp"
  elseif s.schema then
    schema = dbs:need_database(s.schema)
  else
    schema = dbs.current
  end
  if schema == "flatql" then
    E.raise("ERROR", "cannot create a %s in the flatql database", what)
  elseif dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  return schema
end

-- The databases a query names (FROM, subqueries, IN table): a view not TEMP may read only
-- its own (attach.c sqlite3FixSrcList), and the flatql database.
local function check_view_tables(session, node, schema, name, seen)
  if seen[node] then
    return
  end
  seen[node] = true
  local function check(db)
    local d = db and session.dbs:database(db)
    if d and d ~= schema and d ~= "flatql" then
      E.raise("ERROR", "view %s cannot reference objects in database %s", name, db)
    end
  end
  for _, f in ipairs(node.from or {}) do
    if not f.select then
      check(f.schema)
    end
  end
  if node.kind == "inlist" and node.table then
    check(node.table.schema)
  end
  for _, v in pairs(node) do
    if type(v) == "table" and getmetatable(v) == nil then
      check_view_tables(session, v, schema, name, seen)
    end
  end
end

-- CREATE VIEW: recorded with its query's text; the query is planned when a statement
-- reads the view (as SQLite, which checks its names then).
local function run_create_view(session, s)
  local dbs = session.dbs
  local schema = create_schema(session, s, "view")
  local unit = dbs.unit
  if unit.kind == "file" and schema == "main" then
    E.raise("ERROR", "a database of one file has one table: %s", unit.table)
  end
  if dbs:exists(schema, s.name) then
    if s.if_not_exists then
      return 0
    end
    local old = dbs.catalog:def(schema, s.name)
    E.raise("ERROR", "%s %s already exists", old and old.view and "view" or "table", s.name)
  end
  if schema ~= "temp" then
    check_view_tables(session, s.select, schema, s.name, {})
  end
  session.journal:push(dbs.catalog:add_view(schema, s))
  return 0
end

local function run_drop_view(session, s)
  local dbs = session.dbs
  local schemas
  if s.schema then
    schemas = { dbs:need_database(s.schema) }
  else
    schemas = { "temp", dbs.current }
  end
  for _, schema in ipairs(schemas) do
    local def = dbs.catalog:def(schema, s.name)
    if def and not def.view then
      E.raise("ERROR", "use DROP TABLE to delete table %s", def.name)
    elseif def then
      if dbs:readonly_schema(schema) then
        E.raise("READONLY", "attempt to write a readonly database")
      end
      session.journal:push(dbs.catalog:remove_table(schema, def.name))
      return 0
    end
  end
  if s.if_exists then
    return 0
  end
  E.raise("ERROR", "no such view: %s", (s.schema and (s.schema .. ".") or "") .. s.name)
end

local function run_drop_table(session, s)
  local dbs = session.dbs
  local ok, schema, def = pcall(dbs.find, dbs, s.schema, s.name)
  if not ok then
    if s.if_exists and E.is(schema) then
      return 0
    end
    error(schema, 0)
  end
  if def.view then
    E.raise("ERROR", "use DROP VIEW to delete view %s", def.name)
  elseif schema == "flatql" then
    E.raise("ERROR", "table %s.%s may not be dropped", schema, def.name)
  elseif dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  elseif dbs.unit.kind == "file" and schema == "main" then
    E.raise("ERROR", "the one table of a database of one file cannot be dropped")
  end
  local undo_rows = dbs:drop_store(schema, def.name)
  local undo_catalog = dbs.catalog:remove_table(schema, def.name)
  session.journal:push(function()
    undo_catalog()
    undo_rows()
  end)
  return 0
end

---Run one statement. A SELECT returns { names = {...}, rows = { {values}... } }; any
---other statement { changes = n }. A failure undoes the statement and raises.
---@param session table { dbs, realm, journal }
---@param s table a parsed statement
---@param param fun(e: table): flatql.Value the value of a parameter
---@return table
function M.run(session, s, param)
  T.refresh_locale()
  session.now = nil -- a statement's own time (date.lua)
  -- A subquery that reads no outer row is computed once per statement (planner rows_of).
  session.runs = (session.runs or 0) + 1
  local journal = session.journal
  if journal.depth == 0 then
    session.dbs:begin()
  else
    session.dbs:statement()
  end
  local mark = journal:mark()
  local ok, res = pcall(function()
    local k = s.kind
    if k == "select" then
      local plan = planner.select(session, s, param)
      return { names = plan.names, rows = plan.run() }
    elseif k == "insert" then
      return { changes = run_insert(session, s, param) }
    elseif k == "update" then
      return { changes = run_update(session, s, param) }
    elseif k == "delete" then
      return { changes = run_delete(session, s, param) }
    elseif k == "create_table" then
      return { changes = run_create_table(session, s) }
    elseif k == "drop_table" then
      return { changes = run_drop_table(session, s) }
    elseif k == "create_view" then
      return { changes = run_create_view(session, s) }
    elseif k == "drop_view" then
      return { changes = run_drop_view(session, s) }
    elseif k == "use" then
      session.dbs:use(s.name)
      return { changes = 0 }
    end
    error("unknown statement " .. tostring(k))
  end)
  if ok and journal.depth == 0 then
    -- Outside a transaction a statement is one: its changes reach the files now.
    local cok, cerr = pcall(session.dbs.commit, session.dbs)
    if not cok then
      ok, res = false, cerr
      journal:rollback(mark)
      pcall(session.dbs.invalidate, session.dbs) -- failing, it is tried again at the next
      error(res, 0)
    end
  end
  if not ok then
    journal:rollback(mark)
    if E.is(res) and not res.line then
      res.file, res.line, res.col = res.file or "<sql>", s.line, s.col
    end
    error(res, 0)
  end
  journal:release(mark)
  return res
end

---Commit what the transaction changed (db:transaction's end); on a failure undo back to
---mark and read the files again.
function M.commit(session, mark)
  local ok, err = pcall(session.dbs.commit, session.dbs)
  if not ok then
    session.journal:rollback(mark)
    pcall(session.dbs.invalidate, session.dbs)
    error(err, 0)
  end
end

return M
