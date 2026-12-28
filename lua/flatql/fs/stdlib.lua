-- The stdlib fs backend (ARCHITECTURE.md#fs-backends, design 12.3): io and os only. Files
-- are read, written, renamed and removed; a directory cannot be listed or created, nothing
-- can be locked or synced. On POSIX rename replaces a file atomically and remove deletes
-- an empty directory; on Windows neither (the CRT), and a sharing violation is retried.
local M = {}

local unpack = rawget(_G, "unpack") or rawget(table, "unpack")

M.name = "stdlib"
M.windows = package.config:sub(1, 1) == "\\"

local ENOENT, EACCES, EEXIST, ENOTDIR = 2, 13, 17, 20

-- The kind of a failure from its errno (the CRT uses the same numbers for these).
local function kind(code)
  if code == ENOENT or code == ENOTDIR then
    return "notfound"
  elseif code == EEXIST then
    return "exists"
  elseif code == EACCES then
    return "denied"
  end
  return "io"
end
M.kind = kind

-- On Windows another program holding the file (an editor, an antivirus) gives EACCES:
-- retried as SQLite does (os_win.c winRetryIoerr: 10 times, 25 ms more each time).
local function retry(f, ...)
  local n = 0
  while true do
    local ok, err, code = f(...)
    if ok or not M.windows or code ~= EACCES or n >= 10 then
      return ok, err, code
    end
    n = n + 1
    M.sleep(25 * n)
  end
end
M.retry = retry

-- Temporary files (spill.lua) ----------------------------------------------------------------

---A Lua file as a temporary one: { append(bytes), read(from, n), close() }, the first two nil
---and a message on a failure.
function M.temporary(f)
  local size = 0
  return {
    append = function(s)
      local ok, err = f:seek("set", size)
      if ok then
        ok, err = f:write(s)
      end
      if ok then
        ok, err = f:flush() -- (a full disk is found here, not at a read)
      end
      if not ok then
        return nil, err
      end
      size = size + #s
      return true
    end,
    read = function(from, n)
      local ok, err = f:seek("set", from)
      if not ok then
        return nil, err
      end
      return f:read(n)
    end,
    close = function()
      return f:close()
    end,
  }
end

---The directories for temporary files, the first that works to be taken: FLATQL_TMPDIR, the
---system's variables, the system's directory.
---@param vars string[]
---@param system string
---@return string[]
function M.temp_dirs(vars, system)
  local dirs = {}
  for _, name in ipairs({ "FLATQL_TMPDIR", unpack(vars) }) do
    local dir = os.getenv(name)
    if dir and dir ~= "" then
      dirs[#dirs + 1] = dir
    end
  end
  dirs[#dirs + 1] = system
  return dirs
end

---A new temporary file, which goes when it is closed or collected: here the C library's, in a
---directory of its choice (the variables are not read). Nil and a message when there is none.
function M.tempfile()
  local ok, f, err = pcall(io.tmpfile)
  if not ok or not f then
    return nil, tostring(ok and err or f)
  end
  return M.temporary(f)
end

local function unsupported()
  return nil, "unsupported", "unsupported"
end
M.unsupported = unsupported

function M.available()
  return true
end

---The bytes of a file.
function M.read(path)
  local f, err, code = retry(io.open, path, "rb")
  if not f then
    return nil, err, kind(code)
  end
  local s, rerr = f:read("*a")
  f:close()
  if s == nil then
    return nil, path .. ": " .. tostring(rerr), "io"
  end
  return s
end

---A file open for reading, to be read in parts (storage/stream.lua).
function M.open(path)
  local f, err, code = retry(io.open, path, "rb")
  if not f then
    return nil, err, kind(code)
  end
  return f
end

---Write a file whole (created or truncated).
function M.write(path, data)
  local f, err, code = retry(io.open, path, "wb")
  if not f then
    return nil, err, kind(code)
  end
  local ok, werr = f:write(data)
  local cok, cerr = f:close()
  if not ok or not cok then
    return nil, path .. ": " .. tostring(werr or cerr), "io"
  end
  return true
end

function M.remove(path)
  local ok, err, code = retry(os.remove, path)
  if not ok then
    return nil, err, kind(code)
  end
  return true
end

function M.rename(from, to)
  local ok, err, code = retry(os.rename, from, to)
  if not ok then
    return nil, err, kind(code)
  end
  return true
end

---Replace target by tmp atomically: POSIX rename; Windows cannot (rename fails on an
---existing target).
function M.replace(tmp, target)
  if M.windows then
    return unsupported()
  end
  return M.rename(tmp, target)
end

---"file", "directory" or nil. A path exists when renaming it to itself does not say it
---is missing; it is a directory when it cannot be read as a file.
function M.exists(path)
  local ok, _, code = os.rename(path, path)
  if not ok and kind(code) == "notfound" then
    return nil
  end
  local f = io.open(path, "rb")
  if not f then
    return "directory" -- exists (rename said so) but does not open: Windows' directories
  end
  local s, _, rcode = f:read(1)
  f:close()
  if s == nil and rcode ~= nil then
    return "directory" -- EISDIR
  end
  return "file"
end

M.listdir = unsupported
M.mkdir = unsupported

---Remove an empty directory: C's remove() does on POSIX, not on Windows.
function M.rmdir(path)
  if M.windows then
    return unsupported()
  end
  if M.exists(path) ~= "directory" then
    return nil, path .. ": not a directory", "notfound"
  end
  return M.remove(path)
end

M.sync = unsupported
M.stat = unsupported
M.lock = unsupported
M.unlock = unsupported
M.downgrade = unsupported
M.isatty = unsupported

---Wait ms milliseconds (a busy wait on os.clock: nothing else is portable).
function M.sleep(ms)
  local stop = os.clock() + ms / 1000
  while os.clock() < stop do -- luacheck: ignore 542
  end
end

local function absolute(path)
  if M.windows then
    return path:match("^%a:[\\/]") or path:match("^[\\/][\\/]")
  end
  return path:sub(1, 1) == "/"
end
M.absolute = absolute

---An absolute path: as it is, or joined to $PWD (POSIX); a relative path cannot be made
---absolute on Windows without a library.
function M.abspath(path)
  if absolute(path) then
    return path
  end
  local pwd = not M.windows and os.getenv("PWD")
  if not pwd then
    return unsupported()
  end
  return (pwd:gsub("/$", "") .. "/" .. path:gsub("^%./", ""))
end

function M.capabilities()
  return {
    listdir = false,
    mkdir = false,
    rmdir = not M.windows,
    atomic_replace = not M.windows,
    sync = false,
    stat = false,
    lock = false,
    abspath = not M.windows,
  }
end

return M
