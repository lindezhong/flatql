-- The lfs fs backend (ARCHITECTURE.md#fs-backends): LuaFileSystem when it is installed,
-- for listing, creating and removing directories, attributes and POSIX byte-range locks
-- (lfs.lock is fcntl there; on Windows it is _locking, exclusive only, so no locks).
-- Reading, writing and renaming are stdlib's; nothing is synced.
local M = {}

local stdlib = require("flatql.fs.stdlib")
local lockfile = require("flatql.fs.lockfile")

local lfs

M.name = "lfs"
M.windows = stdlib.windows

for _, k in ipairs({
  "read",
  "open",
  "write",
  "remove",
  "rename",
  "replace",
  "sleep",
  "sync",
  "tempfile",
}) do
  M[k] = stdlib[k]
end

function M.available()
  local ok, mod = pcall(require, "lfs")
  if not ok or type(mod) ~= "table" or not mod.dir then
    return false, "LuaFileSystem is not installed"
  end
  lfs = mod
  return true
end

function M.exists(path)
  local mode = lfs.attributes(path, "mode")
  if mode == nil then
    return nil
  end
  return mode == "directory" and "directory" or "file"
end

function M.listdir(path)
  local ok, iter, dir = pcall(lfs.dir, path)
  if not ok then
    return nil, tostring(iter), M.exists(path) and "io" or "notfound"
  end
  local names = {}
  for name in iter, dir do
    if name ~= "." and name ~= ".." then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  return names
end

function M.mkdir(path)
  local ok, err, code = lfs.mkdir(path)
  if not ok then
    return nil, path .. ": " .. tostring(err), stdlib.kind(code)
  end
  return true
end

function M.rmdir(path)
  local ok, err, code = lfs.rmdir(path)
  if not ok then
    return nil, path .. ": " .. tostring(err), stdlib.kind(code)
  end
  return true
end

---{ size, mtime (seconds), mtime_nsec (0: lfs has seconds only), inode (text) }.
function M.stat(path)
  local a, err = lfs.attributes(path)
  if not a then
    return nil, tostring(err), "notfound"
  end
  return { size = a.size, mtime = a.modification, mtime_nsec = 0, inode = tostring(a.ino) }
end

function M.abspath(path)
  if stdlib.absolute(path) then
    return path
  end
  local cwd = lfs.currentdir()
  local sep = M.windows and "\\" or "/"
  return (cwd:gsub("[\\/]$", "") .. sep .. path:gsub("^%.[\\/]", ""))
end

local locks = lockfile.new({
  open = function(path)
    local f, err = io.open(path, "a+b")
    return f, err
  end,
  lock = function(f, exclusive, start, len)
    local ok, err = lfs.lock(f, exclusive and "w" or "r", start, len)
    if ok then
      return true
    end
    local _ = err
    return false
  end,
  unlock = function(f, start, len)
    lfs.unlock(f, start, len)
  end,
})

function M.lock(path, mode)
  if M.windows then
    return stdlib.unsupported()
  end
  local key = M.abspath(path)
  return locks.lock(key, path, mode)
end

function M.unlock(path)
  if M.windows then
    return stdlib.unsupported()
  end
  return locks.unlock(M.abspath(path))
end

---EXCLUSIVE back to the level held before (lockfile.lua downgrade).
function M.downgrade(path, mode)
  if M.windows then
    return stdlib.unsupported()
  end
  return locks.downgrade(M.abspath(path), mode)
end

M._locks = locks

function M.capabilities()
  return {
    listdir = true,
    mkdir = true,
    rmdir = true,
    atomic_replace = not M.windows,
    sync = false,
    stat = true,
    lock = not M.windows,
    abspath = true,
  }
end

return M
