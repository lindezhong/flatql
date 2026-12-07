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

local NULL = T.NULL
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")

M._VERSION = "0.0.1"

---SQL NULL (a sentinel: a Lua nil cannot be stored in a row).
M.NULL = NULL
---A REAL from a Lua number (on Lua 5.1, the only way to give 1.0 as a REAL).
M.real = T.real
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
local DB = {}
DB.__index = DB

local function check_open(self)
  if self.closed then
    E.raise("MISUSE", "the database is closed")
  end
end

---Open a database (design 7): a directory (its subdirectories are databases), one
---.json / .jsonc / .csv / .yaml / .yml file, or ":memory:". A path that does not exist and
---has no extension is a directory, made at the first write. Returns it, or nil and a
---flatql.Error.
---@param path string
---@param opts table? { fs, mkdir, listdir, readonly, format, meta, busy_timeout,
---  isolation_level, three_phase, clock } (doc/lua-api.md)
---@return flatql.Database|nil db, flatql.Error? err
function M.open(path, opts)
  opts = opts or {}
  local r = realm.new()
  local ok, dbs = E.pcall(function()
    if path == ":memory:" then
      return databases.new(r)
    end
    if type(path) ~= "string" or path == "" then
      E.raise("MISUSE", 'open() takes a path or ":memory:"')
    end
    local fs = opts.fs
    if type(fs) ~= "table" then
      fs = require("flatql.fs").open(opts)
    end
    return databases.open(r, path, {
      fs = fs,
      readonly = opts.readonly,
      format = opts.format,
      meta = opts.meta,
      busy_timeout = opts.busy_timeout,
      isolation_level = opts.isolation_level,
      three_phase = opts.three_phase,
    })
  end)
  if not ok then
    return nil, dbs
  end
  local db = setmetatable({
    realm = r,
    dbs = dbs,
    journal = txn.new(),
    clock = opts.clock,
    closed = false,
  }, DB)
  return db, nil
end

---The fs backend a handle uses ("ffi", "lfs" or "stdlib"; nil for :memory:).
function DB:fs_backend()
  return self.dbs.fs and self.dbs.fs.name or nil
end

-- The value of a parameter, from params by name (without its :, @ or $) or by number.
local function binder(params)
  return function(e)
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
end

local function run_all(self, sql, params)
  check_open(self)
  if type(sql) ~= "string" then
    E.raise("MISUSE", "SQL must be a string")
  end
  local stmts = parser.parse(sql)
  local bind = binder(params)
  local last
  for _, s in ipairs(stmts) do
    last = executor.run(self, s, bind)
  end
  return stmts, last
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

---The rows of one statement, as an iterator of tables (by column name and by number;
---values as Lua values, design 13.7). Raises a flatql.Error.
---@param sql string
---@param params table?
---@return fun(): table?
function DB:rows(sql, params)
  check_open(self)
  local stmts = parser.parse(sql)
  if #stmts ~= 1 then
    E.raise("MISUSE", "rows() takes one statement, not %d", #stmts)
  end
  local res = executor.run(self, stmts[1], binder(params))
  local names, rows = res.names or {}, res.rows or {}
  local i = 0
  return function()
    i = i + 1
    local vals = rows[i]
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

---The SQL type of a value in a row from rows(): "integer", "real", "text", "blob",
---"boolean" or "null" (the Lua value alone does not tell 1 from 1.0).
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
---when it fails with BUSY_SNAPSHOT. Transactions nest: an inner one is a savepoint.
---@param fn fun(db: flatql.Database): ...
---@param opts { retry: integer? }?
---@return ...
function DB:transaction(fn, opts)
  check_open(self)
  local retries = opts and opts.retry or 0
  local j = self.journal
  while true do
    if j.depth == 0 then
      self.dbs:begin()
    end
    local mark = j:mark()
    j.depth = j.depth + 1
    local res = pack(pcall(fn, self))
    j.depth = j.depth - 1
    if res[1] and j.depth == 0 then
      local cok, cerr = pcall(executor.commit, self, mark)
      if not cok then
        res = { false, cerr, n = 2 }
      end
    end
    if res[1] then
      j:release(mark)
      return unpack(res, 2, res.n)
    end
    j:rollback(mark)
    if not (E.is(res[2], "BUSY_SNAPSHOT") and retries > 0) then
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

---Close the database; later calls raise MISUSE.
function DB:close()
  self.closed = true
end

return M
