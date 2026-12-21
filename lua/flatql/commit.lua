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

M.relative, M.sibling, M.join = relative, sibling, join

-- A path as the journal keeps it: relative to the unit, else absolute with "outside".
local function journal_path(unit, fs, key, path)
  local rel = relative(unit, path)
  if rel then
    return '"' .. key .. '": ' .. J.quote(rel), false
  end
  return '"' .. key .. '": ' .. J.quote(fs.abspath(path) or path), true
end

local function encode(unit, fs, ops, super)
  local out = {}
  for i, op in ipairs(ops) do
    local fields = { '"op": ' .. J.quote(op.op) }
    local field, outside = journal_path(unit, fs, "path", op.path)
    fields[#fields + 1] = field
    if outside then
      -- Outside the unit (opts.meta): absolute where the backend can tell.
      fields[#fields + 1] = '"outside": true'
    end
    if op.size then
      fields[#fields + 1] = '"size": ' .. op.size
    end
    if op.aside then
      fields[#fields + 1] = (journal_path(unit, fs, "aside", op.aside))
    end
    out[i] = "    {" .. table.concat(fields, ", ") .. "}"
  end
  local head = '{\n  "flatql": "journal",\n  "version": 1,\n  "time": ' .. M.now() .. ",\n"
  if super then
    head = head .. '  "super": ' .. J.quote(super) .. ",\n"
  end
  return head .. '  "files": [\n' .. table.concat(out, ",\n") .. '\n  ],\n  "end": true\n}\n'
end

-- The journal's files ({ op, path, size, aside }), time and super-journal, or nil when it
-- was cut short while written (step 3 did not finish: nothing was applied).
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
    local aside = f.map.aside and f.map.aside.t == "s" and f.map.aside.v or nil
    if aside and not (aside:find("^[/\\]") or aside:find("^%a:[/\\]")) then
      aside = join(unit.root, aside)
    end
    files[i] = {
      op = op.v,
      path = outside and path.v or join(unit.root, path.v),
      size = f.map.size and tonumber(f.map.size.v),
      aside = aside,
    }
  end
  local time = tree.map.time and tonumber(tree.map.time.v) or 0
  local super = tree.map.super and tree.map.super.t == "s" and tree.map.super.v or nil
  return { files = files, time = time, super = super }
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

-- A dropped database's directory goes once its tables' files have (design 7.4, 12.3); one
-- that still holds something (a file flatql does not know, Windows without rmdir) is
-- moved aside as .<name>.flatql-dropped instead, so that it is no database any more and
-- nothing of the user's is lost. Never fails the commit.
local function remove_dir(fs, f)
  if fs.exists(f.path) ~= "directory" then
    return
  end
  if fs.rmdir(f.path) then
    return
  end
  if f.aside then
    local aside, n = f.aside, 1
    while fs.exists(aside) do
      n = n + 1
      aside = f.aside .. "-" .. n
    end
    fs.rename(f.path, aside)
  end
end

-- Super-journals (design 7.8) ------------------------------------------------------------

local function super_journals(text)
  local tree = J.parse(text or "")
  local out = {}
  local list = tree and tree.t == "o" and tree.map.journals or {}
  for i = 1, list.n or 0 do
    local v = list[i]
    if v and v.t == "s" then
      out[#out + 1] = v.v
    end
  end
  return out, tree ~= nil
end

-- A super-journal goes once no unit journal of its commit is left.
local function drop_super_if_done(fs, super)
  local text = fs.read(super)
  if not text then
    return
  end
  local journals, whole = super_journals(text)
  if not whole then
    return
  end
  for _, j in ipairs(journals) do
    if fs.exists(j) == "file" then
      return
    end
  end
  fs.remove(super)
end

---Remove the super-journals in a directory unit's root that no unit journal names any
---more (design 7.8: left by a crash after the last unit journal went).
---@param fs table
---@param unit table
function M.clean_supers(fs, unit)
  local names = fs.listdir(unit.root)
  for _, n in ipairs(names or {}) do
    if n:find("^%.flatql%-super%-") then
      drop_super_if_done(fs, join(unit.root, n))
    end
  end
end

-- Recovery -----------------------------------------------------------------------------

-- Undo what a journal's commit did before its commit point: the files moved aside come
-- back, the tmps go (design 7.8: a super-journal that is not there).
local function reverse(fs, j)
  local paths = {}
  for i, f in ipairs(j.files) do
    paths[i] = f.path
    if f.op ~= "rmdir" then
      local old = M.old_of(f.path)
      if fs.exists(old) == "file" and fs.exists(f.path) == nil then
        must(fs.rename(old, f.path))
      end
      local tmp = M.tmp_of(f.path)
      if f.op == "write" and fs.exists(tmp) == "file" then
        must(fs.remove(tmp))
      end
    end
  end
  sync_dirs(fs, paths)
end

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
  if marked then
    -- 4a failed and its undo did not finish: undo it, as the failed commit said.
    reverse(fs, j)
    must(fs.remove(p.journal))
    must(fs.remove(p.rollback))
    return
  end
  if j.super and fs.exists(j.super) ~= "file" then
    -- A commit of several units that did not reach its commit point (the super-journal
    -- written): undone, in every unit as each is next opened.
    reverse(fs, j)
    must(fs.remove(p.journal))
    return
  end
  local paths = {}
  for i, f in ipairs(j.files) do
    paths[i] = f.path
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
    elseif f.op == "remove" and fs.exists(f.path) == "file" then
      must(fs.remove(f.path))
    end
  end
  for _, f in ipairs(j.files) do
    if f.op ~= "rmdir" then
      local old = M.old_of(f.path)
      if fs.exists(old) == "file" then
        must(fs.remove(old))
      end
    end
  end
  for _, f in ipairs(j.files) do
    if f.op == "rmdir" then
      remove_dir(fs, f)
    end
  end
  sync_dirs(fs, paths)
  must(fs.remove(p.journal))
  if j.super then
    drop_super_if_done(fs, j.super)
  end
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

local function make_dirs(fs, mkdirs)
  local made = {}
  local ok, err = pcall(function()
    for _, d in ipairs(mkdirs or {}) do
      if fs.exists(d) ~= "directory" then
        if not fs.capabilities().mkdir then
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
  end)
  if not ok then
    for i = #made, 1, -1 do
      fs.rmdir(made[i])
    end
    error(err, 0)
  end
  return made
end

local function unmake_dirs(fs, made)
  for i = #made, 1, -1 do
    fs.rmdir(made[i])
  end
end

-- Steps 1-3 of a unit's commit (design 7.8): checked, every file as its tmp, the journal
-- (naming the super-journal of a commit of several units), the snapshot checked. On a
-- failure what it did is undone (made: the directories made for it) and it raises.
-- Returns the commit's state for the steps after.
local function prepare(fs, unit, p, plan, opts, made, super)
  local caps = fs.capabilities()
  local written = {}
  for _, w in ipairs(plan.writes) do
    if w.merge then
      -- Its text made from the file's now, under the lock: no other commit is between.
      w.text = w.merge(fs.exists(w.path) == "file" and fs.read(w.path) or false)
    end
    written[w.path] = true
  end
  local removes = {}
  for _, path in ipairs(plan.removes) do
    if not written[path] and fs.exists(path) == "file" then
      removes[#removes + 1] = path -- a table dropped and made again keeps its new file
    end
  end
  local c = {
    fs = fs,
    unit = unit,
    p = p,
    plan = plan,
    removes = removes,
    rmdirs = plan.rmdirs or {},
    three = opts.three_phase or not caps.atomic_replace,
    tmps = {},
    journal = false,
  }
  local function undo()
    for _, t in ipairs(c.tmps) do
      fs.remove(t)
    end
    if c.journal then
      fs.remove(p.journal)
    end
    unmake_dirs(fs, made)
  end
  local function step(f)
    local ok, err = pcall(f)
    if not ok then
      undo()
      error(err, 0)
    end
  end
  -- 1. check: Windows refuses to move a file another program holds open; a dropped
  -- database's directory holds nothing but its tables' files (design 7.4: checked again
  -- now, it may have changed since the DROP).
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
    if caps.listdir then
      local going = {}
      for _, path in ipairs(plan.removes) do
        going[path] = true
      end
      for _, d in ipairs(c.rmdirs) do
        local odd = {}
        for _, n in ipairs(fs.listdir(d.path) or {}) do
          if n:sub(1, 1) ~= "." and not going[join(d.path, n)] then
            odd[#odd + 1] = n
          end
        end
        if #odd > 0 then
          table.sort(odd)
          E.raise(
            "ERROR",
            "cannot drop the database in %s: it now holds %s, which %s not a table's file",
            d.path,
            table.concat(odd, ", "),
            #odd == 1 and "is" or "are"
          )
        end
      end
    end
  end)
  -- 2. prepare: every file as its tmp.
  local ops = {}
  step(function()
    for _, w in ipairs(plan.writes) do
      local tmp = M.tmp_of(w.path)
      c.tmps[#c.tmps + 1] = tmp
      must(fs.write(tmp, w.text))
      if caps.sync then
        must(fs.sync(tmp))
      end
      ops[#ops + 1] = { op = "write", path = w.path, size = #w.text }
    end
    for _, path in ipairs(removes) do
      ops[#ops + 1] = { op = "remove", path = path }
    end
    for _, d in ipairs(c.rmdirs) do
      ops[#ops + 1] = { op = "rmdir", path = d.path, aside = d.aside }
    end
  end)
  c.ops = ops
  -- 3. journal, then the snapshot check (as late as can be: design 7.10.4).
  step(function()
    c.journal = true
    must(fs.write(p.journal, encode(unit, fs, ops, super)))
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
      local text = fs.read(path) or false -- not there, or not read: false, in one call
      if text ~= want then
        E.raise(
          "BUSY_SNAPSHOT",
          "%s was changed by another process since this transaction read it: retry",
          relative(unit, path) or path
        )
      end
    end
  end)
  c.undo = undo
  return c
end

-- 4a (Windows, three-phase): every file replaced or removed moves aside as its old file;
-- on a failure this unit is undone in full (the rollback marker guards the undo) and it
-- raises.
local function move_aside(c)
  local fs, p = c.fs, c.p
  c.aside = {}
  for _, w in ipairs(c.plan.writes) do
    if fs.exists(w.path) == "file" then
      c.aside[#c.aside + 1] = w.path
    end
  end
  for _, path in ipairs(c.removes) do
    c.aside[#c.aside + 1] = path
  end
  local moved = {}
  for _, path in ipairs(c.aside) do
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
      for _, t in ipairs(c.tmps) do
        fs.remove(t)
      end
      must(fs.remove(p.journal))
      must(fs.remove(p.rollback))
      failed(err, kind, path)
    end
    moved[#moved + 1] = path
  end
end

-- The commit of a unit whose 4a was done, undone before the commit point (a commit of
-- several units another unit failed): as the recovery's reverse.
local function move_back(c)
  local fs, p = c.fs, c.p
  must(fs.write(p.rollback, ""))
  for _, path in ipairs(c.aside or {}) do
    local old = M.old_of(path)
    if fs.exists(old) == "file" and fs.exists(path) == nil then
      must(fs.rename(old, path))
    end
  end
  for _, t in ipairs(c.tmps) do
    fs.remove(t)
  end
  must(fs.remove(p.journal))
  must(fs.remove(p.rollback))
end

-- Step 4 after the commit point: POSIX renames each tmp over its target and removes the
-- dropped files; three-phase puts the tmps in place (4b) and removes the old files (4c).
-- Then the dropped databases' directories go. A failure leaves the journal: the next
-- settle finishes the commit.
local function put(c)
  local fs = c.fs
  local function unfinished(err)
    E.raise(
      "IOERR",
      "the commit could not finish (%s); it is finished when the database is next read",
      tostring(err)
    )
  end
  if not c.three then
    for _, w in ipairs(c.plan.writes) do
      local ok, err = fs.replace(M.tmp_of(w.path), w.path)
      if not ok then
        unfinished(err)
      end
    end
    for _, path in ipairs(c.removes) do
      local ok, err = fs.remove(path)
      if not ok then
        unfinished(err)
      end
    end
  else
    -- 4b: the tmps in place (their targets are gone now).
    for _, w in ipairs(c.plan.writes) do
      local ok, err = fs.rename(M.tmp_of(w.path), w.path)
      if not ok then
        unfinished(err)
      end
    end
    -- 4c: the old files go; one left is removed by the next recovery or 4a.
    for _, path in ipairs(c.aside) do
      fs.remove(M.old_of(path))
    end
  end
  for _, d in ipairs(c.rmdirs) do
    remove_dir(fs, d)
  end
  local all = {}
  for i, o in ipairs(c.ops) do
    all[i] = o.path
  end
  sync_dirs(fs, all)
end

---Commit a plan to a unit:
---  writes   { { path, text } }: files to write (created or replaced)
---           or { path, merge }: merge(text on disk or false) -> text, under the lock
---  removes  { path }: files to remove
---  expect   { [path] = text | false }: what must still be on disk (false: no file),
---           checked after the journal is written (BUSY_SNAPSHOT otherwise)
---  mkdirs   { path }: directories to make first, shortest first
---  rmdirs   { { path, aside } }: dropped databases' directories, removed last
---opts: { busy_timeout, three_phase, held (the level a transaction holds: kept) }.
---Raises; on a failure before step 4 the disk is as
---it was, during step 4 the journal stays and the next settle finishes the commit.
---@param fs table
---@param unit table
---@param plan table
---@param opts table
function M.commit(fs, unit, plan, opts)
  local p = M.paths(unit)
  local made = make_dirs(fs, plan.mkdirs)
  local ok0, key = pcall(lock, fs, p, opts.busy_timeout)
  if not ok0 then
    unmake_dirs(fs, made)
    error(key, 0)
  end
  local ok, err = pcall(function()
    M.settle(fs, unit, { busy_timeout = opts.busy_timeout, held = key ~= nil })
    M.apply(fs, unit, p, plan, opts, made)
  end)
  if key then
    if opts.held then
      -- A commit inside a transaction that holds a level (nextval): back to that level.
      fs.downgrade(key, opts.held)
    else
      fs.unlock(key)
    end
  end
  if not ok then
    error(err, 0)
  end
end

---Steps 1-5 under the lock (M.commit; exposed for the fault-injection specs).
function M.apply(fs, unit, p, plan, opts, made)
  local c = prepare(fs, unit, p, plan, opts, made, nil)
  if c.three then
    move_aside(c)
  end
  put(c)
  -- 5. done.
  must(fs.remove(p.journal))
end

-- A name no other commit's super-journal has.
local function super_name()
  return ("%x%06x"):format(os.time(), math.random(0, 0xffffff))
end

---Commit plans to several units at once (design 7.8, vdbeaux.c:3124 vdbeCommitPhaseOne):
---each unit's steps 1-3 (its journal naming the super-journal), Windows' 4a in every
---unit, then the commit point: the super-journal, in the first unit, listing every unit's
---journal; then step 4 in each, their journals removed, the super-journal last. A
---failure before the commit point undoes every unit; a crash before it is undone by each
---unit's recovery (its journal names a super-journal that is not there), after it
---finished. Units are locked in the order of their lock files' absolute paths.
---@param fs table
---@param units { unit: table, plan: table }[] the first holds the super-journal
---@param opts table { busy_timeout, three_phase }
function M.commit_all(fs, units, opts)
  local first = units[1].unit
  local super
  if first.kind == "file" then
    super = sibling(first.file, ".flatql-super-" .. super_name())
  else
    super = join(first.root, ".flatql-super-" .. super_name())
  end
  local super_abs = fs.abspath(super)
  local list = {}
  for i, u in ipairs(units) do
    local p = M.paths(u.unit)
    local lock_abs, journal_abs = fs.abspath(p.lock), fs.abspath(p.journal)
    if not (super_abs and lock_abs and journal_abs) then
      E.raise(
        "ERROR",
        "a transaction writing two databases on disk needs their absolute paths, which the "
          .. "%s backend cannot tell here: open them by absolute paths, or use the ffi or "
          .. "lfs backend",
        fs.name
      )
    end
    list[i] = { unit = u.unit, plan = u.plan, p = p, lock = lock_abs, journal = journal_abs }
  end
  -- Directories first (undone on a failure), then the locks, in one order for everyone.
  local made_all = {}
  local function unmake()
    for i = #made_all, 1, -1 do
      unmake_dirs(fs, made_all[i])
    end
  end
  for i, e in ipairs(list) do
    local ok, err = pcall(make_dirs, fs, e.plan.mkdirs)
    if not ok then
      unmake()
      error(err, 0)
    end
    e.made = err
    made_all[i] = err
  end
  local order = {}
  for i, e in ipairs(list) do
    order[i] = e
  end
  table.sort(order, function(a, b)
    return a.lock < b.lock
  end)
  local keys = {}
  local function unlock_all()
    for i = #keys, 1, -1 do
      fs.unlock(keys[i])
    end
  end
  for _, e in ipairs(order) do
    local ok, key = pcall(lock, fs, e.p, opts.busy_timeout)
    if not ok then
      unlock_all()
      unmake()
      error(key, 0)
    end
    e.held = key ~= nil
    keys[#keys + 1] = key
  end
  local ok, err = pcall(function()
    for _, e in ipairs(list) do
      M.settle(fs, e.unit, { busy_timeout = opts.busy_timeout, held = e.held })
    end
    -- Steps 1-3 and 4a in every unit; any failure undoes them all.
    local states = {}
    local function undo_all()
      for _, c in ipairs(states) do
        if c.aside then
          move_back(c)
        else
          c.undo()
        end
      end
      unmake()
    end
    local pok, perr = pcall(function()
      for _, e in ipairs(list) do
        states[#states + 1] = prepare(fs, e.unit, e.p, e.plan, opts, {}, super_abs)
      end
      for _, c in ipairs(states) do
        if c.three then
          local aok, aerr = pcall(move_aside, c)
          if not aok then
            c.aside, c.undone = nil, true -- move_aside undid this unit itself
            error(aerr, 0)
          end
        end
      end
      -- The commit point.
      local names = {}
      for i, e in ipairs(list) do
        names[i] = "    " .. J.quote(e.journal)
      end
      must(
        fs.write(
          super,
          '{\n  "flatql": "super-journal",\n  "version": 1,\n  "journals": [\n'
            .. table.concat(names, ",\n")
            .. "\n  ]\n}\n"
        )
      )
      if fs.capabilities().sync then
        must(fs.sync(super))
        sync_dirs(fs, { super })
      end
    end)
    if not pok then
      local kept = {}
      for _, c in ipairs(states) do
        if not c.undone then
          kept[#kept + 1] = c
        end
      end
      states = kept
      fs.remove(super)
      undo_all()
      error(perr, 0)
    end
    for _, c in ipairs(states) do
      put(c)
    end
    for _, e in ipairs(list) do
      must(fs.remove(e.p.journal))
    end
    must(fs.remove(super))
  end)
  unlock_all()
  if not ok then
    error(err, 0)
  end
end

return M
