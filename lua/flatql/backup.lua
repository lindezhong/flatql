-- Backups of upgrades and their restore (design 16.8, 2b X6).
--
-- An upgrade (upgrade.lua) that rewrites files keeps their text as it was: each as
-- .<name>.flatql-backup-<id> in the unit's metadata directory's backup/ (.flatql/backup/,
-- a file of a subdirectory database under its path there: .flatql/backup/sub/), recorded
-- in flatql.backups (.flatql/backups.json). Without a metadata directory, or with a
-- backend that cannot make backup/, beside its file.
-- The backup files are written by the upgrade's own commit (commit.lua): prepared and
-- synced as tmp files before any table file is replaced, and in place exactly when the
-- upgrade is, so there is never an upgrade without its backup nor a backup of an upgrade
-- that did not happen. backup_keep (flatql.settings, default 3) backups are kept per
-- extension; older ones go with the same commit.
--
-- A restore (db:restore_backup(id), the command line's .restore) is an ordinary commit
-- too: each file's text put back, the extension's extversion back to the upgrade's
-- from_version, the backup marked restored. Opening the database then does not upgrade
-- from that version to that version again by itself (design 16.6): the same step's code
-- made the data that was undone.
local M = {}

local E = require("flatql.error")
local J = require("flatql.jsonvalue")
local commit = require("flatql.commit")
local declare = require("flatql.declare")

local KEEP = 3

---A backup's files: { { file, bytes } } from its JSON text; raises when it is not one.
---@param text string
---@return table[]
function M.files(text)
  local tree = J.parse(text)
  if not (tree and tree.t == "a") then
    error("not a JSON list")
  end
  local out = {}
  for i = 1, tree.n or 0 do
    local f = tree[i]
    local file, bytes = f.t == "o" and f.map.file, f.t == "o" and f.map.bytes
    if not (file and file.t == "s" and file.v ~= "" and bytes and bytes.t == "n") then
      error("not a file")
    end
    out[i] = { file = file.v, bytes = tonumber(bytes.v) }
  end
  return out
end

local function encode_files(files)
  local out = {}
  for i, f in ipairs(files) do
    out[i] = ('{"file": %s, "bytes": %d}'):format(J.quote(f.file), f.bytes)
  end
  return "[" .. table.concat(out, ", ") .. "]"
end

-- A file of the unit by its path from the unit's root (absolute paths stay as they are).
local function absolute(d, file)
  if file:find("^[/\\]") or file:find("^%a:[/\\]") then
    return file
  end
  return commit.join(d.unit.root, file)
end

-- The directory backups go in: <meta>/backup, or nil (beside each file).
local function backup_dir(d)
  local meta = d.unit.meta
  if not meta then
    return nil
  end
  local dir = commit.join(meta, "backup")
  if d.fs.exists(dir) == "directory" or d.fs.capabilities().mkdir then
    return dir
  end
  return nil
end

---Where a file's backup of that id is (file: its path from the unit's root).
---@param d table the unit's Dbs
---@param file string
---@param id integer
---@return string
function M.path_of(d, file, id)
  local name = ".flatql-backup-" .. id
  local dir = backup_dir(d)
  if dir and not (file:find("^[/\\]") or file:find("^%a:[/\\]")) then
    return commit.sibling(commit.join(dir, file), name)
  end
  -- Beside the file; a backup taken where backup/ could not be made is found there too.
  return commit.sibling(absolute(d, file), name)
end

-- A backup's file: where path_of says, else beside the file (taken without backup/).
local function find_backup(d, file, id)
  local p = M.path_of(d, file, id)
  if d.fs.exists(p) ~= "file" then
    local beside = commit.sibling(absolute(d, file), ".flatql-backup-" .. id)
    if d.fs.exists(beside) == "file" then
      return beside
    end
  end
  return p
end

---How many backups a unit keeps per extension (backup_keep).
---@param d table
---@return integer
function M.keep(d)
  return tonumber(d.catalog:setting("backup_keep")) or KEEP
end

---The restored backup of an upgrade from one version to another, or nil.
---@param d table the unit's Dbs
---@param name string
---@param from string
---@param to string
---@return table?
function M.restored(d, name, from, to)
  local found
  for _, b in ipairs(d.catalog:backups()) do
    if b.extname:lower() == name and b.from == from and b.to == to and b.restored then
      found = b
    end
  end
  return found
end

---Back up the files an upgrade rewrites, with its commit, and drop the backups past
---backup_keep; the new backup's id, or nil when none is kept (backup_keep 0, memory).
---@param session table
---@param d table the unit's Dbs
---@param name string
---@param from string
---@param to string
---@param originals table[] { { path, text } }: each file as it is on disk
---@return integer?
function M.take(session, d, name, from, to, originals)
  local keep = M.keep(d)
  if keep == 0 or d.unit.kind == "memory" or #originals == 0 then
    return nil
  end
  table.sort(originals, function(a, b)
    return a.path < b.path
  end)
  local journal = session.journal
  local all = d.catalog:backups()
  local id = (all[#all] and all[#all].id or 0) + 1
  local files = {}
  for i, o in ipairs(originals) do
    local file = commit.relative(d.unit, o.path) or o.path
    journal:push(d:write_file(M.path_of(d, file, id), o.text, nil))
    files[i] = { file = file, bytes = #o.text }
  end
  local ms = (session.clock or require("flatql.date").clock)()
  journal:push(d.catalog:add_backup({
    id = id,
    extname = name,
    from = from,
    to = to,
    created = os.date("!%Y-%m-%d %H:%M:%S", math.floor(ms / 1000)),
    files = encode_files(files),
  }))
  -- The oldest of this extension's past backup_keep go, with their files.
  local mine = {}
  for _, b in ipairs(all) do
    if b.extname:lower() == name then
      mine[#mine + 1] = b
    end
  end
  local drop, ids = #mine + 1 - keep, {}
  for i = 1, drop do
    local b = mine[i]
    ids[b.id] = true
    for _, f in ipairs(M.files(b.files)) do
      journal:push(d:remove_file(find_backup(d, f.file, b.id)))
    end
  end
  if drop > 0 then
    journal:push(d.catalog:remove_backups(ids))
  end
  return id
end

---Restore a backup (db:restore_backup, .restore): s = { id, schema? }. Returns the number
---of files put back.
---@param session table
---@param s table
---@return integer
function M.restore(session, s)
  local dbs = session.dbs
  local schema = s.schema and dbs:need_database(s.schema) or dbs.current
  if dbs.readonly or dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  local d = dbs:unit_of(schema)
  local id = tonumber(s.id)
  local b
  for _, x in ipairs(d.catalog:backups()) do
    if x.id == id then
      b = x
    end
  end
  if not b then
    E.raise("ERROR", "no such backup: %s", tostring(s.id))
  end
  ---@cast b -nil
  local name = b.extname:lower()
  if b.restored then
    E.raise("ERROR", "backup %d was restored already", b.id)
  end
  local now = d.catalog:extension(name)
  if now ~= b.to then
    E.raise(
      "ERROR",
      "backup %d is of extension %s's data of version %s, before its upgrade to %s; the "
        .. "data is now of version %s",
      b.id,
      name,
      b.from,
      b.to,
      tostring(now or "none (the extension was dropped)")
    )
  end
  local fs, journal = d.fs, session.journal
  local paths = {}
  for i, f in ipairs(M.files(b.files)) do
    local path = absolute(d, f.file)
    local bpath = find_backup(d, f.file, b.id)
    local shown = commit.relative(d.unit, bpath) or bpath
    local text = fs.read(bpath)
    if not text then
      E.raise("IOERR", "backup %d: %s is missing", b.id, shown)
    elseif #text ~= f.bytes then
      E.raise("CORRUPT", "backup %d: %s has %d bytes, not %d", b.id, shown, #text, f.bytes)
    end
    for st in pairs(d.dirty) do
      if st.file == path then
        E.raise(
          "ERROR",
          "cannot restore backup %d in the transaction that changed %s",
          b.id,
          f.file
        )
      end
    end
    local cur = fs.exists(path) == "file" and fs.read(path) or false
    journal:push(d:write_file(path, text, cur))
    paths[path] = true
    paths[i] = f.file
  end
  -- The tables read from those files are read again (from the restored text, once the
  -- extension is upgraded again or its code is the old one).
  local stores = d.stores
  local dropped = {}
  for key, st in pairs(stores) do
    if st.file and paths[st.file] then
      dropped[key] = st
      stores[key] = nil
    end
  end
  d.gen = (d.gen or 0) + 1
  journal:push(function()
    for key, st in pairs(dropped) do
      stores[key] = st
    end
    d.gen = (d.gen or 0) + 1
  end)
  journal:push(d.catalog:set_extension(name, b.from))
  journal:push(d.catalog:mark_restored(b.id))
  local pkg = d.realm.packages[name]
  local state, extversion = d.ext_state[name], pkg and pkg.extversion
  d.ext_state[name] = M.restored_state(name, b, pkg and pkg.version)
  if pkg then
    pkg.extversion = b.from
  end
  journal:push(function()
    d.ext_state[name] = state
    if pkg then
      pkg.extversion = extversion
    end
  end)
  declare.notify(
    session,
    "notice",
    "backup %d restored: extension %s's data is of version %s again (%s)",
    b.id,
    name,
    b.from,
    table.concat(paths, ", ")
  )
  return #paths
end

---The state of an extension whose upgrade was undone (versions.decide, M.restore).
---@param name string
---@param b table the restored backup
---@param code string? the code's version
---@return table
function M.restored_state(name, b, code)
  local st = { version = b.from, code = code, from = b.from, to = b.to }
  if code == b.from then
    st.state = "enabled"
    return st
  end
  st.state = "pending_upgrade"
  st.reason = (
    "extension %s: its upgrade from %s to %s was undone (backup %d restored), so it is "
    .. "not upgraded again by itself (ALTER EXTENSION %s UPDATE)"
  ):format(name, b.from, b.to, b.id, name)
  return st
end

return M
