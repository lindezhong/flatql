-- Shared helpers of the specs: golden files, temporary directories, and the fs backend the
-- run asks for. Spec code may use what the library may not (io.popen, os.execute).
local M = {}

M.GOLDEN = "spec/golden/"

local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

local function write(path, data)
  local dir = path:match("^(.*)/[^/]+$")
  if dir then
    os.execute("mkdir -p '" .. dir .. "'")
  end
  local f = assert(io.open(path, "wb"))
  f:write(data)
  f:close()
end

---Compare text with spec/golden/<name>.txt. UPDATE_GOLDEN=1 rewrites the file; a missing
---file is created and the case fails once, to be reviewed. On a mismatch the actual text
---is saved next to it as .actual (git-ignored).
---@param name string a path under spec/golden/, without .txt
---@param actual string
function M.golden(name, actual)
  local path = M.GOLDEN .. name .. ".txt"
  local expected = read(path)
  if os.getenv("UPDATE_GOLDEN") == "1" or expected == nil then
    write(path, actual)
    if os.getenv("UPDATE_GOLDEN") ~= "1" then
      error("golden file created, review and re-run: " .. path, 2)
    end
    return
  end
  local actual_path = M.GOLDEN .. name .. ".actual"
  if expected ~= actual then
    write(actual_path, actual)
    error(
      ("golden mismatch for %s (see %s, update with UPDATE_GOLDEN=1)"):format(path, actual_path),
      2
    )
  end
  os.remove(actual_path)
end

---A new empty directory; remove it with M.rmdir.
---@return string
function M.tmpdir()
  local path = os.tmpname()
  os.remove(path)
  assert(os.execute("mkdir -p '" .. path .. "'"))
  return path
end

---Remove a directory made by M.tmpdir and everything in it.
---@param path string
function M.rmdir(path)
  assert(path:match("^/tmp/") or path:match("^/var/"), "not a temporary directory: " .. path)
  os.execute("rm -rf '" .. path .. "'")
end

---The fs backend this run forces (FLATQL_FS=ffi|lfs|stdlib), nil to let flatql choose.
---Specs pass it to flatql.open as { fs = ... } (ARCHITECTURE.md#fs-backends).
---@return "ffi"|"lfs"|"stdlib"|nil
function M.fs_backend()
  local fs = os.getenv("FLATQL_FS")
  if fs == nil or fs == "" then
    return nil
  end
  assert(fs == "ffi" or fs == "lfs" or fs == "stdlib", "FLATQL_FS must be ffi, lfs or stdlib")
  return fs
end

---The interpreter this run is on, as scripts/tools.lua names it: "5.1", "jit" or "5.4".
---@return string
function M.runtime()
  if rawget(_G, "jit") then
    return "jit"
  end
  return (_VERSION:match("^Lua (%d+%.%d+)$"))
end

return M
