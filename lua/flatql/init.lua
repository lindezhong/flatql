-- flatql: a pure-Lua, SQLite-like embedded SQL engine over JSON, CSV and YAML files. The
-- public API (ARCHITECTURE.md#interfaces, design 6 and 13.7): open a database, run
-- statements, read rows, group statements in a transaction. Milestone 3 opens ":memory:";
-- directories and files come with storage.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local U8 = require("flatql.utf8util")
local parser = require("flatql.parser")
local executor = require("flatql.executor")
local databases = require("flatql.databases")
local realm = require("flatql.realm")
local txn = require("flatql.txn")
local cursor = require("flatql.cursor")

local NULL = T.NULL
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")

M._VERSION = require("flatql.version")

---SQL NULL (a sentinel: a Lua nil cannot be stored in a row).
M.NULL = NULL
---A REAL from a Lua number (on Lua 5.1, the only way to give 1.0 as a REAL).
M.real = T.real
---An exact decimal from its text ("0.10") or a Lua number, for a parameter. Raises MISUSE for
---what is no number.
---@param x string|number
---@return flatql.Decimal
function M.decimal(x)
  local v
  if type(x) == "string" then
    v = T.decimal(x)
  elseif type(x) == "number" then
    v = T.real_to_decimal(x)
  end
  if not v then
    E.raise("MISUSE", "not a decimal number: %s", tostring(x))
  end
  ---@cast v flatql.Decimal
  return v
end
---A BLOB from a Lua string.
M.blob = T.blob

---A JSON text as Lua values: objects and arrays as tables (marked so that {} and [] stay
---apart: flatql.json_array / flatql.json_object), null as flatql.NULL. Raises MISUSE for
---text that is not JSON.
---@param text string
---@return any
function M.json_decode(text)
  local tree, err = require("flatql.jsonvalue").parse(text)
  if not tree then
    E.raise("MISUSE", "not JSON: %s", tostring(err))
  end
  ---@cast tree table
  return require("flatql.jsonvalue").to_lua(tree, NULL)
end

---Mark a Lua table as a JSON array or object for parameters (an empty table is an array).
function M.json_array(t)
  return setmetatable(t or {}, require("flatql.jsonvalue").ARRAY_MT)
end
function M.json_object(t)
  return setmetatable(t or {}, require("flatql.jsonvalue").OBJECT_MT)
end

---@class flatql.Database
---@field realm table
---@field dbs table
---@field journal table
---@field closed boolean
---@field n_changes integer changes() (executor.lua counted)
---@field n_total integer total_changes()
---@field last_rowid integer last_insert_rowid()
---@field transforms table? the transform groups SET names (transform.lua)
local DB = {}
DB.__index = DB

local function check_open(self)
  if self.closed then
    E.raise("MISUSE", "the database is closed")
  end
end

-- The upgrades opening found to do (design 16.6): each one ALTER EXTENSION x UPDATE of its
-- own, without downgrade steps. One that fails leaves the extension pending, its tables
-- failing with why, the files as they were.
local function upgrade_declared(db)
  local d = db.dbs
  for _, name in ipairs(d.upgrades or {}) do
    local s = { kind = "alter_extension", name = name, auto = true }
    local ok, err = pcall(executor.run, db, s, function()
      return NULL
    end)
    if not ok then
      local st = d.ext_state[name]
      local msg = E.is(err) and err.message or tostring(err)
      st.reason = ("extension %s: the automatic upgrade from %s to %s failed (%s)"):format(
        name,
        st.from,
        st.to,
        msg
      )
      local q = d.realm.notices
      q[#q + 1] = { kind = "warning", message = st.reason }
    end
  end
  d.upgrades = {}
end

---Restore the backup of an upgrade (design 16.8; flatql.backups): its files as they were
---before it, the extension's version back to the one they are of. schema: the database
---the backup is of (default the current one). true, or nil and the error.
---@param id integer
---@param schema string?
---@return boolean? ok, flatql.Error? err
function DB:restore_backup(id, schema)
  local ok, err = E.pcall(
    executor.run,
    self,
    { kind = "restore_backup", id = id, schema = schema },
    function()
      return NULL
    end
  )
  if not ok then
    return nil, err
  end
  return true
end

---Open a database (design 7): a directory (its subdirectories and workbooks are databases), one
---.json / .jsonc / .csv / .yaml / .yml file (a table) or .xlsx / .xlsm file (its sheets are
---tables), or ":memory:". A path that does not exist and has no extension is a directory, made
---at the first write. Returns it, or nil and a flatql.Error.
---@param path string
---@param opts table? { fs, mkdir, listdir, readonly, format, meta, busy_timeout,
---  isolation_level, three_phase, clock, extension_path, on_event, extension_upgrade,
---  cache_size, stream_size, work_mem, foreign_keys, flagging }
---  (doc/lua-api.md)
---@return flatql.Database|nil db, flatql.Error? err
function M.open(path, opts)
  opts = opts or {}
  local fks = nil ---@type boolean?
  if opts.foreign_keys ~= nil then
    local f = require("flatql.fkey").flag(opts.foreign_keys)
    if not f then
      return nil, E.new("MISUSE", "foreign_keys takes a boolean")
    end
    fks = f == "1"
  end
  -- The file system backend, opened when first needed (by a :memory: handle: when it
  -- attaches a database or loads an extension).
  local the_fs
  local function fs_of()
    if not the_fs then
      the_fs = type(opts.fs) == "table" and opts.fs or require("flatql.fs").open(opts)
    end
    return the_fs
  end
  local r
  local ok, dbs = E.pcall(function()
    r = realm.new({
      extension_path = require("flatql.extension").search_path(opts.extension_path),
      fs = fs_of,
    })
    if path == ":memory:" then
      return databases.new(r, {
        fs = fs_of,
        format = opts.format,
        busy_timeout = opts.busy_timeout,
        three_phase = opts.three_phase,
        cache_size = opts.cache_size,
        stream_size = opts.stream_size,
        work_mem = opts.work_mem,
      })
    end
    if type(path) ~= "string" or path == "" then
      E.raise("MISUSE", 'open() takes a path or ":memory:"')
    end
    return databases.open(r, path, {
      fs = fs_of(),
      readonly = opts.readonly,
      format = opts.format,
      meta = opts.meta,
      busy_timeout = opts.busy_timeout,
      isolation_level = opts.isolation_level,
      three_phase = opts.three_phase,
      extension_upgrade = opts.extension_upgrade,
      cache_size = opts.cache_size,
      stream_size = opts.stream_size,
      work_mem = opts.work_mem,
    })
  end)
  if not ok then
    return nil, dbs
  end
  local db = setmetatable({
    realm = r,
    dbs = dbs,
    journal = txn.new(),
    savepoints = {}, -- SAVEPOINT's and db:transaction()'s, the latest last (executor)
    cache = { map = {}, n = 0, tick = 0 }, -- parsed SQL (compiled)
    clock = opts.clock,
    closed = false,
    on_event = opts.on_event, -- notices (design 16.4): opts.on_event, else db:events()
    foreign_keys = fks, -- the session's, over the database's setting (fkey.enabled)
    flagging = opts.flagging and true or nil, -- warnings for non-standard SQL (flagging.lua)
    events_queue = {},
    n_changes = 0, -- changes(), total_changes(), last_insert_rowid() (executor counted)
    n_total = 0,
    last_rowid = 0,
  }, DB)
  dbs.session = db -- (databases.lua compiling)
  upgrade_declared(db)
  require("flatql.declare").flush(db)
  return db, nil
end

---The notices since the last call (when open had no on_event): { { kind, message } },
---taken.
---@return table[]
function DB:events()
  local q = self.events_queue
  self.events_queue = {}
  return q
end

---The rows the last INSERT, UPDATE or DELETE that ended changed (SQL changes(), SQLite's
---sqlite3_changes64).
---@return integer
function DB:changes()
  check_open(self)
  return self.n_changes or 0
end

---The rows every INSERT, UPDATE and DELETE changed since the handle opened, triggers' and
---foreign keys' actions included (SQL total_changes()).
---@return integer
function DB:total_changes()
  check_open(self)
  return self.n_total or 0
end

---The INTEGER PRIMARY KEY of the last row an INSERT added, or its place in a table without
---one; 0 before any (SQL last_insert_rowid()).
---@return integer
function DB:last_insert_rowid()
  check_open(self)
  return self.last_rowid or 0
end

---The fs backend a handle uses ("ffi", "lfs" or "stdlib"; nil for :memory:).
function DB:fs_backend()
  return self.dbs.fs and self.dbs.fs.name or nil
end

---The cache of a database's directory (main's, or schema's): { kib (cache_size, 0: no
---limit), bytes (the estimate of the tables held), tables, evicted (tables let go),
---evicted_cst (syntax trees let go) }. Raises on an unknown schema.
---@param schema string?
---@return table
function DB:cache_stats(schema)
  check_open(self)
  local dbs = self.dbs
  local d = dbs:unit_of(schema and dbs:need_database(schema) or "main")
  return d:cache_stats()
end

-- The value of a parameter, from box.params by name (without its :, @ or $) or by
-- number: read when the parameter is, so one plan serves every run; box.vals keeps the
-- run's values, converted once.
local function binder(box)
  local function value(e)
    local params = box.params
    local v
    if params ~= nil then
      if type(params) ~= "table" then
        E.raise("MISUSE", "parameters must be a table")
      end
      local name = e.name
      if name:sub(1, 1) ~= "?" then
        v = params[name:sub(2)]
        if v == nil then
          v = params[name]
        end
      end
      if v == nil then
        v = params[e.index]
      end
    end
    if v == nil then
      return NULL
    end
    if type(v) == "string" and not U8.valid(v) then
      E.raise("MISUSE", "parameter %s is not valid UTF-8 (use flatql.blob for bytes)", e.name)
    end
    return T.fromlua(v)
  end
  return function(e)
    local vals = box.vals
    local v = vals[e]
    if v == nil then
      v = value(e)
      vals[e] = v
    end
    return v
  end
end

-- Parsed statements by their SQL text, the least recently used forgotten past
-- CACHE_SIZE: each with the box its parameters are read from and its plan cache, so a
-- loop running the same SQL parses it once (and plans a SELECT once while nothing
-- changed).
local CACHE_SIZE = 32

local function compiled(self, sql)
  local c = self.cache
  local e = c.map[sql]
  c.tick = c.tick + 1
  if e then
    e.used = c.tick
    return e
  end
  local stmts = parser.parse(sql)
  local box = {}
  e = { stmts = stmts, box = box, bind = binder(box), caches = {}, used = c.tick }
  for i = 1, #stmts do
    e.caches[i] = {}
  end
  c.map[sql] = e
  c.n = c.n + 1
  if c.n > CACHE_SIZE then
    local oldest, key
    for k, v in pairs(c.map) do
      if not oldest or v.used < oldest then
        oldest, key = v.used, k
      end
    end
    c.map[key] = nil
    c.n = c.n - 1
  end
  return e
end

-- Run a cached or prepared statement with these parameters.
local function run_with(self, e, i, params, reading)
  local box = e.box
  local saved, saved_vals = box.params, box.vals
  box.params, box.vals = params, {}
  local stmt, cache = e.stmts[i], e.caches[i]
  local ok, res = pcall(executor.program, self, stmt, e.bind, cache, e.transforms, reading)
  box.params, box.vals = saved, saved_vals
  if not ok then
    error(res, 0)
  end
  return res
end

local function run_all(self, sql, params)
  check_open(self)
  if type(sql) ~= "string" then
    E.raise("MISUSE", "SQL must be a string")
  end
  local e = compiled(self, sql)
  local last
  for i = 1, #e.stmts do
    last = run_with(self, e, i, params)
  end
  return e.stmts, last
end

---Run one or more statements. Returns true, or nil and a flatql.Error (nothing of the
---failed statement remains; statements before it in sql stay done).
---@param sql string
---@param params table? values by number (?, ?N) or name (:a, @a, $a as a)
---@return true? ok, flatql.Error? err
function DB:exec(sql, params)
  local ok, err = E.pcall(run_all, self, sql, params)
  if not ok then
    return nil, err
  end
  return true
end

local Row = {}

local function iterate(res)
  local names, rows, more = res.names or {}, res.rows or {}, res.more
  local i = 0
  return function()
    i = i + 1
    local vals
    if more then
      vals = more() -- (from a temporary file: spill.lua)
    else
      vals = rows[i]
    end
    if not vals then
      return nil
    end
    local row = {}
    for j, name in ipairs(names) do
      local v = T.tolua(vals[j])
      row[j] = v
      if row[name] == nil then
        row[name] = v
      end
    end
    return setmetatable(row, { __index = Row, values = vals, names = names })
  end
end

---The rows of one statement, as an iterator of tables (by column name and by number;
---values as Lua values, design 13.7). Raises a flatql.Error.
---@param sql string
---@param params table?
---@return fun(): table?
function DB:rows(sql, params)
  check_open(self)
  if type(sql) ~= "string" then
    E.raise("MISUSE", "SQL must be a string")
  end
  local e = compiled(self, sql)
  if #e.stmts ~= 1 then
    E.raise("MISUSE", "rows() takes one statement, not %d", #e.stmts)
  end
  return iterate(run_with(self, e, 1, params, true))
end

---@class flatql.Statement
---@field db flatql.Database
---@field e table the statement, its parameters' box and its plan cache
---@field closed boolean
local Stmt = {}
Stmt.__index = Stmt

---A prepared statement: one statement parsed once, run with :rows(params) and
---:exec(params); a SELECT is planned once, and again only when something it depends on
---changed (a table's file read again, DDL, USE). Returns it, or nil and a flatql.Error.
---@param sql string
---@return flatql.Statement|nil stmt, flatql.Error? err
function DB:prepare(sql)
  local ok, res = E.pcall(function()
    check_open(self)
    if type(sql) ~= "string" then
      E.raise("MISUSE", "SQL must be a string")
    end
    local stmts = parser.parse(sql)
    if #stmts ~= 1 then
      E.raise("MISUSE", "prepare() takes one statement, not %d", #stmts)
    end
    local box = {}
    local e = { stmts = stmts, box = box, bind = binder(box), caches = { {} } }
    e.transforms = self.transforms or true -- (transform.lua: SET after it does not change them)
    return setmetatable({ db = self, e = e, closed = false }, Stmt)
  end)
  if not ok then
    return nil, res
  end
  return res
end

local function run_stmt(self, params, reading)
  if self.closed then
    E.raise("MISUSE", "the statement is closed")
  end
  check_open(self.db)
  return run_with(self.db, self.e, 1, params, reading)
end

---The statement's rows with these parameters, as db:rows gives them. Raises a
---flatql.Error.
---@param params table?
---@return fun(): table?
function Stmt:rows(params)
  return iterate(run_stmt(self, params, true))
end

---Run the statement with these parameters. Returns true, or nil and a flatql.Error.
---@param params table?
---@return true? ok, flatql.Error? err
function Stmt:exec(params)
  local ok, err = E.pcall(run_stmt, self, params)
  if not ok then
    return nil, err
  end
  return true
end

---Forget the statement; later calls raise MISUSE.
function Stmt:close()
  self.closed = true
  self.e.caches = { {} }
end

---The SQL type of a value in a row from rows(): "integer", "decimal", "real",
---"decfloat", "text", "blob", "boolean" or "null" (the Lua value alone does not tell 1 from 1.0).
---@param row table
---@param col string|integer a column's name or number
---@return string
function M.typeof(row, col)
  local mt = getmetatable(row)
  if not mt or not mt.values then
    E.raise("MISUSE", "not a row from flatql")
  end
  local j = col
  if type(col) == "string" then
    for k, name in ipairs(mt.names) do
      if name == col then
        j = k
        break
      end
    end
  end
  local v = mt.values[j]
  if v == nil then
    E.raise("MISUSE", "no column %s in the row", tostring(col))
  end
  return T.typeof(v)
end

local function pack(...)
  return { n = select("#", ...), ... }
end

---Run fn(db) as one transaction: everything it changed is kept if it returns, undone if
---it raises (the error is raised again). opts.retry: run fn again, up to that many times,
---when it fails with BUSY_SNAPSHOT. Transactions nest: an inner one, and one inside a
---BEGIN of SQL, is a savepoint; fn cannot COMMIT or ROLLBACK what it is part of.
---@param fn fun(db: flatql.Database): ...
---@param opts { retry: integer? }?
---@return ...
function DB:transaction(fn, opts)
  check_open(self)
  local retries = opts and opts.retry or 0
  local j = self.journal
  while true do
    local outer = j.depth == 0
    if outer then
      local ok, err = pcall(self.dbs.begin, self.dbs, executor.take_level(self))
      if not ok then
        self.dbs:finish()
        error(err, 0)
      end
    end
    local mark = j:mark()
    local sps = self.savepoints
    local base = #sps
    sps[base + 1] = { frame = true, mark = mark }
    j.depth = j.depth + 1
    local res = pack(pcall(fn, self))
    j.depth = j.depth - 1
    for k = #sps, base + 1, -1 do
      sps[k] = nil -- its savepoints end with it
    end
    if res[1] and outer then
      local cok, cerr = pcall(executor.commit, self, mark)
      if not cok then
        res = { false, cerr, n = 2 }
      end
    end
    if res[1] then
      j:release(mark)
      if outer then
        self.dbs:finish()
        cursor.ended(self, true)
      else
        cursor.released(self)
      end
      return unpack(res, 2, res.n)
    end
    j:rollback(mark)
    if outer then
      self.dbs:finish()
      cursor.ended(self, false)
    else
      cursor.rolled_back_to(self, base + 1)
    end
    if not (E.is(res[2], "BUSY_SNAPSHOT") and retries > 0 and outer) then
      error(res[2], 0)
    end
    retries = retries - 1
  end
end

---Make a database the current one (as USE). Returns true, or nil and a flatql.Error.
---@param name string
function DB:use(name)
  local ok, err = E.pcall(function()
    check_open(self)
    self.dbs:use(name)
  end)
  if not ok then
    return nil, err
  end
  return true
end

---The current database's name.
---@return string
function DB:current()
  return self.dbs.current
end

---Close the database; later calls raise MISUSE. A transaction still open (BEGIN without
---COMMIT) is rolled back, as sqlite3_close does.
function DB:close()
  if not self.closed and self.journal.depth > 0 then
    self.journal:rollback(0)
    self.journal.depth, self.tx, self.savepoints = 0, nil, {}
  end
  if not self.closed and self.dbs.finish then
    self.dbs:finish()
  end
  self.closed = true
end

return M
