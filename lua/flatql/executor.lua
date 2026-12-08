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
  elseif store.fmt and store.fmt.level == "readonly" then
    E.raise(
      "READONLY",
      "table %s is in the %s format, which flatql only reads",
      def.name,
      store.fmt.name
    )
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

-- For an upgrade's rows (upgrade.lua): the checks every write makes.
M.store_value, M.check_row = store_value, check_row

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

-- A statement's RETURNING clause compiled, or nil, and the list its rows go to.
---@return flatql.Returning?, table[]?
local function returning(session, s, def, schema, st, param)
  if not s.returning then
    return nil, nil
  end
  return planner.returning(session, s.returning, def, schema, st, param), {}
end

-- A statement's result: its changes, and with RETURNING its rows.
local function result(n, ret, out)
  if ret then
    return { changes = n, names = ret.names, rows = out }
  end
  return { changes = n }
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
  local ret, out = returning(session, s, def, schema, st, param)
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
    if ret then
      out[#out + 1] = ret.values(row)
    end
  end
  return result(#sources, ret, out)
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
  local ret, out = returning(session, s, def, schema, st, param)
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
      if ret then
        out[#out + 1] = ret.values(new)
      end
    end
  end
  return result(n, ret, out)
end

local function run_delete(session, s, param)
  local schema, def, st = session.dbs:find(s.schema, s.table)
  writable(session, schema, def, st)
  local _, match = selected(session, s, def, st, schema, param)
  local ret, out = returning(session, s, def, schema, st, param)
  local old, kept, removed = st.rows, {}, {}
  for _, row in ipairs(old) do
    if match(row) then
      removed[#removed + 1] = row
    else
      kept[#kept + 1] = row
    end
  end
  if #removed == 0 then
    return result(0, ret, out)
  end
  local saved_max, done = st.maxid, 0
  session.dbs:touch(st)
  session.journal:push(function()
    st.rows, st.maxid = old, saved_max
    for k = 1, done do
      databases.add_keys(st, removed[k])
    end
  end)
  if ret and ret.per_row then
    -- A subquery of RETURNING sees the table as each row's delete leaves it: the rows go
    -- one at a time (as SQLite deletes them).
    local left = old
    for k, row in ipairs(removed) do
      databases.remove_keys(st, row)
      done = k
      local rest = {}
      for _, r in ipairs(left) do
        if r ~= row then
          rest[#rest + 1] = r
        end
      end
      left = rest
      st.rows, st.maxid = rest, nil
      out[#out + 1] = ret.values(row)
    end
    return result(#removed, ret, out)
  end
  for k, row in ipairs(removed) do
    databases.remove_keys(st, row)
    done = k
  end
  st.rows, st.maxid = kept, nil
  if ret then
    for _, row in ipairs(removed) do
      out[#out + 1] = ret.values(row)
    end
  end
  return result(#removed, ret, out)
end

local create_schema

local function run_create_table(session, s)
  local dbs = session.dbs
  local schema = create_schema(session, s, "table")
  local d, sc = dbs:unit_of(schema) -- an attached database is its unit's main
  local unit = d.unit
  if unit.kind == "file" and sc == "main" and s.name:lower() ~= unit.table:lower() then
    E.raise("ERROR", "a database of one file has one table: %s", unit.table)
  end
  local old = d.catalog:def(sc, s.name)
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
  elseif unit.kind ~= "memory" and sc ~= "temp" then
    format = (s.using or (unit.kind == "file" and d.dirs.main.single.ext) or d.format):lower()
    local fmt = dbs.realm:format(format)
    if not fmt then
      E.raise(
        "ERROR",
        "unknown format %s (%s)",
        s.using,
        table.concat(dbs.realm:format_extensions(), ", ")
      )
    end
    local given = {}
    for _, w in ipairs(s.with) do
      given[w.key] = w.value
    end
    storage.options(fmt, given) -- raises on an option the format does not have
    local info = d.dirs[sc]
    local path = info.single and info.single.path
      or databases.join(info.path, s.name .. "." .. format)
    if d.fs.exists(path) and d.pending.removes[path] == nil then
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
  session.journal:push(d.catalog:add_table(sc, s, format))
  -- CHECKs name the table's columns, hold no subquery or parameter.
  planner.checks(session, assert(d.catalog:def(sc, s.name)), s.checks)
  require("flatql.declare").table_created(session, d, sc, s, format)
  if file then
    -- Read the adopted file under its new declaration now: data that does not fit fails
    -- this statement, CHECKs too.
    local undo = dbs:drop_cached(schema, s.name)
    session.journal:push(undo)
    local _, adopted, st = dbs:find(schema, s.name)
    local checks = planner.checks(session, adopted)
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
  local d, sc = dbs:unit_of(schema)
  local unit = d.unit
  if unit.kind == "file" and sc == "main" then
    E.raise("ERROR", "a database of one file has one table: %s", unit.table)
  end
  if dbs:exists(schema, s.name) then
    if s.if_not_exists then
      return 0
    end
    local old = d.catalog:def(sc, s.name)
    E.raise("ERROR", "%s %s already exists", old and old.view and "view" or "table", s.name)
  end
  if schema ~= "temp" then
    check_view_tables(session, s.select, schema, s.name, {})
  end
  session.journal:push(d.catalog:add_view(sc, s))
  require("flatql.declare").view_created(session, d, sc, s)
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
    local d, sc = dbs:unit_of(schema)
    local def = d.catalog:def(sc, s.name)
    if def and not def.view then
      E.raise("ERROR", "use DROP TABLE to delete table %s", def.name)
    elseif def then
      if dbs:readonly_schema(schema) then
        E.raise("READONLY", "attempt to write a readonly database")
      end
      session.journal:push(d.catalog:remove_table(sc, def.name))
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
  end
  local d, sc = dbs:unit_of(schema)
  if d.unit.kind == "file" and sc == "main" then
    E.raise("ERROR", "the one table of a database of one file cannot be dropped")
  end
  local undo_rows = dbs:drop_store(schema, def.name)
  local undo_catalog = d.catalog:remove_table(sc, def.name)
  session.journal:push(function()
    undo_catalog()
    undo_rows()
  end)
  return 0
end

-- Databases (design 7.4) ----------------------------------------------------------------

local function writable_unit(session)
  if session.dbs.readonly then
    E.raise("READONLY", "attempt to write a readonly database")
  end
end

local function run_create_database(session, s)
  writable_unit(session)
  local undo = session.dbs:create_database(s.name, s.if_not_exists)
  if undo then
    session.journal:push(undo)
  end
  return 0
end

local function run_drop_database(session, s)
  writable_unit(session)
  local undo = session.dbs:drop_database(s.name, s.if_exists)
  if undo then
    session.journal:push(undo)
  end
  return 0
end

-- ATTACH: the file is an expression (attach.c), a parameter often.
local function run_attach(session, s, param)
  local cx = planner.context(session, nil, param)
  local v = planner.compile(s.file, cx).f({})
  if v == NULL or type(v) == "table" and not T.is_real(v) then
    E.raise("ERROR", "unable to open database: the file name must be text")
  end
  local path = T.is_real(v) and T.format_real(v.n) or tostring(v)
  session.dbs:attach(path, s.name)
  return 0
end

-- Transactions (vdbe.c OP_AutoCommit, OP_Savepoint) ------------------------------------

-- The isolation level of the next transaction: SET TRANSACTION's (once), else the
-- session's (SET SESSION CHARACTERISTICS), else nil (the databases' default).
function M.take_level(session)
  local level = session.next_isolation
  session.next_isolation = nil
  return level or session.session_isolation
end

-- Whether a db:transaction() is running: its savepoint is a frame SQL cannot end.
local function in_lua_transaction(session)
  for _, sp in ipairs(session.savepoints) do
    if sp.frame then
      return true
    end
  end
  return false
end

-- A transaction begins (BEGIN, or SAVEPOINT outside one).
local function start(session, level, mode)
  local ok, err = pcall(session.dbs.begin, session.dbs, level, mode)
  if not ok then
    session.dbs:finish()
    error(err, 0)
  end
  local journal = session.journal
  journal.depth = journal.depth + 1
  session.tx = { mark = journal:mark() }
end

-- The transaction ends: committed (on a failure everything is undone and the error
-- raised: the transaction is over either way) or rolled back.
local function finish(session, keep)
  local tx = session.tx
  local journal = session.journal
  session.tx, session.savepoints = nil, {}
  journal.depth = journal.depth - 1
  if keep then
    local ok, err = pcall(M.commit, session, tx.mark)
    session.dbs:finish()
    if not ok then
      error(err, 0)
    end
    journal:release(tx.mark)
  else
    journal:rollback(tx.mark)
    session.dbs:finish()
  end
end

-- The savepoint of that name, the latest first, not looking past a db:transaction().
local function savepoint(session, name)
  local sps = session.savepoints
  local key = name:lower()
  for i = #sps, 1, -1 do
    if sps[i].frame then
      break
    elseif sps[i].name == key then
      return i
    end
  end
  E.raise("ERROR", "no such savepoint: %s", name)
end

local function level_of(name)
  return databases.isolation_level(name)
end

local CONTROL = {}

function CONTROL.begin(session, s)
  if session.journal.depth > 0 then
    E.raise("ERROR", "cannot start a transaction within a transaction")
  end
  local level = s.isolation and level_of(s.isolation) or M.take_level(session)
  start(session, level, s.mode)
end

function CONTROL.commit(session)
  if session.journal.depth == 0 then
    E.raise("ERROR", "cannot commit - no transaction is active")
  elseif in_lua_transaction(session) then
    E.raise("ERROR", "cannot commit inside db:transaction()")
  end
  finish(session, true)
end

function CONTROL.rollback(session)
  if session.journal.depth == 0 then
    E.raise("ERROR", "cannot rollback - no transaction is active")
  elseif in_lua_transaction(session) then
    E.raise("ERROR", "cannot rollback inside db:transaction()")
  end
  finish(session, false)
end

function CONTROL.savepoint(session, s)
  local starts = session.journal.depth == 0
  if starts then
    start(session, M.take_level(session))
  end
  local sps = session.savepoints
  sps[#sps + 1] = { name = s.name:lower(), mark = session.journal:mark(), starts = starts }
end

function CONTROL.release(session, s)
  local i = savepoint(session, s.name)
  local sps = session.savepoints
  local starts = sps[i].starts
  for k = #sps, i, -1 do
    sps[k] = nil
  end
  if starts then
    finish(session, true) -- the savepoint that began the transaction commits it
  end
end

function CONTROL.rollback_to(session, s)
  local i = savepoint(session, s.name)
  local sps = session.savepoints
  session.journal:rollback(sps[i].mark)
  for k = #sps, i + 1, -1 do
    sps[k] = nil
  end
end

function CONTROL.set_isolation(session, s)
  local level = level_of(s.isolation)
  if s.scope == "session" then
    session.session_isolation = level
  elseif session.journal.depth > 0 then
    E.raise("ERROR", "SET TRANSACTION sets the next transaction: run it before BEGIN")
  else
    session.next_isolation = level
  end
end

-- PRAGMA (pragma.c): the ones flatql has; the others are refused.
local STD_TYPES = { ANY = true, BLOB = true, INT = true, INTEGER = true, REAL = true, TEXT = true }
local function on(v)
  local w = tostring(v):lower()
  return w == "1" or w == "on" or w == "yes" or w == "true"
end

local function run_pragma(session, s)
  local dbs = session.dbs
  local name = s.name:lower()
  if name == "isolation_level" then
    if s.value == nil then
      return { names = { "isolation_level" }, rows = { { dbs.isolation } } }
    end
    local level = require("flatql.catalog").SETTINGS.isolation_level(s.value)
    if not level then
      E.raise("ERROR", "unknown isolation level %s", tostring(s.value))
    elseif dbs:readonly_schema("main") then
      E.raise("READONLY", "attempt to write a readonly database")
    end
    session.journal:push(dbs.catalog:set_setting("isolation_level", level))
    return { changes = 0 }
  elseif name == "backup_keep" then
    -- The backups of upgrades kept per extension (design 16.8), main's or the schema's.
    local schema = s.schema and dbs:need_database(s.schema) or "main"
    local d = dbs:unit_of(schema)
    if s.value == nil then
      return { names = { "backup_keep" }, rows = { { require("flatql.backup").keep(d) } } }
    end
    local n = require("flatql.catalog").SETTINGS.backup_keep(s.value)
    if not n then
      E.raise("ERROR", "backup_keep takes a number of backups, 0 or more")
    elseif dbs:readonly_schema(schema) then
      E.raise("READONLY", "attempt to write a readonly database")
    end
    session.journal:push(d.catalog:set_setting("backup_keep", n))
    return { changes = 0 }
  elseif name == "busy_timeout" then
    if s.value ~= nil then
      local n = tonumber(s.value)
      if not n then
        E.raise("ERROR", "busy_timeout takes a number of milliseconds")
      end
      ---@cast n number
      dbs.busy_timeout = n > 0 and math.floor(n) or 0
      for _, a in ipairs(dbs:attachments()) do
        a.dbs.busy_timeout = dbs.busy_timeout
      end
    end
    return { names = { "timeout" }, rows = { { dbs.busy_timeout or 0 } } }
  elseif name == "foreign_keys" then
    if s.value == nil then
      return { names = { "foreign_keys" }, rows = { { 0 } } }
    elseif on(s.value) then
      E.raise("UNSUPPORTED", "foreign keys is not supported yet (phase 3)")
    end
    return { changes = 0 }
  elseif name == "table_info" then
    local rows = {}
    local names = { "cid", "name", "type", "notnull", "dflt_value", "pk" }
    if s.value == nil then
      return { names = names, rows = rows }
    end
    local ok, schema, def = pcall(dbs.find, dbs, s.schema, tostring(s.value))
    if not ok then
      if E.is(schema) and not E.is(schema, "ERROR") then
        error(schema, 0)
      end
      return { names = names, rows = rows } -- no such table: no rows, as SQLite
    end
    if def.view then
      def = planner.view_def(session, schema, def) -- pragma.c:1231
    end
    for cid, c in ipairs(def.columns) do
      local ty = c.type or ""
      if STD_TYPES[ty:upper()] then
        ty = ty:upper() -- a standard type's name, as SQLite keeps it (build.c:1629)
      end
      rows[cid] = {
        cid - 1,
        c.name,
        ty,
        c.declared_notnull and 1 or 0,
        c.default_sql or NULL,
        c.pk or 0,
      }
    end
    return { names = names, rows = rows }
  elseif name == "table_list" or name == "database_list" then
    local sql = "SELECT * FROM flatql." .. name
    if s.schema and name == "table_list" then
      sql = sql .. " WHERE schema = ?"
    end
    local q = require("flatql.parser").parse(sql)[1]
    local plan = planner.select(session, q, function()
      return s.schema and (dbs:database(s.schema) or s.schema) or NULL
    end)
    return { names = plan.names, rows = plan.run() }
  end
  E.raise("UNSUPPORTED", "PRAGMA %s is not supported", s.name)
end

local WRITES = {
  insert = true,
  update = true,
  delete = true,
  create_table = true,
  drop_table = true,
  create_view = true,
  drop_view = true,
  create_database = true,
  drop_database = true,
  create_extension = true,
  drop_extension = true,
  alter_extension = true,
  restore_backup = true,
}

-- Where a statement's error happened, when the error does not say.
local function located(res, s)
  if E.is(res) and not res.line then
    res.file, res.line, res.col = res.file or "<sql>", s.line, s.col
  end
  return res
end

---Run one statement. A SELECT (and a PRAGMA that gives a value) returns { names =
---{...}, rows = { {values}... } }; any other statement { changes = n }, an INSERT, UPDATE
---or DELETE with RETURNING both (its rows given once every change is done). A failure undoes
---the statement and raises. Outside a transaction (BEGIN, SAVEPOINT, db:transaction) a
---statement is one, committed when it ends.
---cache: a table of the statement's own where a SELECT keeps its plan, used again while
---nothing it depends on changed (Dbs:generation); param must then read the values of
---each run (a prepared statement's).
---@param session table { dbs, realm, journal, savepoints }
---@param s table a parsed statement
---@param param fun(e: table): flatql.Value the value of a parameter
---@param cache table?
---@return table
function M.run(session, s, param, cache)
  T.refresh_locale()
  session.now = nil -- a statement's own time (date.lua)
  -- A subquery that reads no outer row is computed once per statement (planner rows_of).
  session.runs = (session.runs or 0) + 1
  local k = s.kind
  local control = CONTROL[k]
  if control then
    local ok, res = pcall(control, session, s)
    if not ok then
      error(located(res, s), 0)
    end
    return { changes = 0 }
  end
  local journal = session.journal
  local dbs = session.dbs
  local autocommit = journal.depth == 0
  if autocommit then
    -- An upgrade holds EXCLUSIVE (design 16.7 step 2).
    local mode = k == "alter_extension" and "exclusive" or nil
    local ok, err = pcall(dbs.begin, dbs, M.take_level(session), mode)
    if not ok then
      dbs:finish()
      error(located(err, s), 0)
    end
  else
    dbs:statement()
  end
  local mark = journal:mark()
  local ok, res = pcall(function()
    dbs:access(WRITES[k] or (k == "pragma" and s.value ~= nil) or false)
    if k == "select" then
      local plan
      if cache and cache.plan and cache.gen == dbs:generation() then
        plan = cache.plan
      else
        plan = planner.select(session, s, param)
        if cache then
          cache.plan, cache.gen = plan, dbs:generation()
        end
      end
      return { names = plan.names, rows = plan.run() }
    elseif k == "insert" or k == "update" or k == "delete" then
      local fn = k == "insert" and run_insert or k == "update" and run_update or run_delete
      if s.ctes then
        -- Its WITH clause: for its SELECT and subqueries (never its target table).
        return planner.with_ctes(session, s.ctes, nil, fn, session, s, param)
      end
      return fn(session, s, param)
    elseif k == "create_table" then
      return { changes = run_create_table(session, s) }
    elseif k == "drop_table" then
      return { changes = run_drop_table(session, s) }
    elseif k == "create_view" then
      return { changes = run_create_view(session, s) }
    elseif k == "drop_view" then
      return { changes = run_drop_view(session, s) }
    elseif k == "pragma" then
      return run_pragma(session, s)
    elseif k == "use" then
      dbs:use(s.name)
      return { changes = 0 }
    elseif k == "create_database" then
      return { changes = run_create_database(session, s) }
    elseif k == "drop_database" then
      return { changes = run_drop_database(session, s) }
    elseif k == "attach" then
      return { changes = run_attach(session, s, param) }
    elseif k == "detach" then
      dbs:detach(s.name, not autocommit)
      return { changes = 0 }
    elseif k == "create_extension" then
      return { changes = require("flatql.declare").create(session, s) }
    elseif k == "drop_extension" then
      return { changes = require("flatql.declare").drop(session, s) }
    elseif k == "alter_extension" then
      return { changes = require("flatql.declare").alter(session, s) }
    elseif k == "restore_backup" then
      return { changes = require("flatql.backup").restore(session, s) }
    elseif k == "load" then
      -- For this handle only, not undone by ROLLBACK (as ATTACH): design 16.4.
      dbs.realm:enable(s.name, "session")
      return { changes = 0 }
    end
    error("unknown statement " .. tostring(k))
  end)
  if ok and autocommit then
    -- Outside a transaction a statement is one: its changes reach the files now.
    local cok, cerr = pcall(dbs.commit, dbs)
    if not cok then
      journal:rollback(mark)
      pcall(dbs.invalidate, dbs) -- failing, it is tried again at the next
      dbs:finish()
      error(cerr, 0)
    end
  end
  if not ok then
    journal:rollback(mark)
    if autocommit then
      dbs:finish()
    end
    error(located(res, s), 0)
  end
  if autocommit then
    dbs:finish()
  end
  journal:release(mark)
  if session.dbs.realm.notices[1] then
    require("flatql.declare").flush(session)
  end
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
