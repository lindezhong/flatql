-- The commit protocol of a storage unit on disk (ARCHITECTURE.md#commit, design 7.8,
-- 7.10.5, 7.10.6): every file a transaction changed is written as a hidden tmp file, a
-- journal lists them, and only then do they go over their targets; a crash at any point
-- leaves either the old files or a journal that finishes the commit when the unit is next
-- opened (a redo journal: SQLite's is an undo journal, so the commit point differs).
--
--   1 check     Windows: a file another program holds open is refused before anything
--   2 prepare   each file as .<name>.flatql-tmp, synced where the backend can
--   3 journal   .flatql-journal: each file's path and its tmp's size; then the snapshot
--               check (design 7.10.4): what the transaction read is still on disk
--   4 apply     POSIX: rename each tmp over its target. Windows (no atomic replace, or
--               opts.three_phase): 4a move every replaced or removed file aside as
--               .<name>.flatql-old (fully undoable: the .flatql-rollback marker), 4b put
--               the tmps in place, 4c remove the old files
--   5 done      remove the journal
--
-- The steps run under the unit's EXCLUSIVE lock (.flatql-lock) where the backend locks.
-- A journal found by another process is a crashed commit when its lock can be taken
-- (stdlib: when it is 30 seconds old); then it is recovered, from the disk's state alone,
-- so recovering again after a crash during recovery is safe.
local M = {}

local E = require("flatql.error")
local J = require("flatql.jsonvalue")

local function join(dir, name)
  if dir == "" or dir == "." then
    return name
  end
  return (dir:gsub("[/\\]$", "")) .. "/" .. name
end

local function dir_of(path)
  return path:match("^(.*)[/\\][^/\\]+$") or "."
end

local function base(path)
  return (path:match("([^/\\]+)$"))
end

local function sibling(path, suffix)
  return join(dir_of(path), "." .. base(path) .. suffix)
end

---The hidden tmp file a commit writes for path.
function M.tmp_of(path)
  return sibling(path, ".flatql-tmp")
end

---Where the Windows protocol moves path aside.
function M.old_of(path)
  return sibling(path, ".flatql-old")
end

---The journal, rollback marker and lock file of a unit (design 7.8): in a directory's
---root, or beside a file.
---@param unit table { kind = "dir"|"file", root, file? }
---@return { journal: string, rollback: string, lock: string }
function M.paths(unit)
  local function at(suffix)
    if unit.kind == "file" then
      return sibling(unit.file, suffix)
    end
    return join(unit.root, suffix)
  end
  return {
    journal = at(".flatql-journal"),
    rollback = at(".flatql-rollback"),
    lock = at(".flatql-lock"),
  }
end

-- The delays between tries while busy, in ms: SQLite's sqliteDefaultBusyCallback
-- (main.c:1755).
local DELAYS = { 1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100 }

---Try until try() is true or timeout ms have passed; whether it became true.
---@param fs table
---@param timeout number
---@param try fun(): boolean
---@return boolean
function M.wait(fs, timeout, try)
  local waited, i = 0, 1
  while true do
    if try() then
      return true
    end
    if waited >= timeout then
      return false
    end
    local d = math.min(DELAYS[math.min(i, #DELAYS)], timeout - waited)
    fs.sleep(d)
    waited, i = waited + d, i + 1
  end
end

local function must(ok, err)
  if not ok then
    E.raise("IOERR", "%s", tostring(err))
  end
  return ok
end

-- The unit's EXCLUSIVE lock, waiting up to busy_timeout; nil when the backend cannot lock.
local function lock(fs, p, timeout)
  if not fs.capabilities().lock then
    return nil
  end
  local got = M.wait(fs, timeout, function()
    local ok, err, kind = fs.lock(p.lock, "exclusive")
    if ok then
      return true
    elseif kind == "busy" then
      return false
    end
    E.raise("IOERR", "%s", tostring(err))
    return false
  end)
  if not got then
    E.raise("BUSY", "database is locked")
  end
  return p.lock
end

---The clock journals are dated by (seconds; replaced by the specs to age a journal).
M.now = os.time

-- Journal ------------------------------------------------------------------------------

local function relative(unit, path)
  local root = unit.root
  if root == "" or root == "." then
    if not path:find("^[/\\]") and not path:find("^%a:[/\\]") then
      return path
    end
  else
    local pre = (root:gsub("[/\\]$", "")) .. "/"
    if path:sub(1, #pre) == pre then
      return path:sub(#pre + 1)
    end
  end
  return nil
end

local function encode(unit, fs, ops)
  local out = {}
  for i, op in ipairs(ops) do
    local rel = relative(unit, op.path)
    local fields = { '"op": ' .. J.quote(op.op) }
    if rel then
      fields[#fields + 1] = '"path": ' .. J.quote(rel)
    else
      -- Outside the unit (opts.meta): absolute where the backend can tell.
      fields[#fields + 1] = '"path": ' .. J.quote(fs.abspath(op.path) or op.path)
      fields[#fields + 1] = '"outside": true'
    end
    if op.size then
      fields[#fields + 1] = '"size": ' .. op.size
    end
    out[i] = "    {" .. table.concat(fields, ", ") .. "}"
  end
  return (
    '{\n  "flatql": "journal",\n  "version": 1,\n  "time": %d,\n  "files": [\n%s\n  ],\n'
    .. '  "end": true\n}\n'
  ):format(M.now(), table.concat(out, ",\n"))
end

-- The journal's files ({ op, path, size }) and time, or nil when it was cut short while
-- written (step 3 did not finish: nothing was applied).
local function decode(unit, text)
  local tree = J.parse(text)
  if not (tree and tree.t == "o" and tree.map["end"] and tree.map.files) then
    return nil
  end
  local files = {}
  local list = tree.map.files
  for i = 1, list.n or 0 do
    local f = list[i]
    local op, path = f.map.op, f.map.path
    if not (op and path and op.t == "s" and path.t == "s") then
      return nil
    end
    local outside = f.map.outside and f.map.outside.v == true
    files[i] = {
      op = op.v,
      path = outside and path.v or join(unit.root, path.v),
      size = f.map.size and tonumber(f.map.size.v),
    }
  end
  local time = tree.map.time and tonumber(tree.map.time.v) or 0
  return { files = files, time = time }
end

local function size_of(fs, path)
  if fs.capabilities().stat then
    local st = fs.stat(path)
    return st and st.size
  end
  local text = fs.read(path)
  return text and #text
end

local function sync_dirs(fs, paths)
  if not fs.capabilities().sync then
    return
  end
  local seen = {}
  for _, path in ipairs(paths) do
    local d = dir_of(path)
    if not seen[d] then
      seen[d] = true
      fs.sync(d)
    end
  end
end

-- Recovery -----------------------------------------------------------------------------

-- Finish (or, after a failed 4a, undo) the commit a journal describes; the caller holds
-- the lock. Idempotent: each step looks at what is on disk.
local function recover(fs, unit, p)
  local text = fs.read(p.journal)
  if not text then
    return
  end
  local j = decode(unit, text)
  local marked = fs.exists(p.rollback) == "file"
  -- The journal goes before the marker: a marker alone means nothing (M.settle).
  if not j then
    must(fs.remove(p.journal))
    if marked then
      must(fs.remove(p.rollback))
    end
    return
  end
  local paths = {}
  for i, f in ipairs(j.files) do
    paths[i] = f.path
  end
  if marked then
    -- 4a failed and its undo did not finish: undo it, as the failed commit said.
    for _, f in ipairs(j.files) do
      local old = M.old_of(f.path)
      if fs.exists(old) == "file" and fs.exists(f.path) == nil then
        must(fs.rename(old, f.path))
      end
      local tmp = M.tmp_of(f.path)
      if f.op == "write" and fs.exists(tmp) == "file" then
        must(fs.remove(tmp))
      end
    end
    sync_dirs(fs, paths)
    must(fs.remove(p.journal))
    must(fs.remove(p.rollback))
    return
  end
  -- A tmp of another size than written: a power loss cut it (design 7.8). Stop.
  local bad = {}
  for _, f in ipairs(j.files) do
    local tmp = M.tmp_of(f.path)
    if f.op == "write" and fs.exists(tmp) == "file" and size_of(fs, tmp) ~= f.size then
      bad[#bad + 1] = tmp
    end
  end
  if #bad > 0 then
    E.raise(
      "CORRUPT",
      "the last commit may have been damaged by a power loss: %s %s not the size the journal "
        .. "records; check the files by hand, then remove %s",
      table.concat(bad, ", "),
      #bad == 1 and "is" or "are",
      p.journal
    )
  end
  local atomic = fs.capabilities().atomic_replace
  for _, f in ipairs(j.files) do
    if f.op == "write" then
      local tmp = M.tmp_of(f.path)
      if fs.exists(tmp) == "file" then
        if fs.exists(f.path) == "file" then
          if atomic then
            must(fs.replace(tmp, f.path))
          else
            local old = M.old_of(f.path)
            if fs.exists(old) == "file" then
              must(fs.remove(old))
            end
            must(fs.rename(f.path, old))
            must(fs.rename(tmp, f.path))
          end
        else
          must(fs.rename(tmp, f.path))
        end
      end
    elseif fs.exists(f.path) == "file" then
      must(fs.remove(f.path))
    end
  end
  for _, f in ipairs(j.files) do
    local old = M.old_of(f.path)
    if fs.exists(old) == "file" then
      must(fs.remove(old))
    end
  end
  sync_dirs(fs, paths)
  must(fs.remove(p.journal))
end

---Before reading a unit or committing to it (design 7.10.6): a journal there is either a
---commit in progress (wait for it, up to busy_timeout, then BUSY) or a crashed one
---(recover it). A read-only handle cannot recover: READONLY_RECOVERY. held: the caller
---already holds the unit's EXCLUSIVE lock.
---@param fs table
---@param unit table
---@param opts { readonly: boolean?, busy_timeout: number, held: boolean? }
---@return boolean recovered whether a journal was found and dealt with
function M.settle(fs, unit, opts)
  local p = M.paths(unit)
  if fs.exists(p.journal) ~= "file" then
    if not opts.readonly and fs.exists(p.rollback) == "file" then
      fs.remove(p.rollback) -- an undo that crashed after removing its journal
    end
    return false
  end
  if opts.held then
    recover(fs, unit, p)
    return true
  end
  -- A read-only handle makes no lock file: without one nobody is committing.
  local key
  if not opts.readonly or fs.exists(p.lock) == "file" then
    key = lock(fs, p, opts.busy_timeout)
  end
  if not key and not fs.capabilities().lock then
    -- No locks (stdlib): a journal younger than 30 seconds is taken for a live commit.
    local done = M.wait(fs, opts.busy_timeout, function()
      local text = fs.read(p.journal)
      if not text then
        return true
      end
      local j = decode(unit, text)
      return j == nil or M.now() - j.time >= 30
    end)
    if not done then
      E.raise("BUSY", "database is locked: another process is committing to it")
    end
  end
  local ok, err = pcall(function()
    if fs.exists(p.journal) ~= "file" then
      return -- finished by its process meanwhile
    end
    if opts.readonly then
      E.raise(
        "READONLY_RECOVERY",
        "%s needs recovery from an interrupted commit: open it once without readonly",
        unit.kind == "file" and unit.file or unit.root
      )
    end
    recover(fs, unit, p)
  end)
  if key then
    fs.unlock(key)
  end
  if not ok then
    error(err, 0)
  end
  return true
end

-- Commit -------------------------------------------------------------------------------

local function failed(err, kind, path)
  if kind == "busy" or kind == "denied" then
    E.raise("BUSY", "the file %s is in use by another program: %s", path, tostring(err))
  end
  E.raise("IOERR", "%s", tostring(err))
end

---Commit a plan to a unit:
---  writes   { { path, text } }: files to write (created or replaced)
---  removes  { path }: files to remove
---  expect   { [path] = text | false }: what must still be on disk (false: no file),
---           checked after the journal is written (BUSY_SNAPSHOT otherwise)
---  mkdirs   { path }: directories to make first, shortest first
---opts: { busy_timeout, three_phase }. Raises; on a failure before step 4 the disk is as
---it was, during step 4 the journal stays and the next settle finishes the commit.
---@param fs table
---@param unit table
---@param plan table
---@param opts table
function M.commit(fs, unit, plan, opts)
  local caps = fs.capabilities()
  local p = M.paths(unit)
  local made = {}
  for _, d in ipairs(plan.mkdirs or {}) do
    if fs.exists(d) ~= "directory" then
      if not caps.mkdir then
        E.raise(
          "IOERR",
          "cannot create the directory %s with the %s backend: create it, or pass opts.mkdir",
          d,
          fs.name
        )
      end
      must(fs.mkdir(d))
      made[#made + 1] = d
    end
  end
  local key = lock(fs, p, opts.busy_timeout)
  local ok, err = pcall(function()
    M.settle(fs, unit, { busy_timeout = opts.busy_timeout, held = key ~= nil })
    M.apply(fs, unit, p, plan, opts, made)
  end)
  if key then
    fs.unlock(key)
  end
  if not ok then
    error(err, 0)
  end
end

---Steps 1-5 under the lock (M.commit; exposed for the fault-injection specs).
function M.apply(fs, unit, p, plan, opts, made)
  local caps = fs.capabilities()
  local written = {}
  for _, w in ipairs(plan.writes) do
    written[w.path] = true
  end
  local removes = {}
  for _, path in ipairs(plan.removes) do
    if not written[path] and fs.exists(path) == "file" then
      removes[#removes + 1] = path -- a table dropped and made again keeps its new file
    end
  end
  local three = opts.three_phase or not caps.atomic_replace
  local tmps, journal = {}, false
  local function undo()
    for _, t in ipairs(tmps) do
      fs.remove(t)
    end
    if journal then
      fs.remove(p.journal)
    end
    for i = #made, 1, -1 do
      fs.rmdir(made[i])
    end
  end
  local function step(f)
    local ok, err = pcall(f)
    if not ok then
      undo()
      error(err, 0)
    end
  end
  -- 1. check: Windows refuses to move a file another program holds open.
  step(function()
    if fs.windows then
      local function probe(path)
        local h, err = io.open(path, "r+b")
        if h then
          h:close()
        else
          failed(err, "busy", path)
        end
      end
      for _, path in ipairs(removes) do
        probe(path)
      end
      for _, w in ipairs(plan.writes) do
        if fs.exists(w.path) == "file" then
          probe(w.path)
        end
      end
    end
  end)
  -- 2. prepare: every file as its tmp.
  local ops = {}
  step(function()
    for _, w in ipairs(plan.writes) do
      local tmp = M.tmp_of(w.path)
      tmps[#tmps + 1] = tmp
      must(fs.write(tmp, w.text))
      if caps.sync then
        must(fs.sync(tmp))
      end
      ops[#ops + 1] = { op = "write", path = w.path, size = #w.text }
    end
    for _, path in ipairs(removes) do
      ops[#ops + 1] = { op = "remove", path = path }
    end
  end)
  -- 3. journal, then the snapshot check (as late as can be: design 7.10.4).
  step(function()
    journal = true
    must(fs.write(p.journal, encode(unit, fs, ops)))
    if caps.sync then
      must(fs.sync(p.journal))
      sync_dirs(fs, { p.journal })
    end
    local paths = {}
    for path in pairs(plan.expect or {}) do
      paths[#paths + 1] = path
    end
    table.sort(paths)
    for _, path in ipairs(paths) do
      local want = plan.expect[path]
      local text = fs.exists(path) == "file" and fs.read(path) or false
      if text ~= want then
        E.raise(
          "BUSY_SNAPSHOT",
          "%s was changed by another process since this transaction read it: retry",
          relative(unit, path) or path
        )
      end
    end
  end)
  -- 4. apply.
  local all = {}
  for i, o in ipairs(ops) do
    all[i] = o.path
  end
  local function unfinished(err)
    E.raise(
      "IOERR",
      "the commit could not finish (%s); it is finished when the database is next read",
      tostring(err)
    )
  end
  if not three then
    for _, w in ipairs(plan.writes) do
      local ok, err = fs.replace(M.tmp_of(w.path), w.path)
      if not ok then
        unfinished(err)
      end
    end
    for _, path in ipairs(removes) do
      local ok, err = fs.remove(path)
      if not ok then
        unfinished(err)
      end
    end
  else
    -- 4a: every file replaced or removed moves aside; undone in full on a failure.
    local aside = {}
    for _, w in ipairs(plan.writes) do
      if fs.exists(w.path) == "file" then
        aside[#aside + 1] = w.path
      end
    end
    for _, path in ipairs(removes) do
      aside[#aside + 1] = path
    end
    local moved = {}
    for _, path in ipairs(aside) do
      local old = M.old_of(path)
      if fs.exists(old) == "file" then
        fs.remove(old)
      end
      local ok, err, kind = fs.rename(path, old)
      if not ok then
        must(fs.write(p.rollback, ""))
        for i = #moved, 1, -1 do
          must(fs.rename(M.old_of(moved[i]), moved[i]))
        end
        for _, t in ipairs(tmps) do
          fs.remove(t)
        end
        must(fs.remove(p.journal))
        must(fs.remove(p.rollback))
        failed(err, kind, path)
      end
      moved[#moved + 1] = path
    end
    -- 4b: the tmps in place (their targets are gone now).
    for _, w in ipairs(plan.writes) do
      local ok, err = fs.rename(M.tmp_of(w.path), w.path)
      if not ok then
        unfinished(err)
      end
    end
    -- 4c: the old files go; one left is removed by the next recovery or 4a.
    for _, path in ipairs(aside) do
      fs.remove(M.old_of(path))
    end
  end
  sync_dirs(fs, all)
  -- 5. done.
  must(fs.remove(p.journal))
end

return M
