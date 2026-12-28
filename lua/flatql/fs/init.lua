-- The file system (ARCHITECTURE.md#fs-backends, design 12): one interface over four
-- backends, the first that works chosen in this order (or opts.fs):
--   ffi     ffi_posix / ffi_windows: LuaJIT's ffi, libc or Win32    everything
--   lfs     LuaFileSystem, when installed                          no sync; Windows: no
--                                                                  atomic replace, no lock
--   stdlib  io and os                                              no listing, mkdir, lock,
--                                                                  sync, stat
-- Every function returns its result, or nil, a message and a kind: "notfound", "exists",
-- "denied", "busy", "unsupported" or "io". The layers above look at capabilities(), not
-- at the backend's name. tempfile() is an open file without a name: { append(bytes), read(from, n),
-- close() } (stdlib.temporary). A caller may add single capabilities (opts.mkdir, opts.listdir),
-- e.g. a Neovim plugin passing vim.uv functions from its own code.
local M = {}

local E = require("flatql.error")

M.ORDER = { "ffi", "lfs", "stdlib" }

local MODULES = {
  lfs = "flatql.fs.lfs",
  stdlib = "flatql.fs.stdlib",
}

-- The module of a backend, or nil and why it is not available here (checked once).
local loaded = {}
local function backend(name)
  local got = loaded[name]
  if got == nil then
    local modname = MODULES[name]
    if name == "ffi" then
      local windows = package.config:sub(1, 1) == "\\"
      modname = windows and "flatql.fs.ffi_windows" or "flatql.fs.ffi_posix"
    end
    if not modname then
      error("unknown fs backend " .. tostring(name), 3)
    end
    local mod = require(modname)
    local ok, why = mod.available()
    got = ok and { mod = mod } or { why = why or "not available" }
    loaded[name] = got
  end
  return got.mod, got.why
end

---The time in milliseconds since 1970: the ffi backend's clock where it works, else
---os.time()'s seconds (for the date functions' 'now').
---@return number
function M.clock()
  local mod = backend("ffi")
  if mod then
    return mod.clock()
  end
  return os.time() * 1000
end

---Whether a backend works here, and if not why.
---@param name "ffi"|"lfs"|"stdlib"
---@return boolean ok, string? why
function M.available(name)
  local mod, why = backend(name)
  return mod ~= nil, why
end

local OPS = {
  "read",
  "open",
  "write",
  "remove",
  "rename",
  "replace",
  "exists",
  "listdir",
  "mkdir",
  "rmdir",
  "sync",
  "sleep",
  "stat",
  "lock",
  "unlock",
  "downgrade",
  "abspath",
  "isatty",
  "tempfile",
}

---A file system: the chosen backend's functions, with opts' additions.
---@param opts { fs: string?, mkdir: function?, listdir: function? }?
---@return table fs { name, capabilities(), read, write, ... }
function M.open(opts)
  opts = opts or {}
  local mod
  if opts.fs then
    local why
    mod, why = backend(opts.fs)
    if not mod then
      E.raise("MISUSE", "fs backend %s is not available: %s", opts.fs, tostring(why))
    end
  else
    for _, name in ipairs(M.ORDER) do
      mod = backend(name)
      if mod then
        break
      end
    end
  end
  local fs = { name = mod.name, windows = mod.windows }
  for _, op in ipairs(OPS) do
    fs[op] = mod[op]
  end
  local caps = mod.capabilities()
  for _, op in ipairs({ "mkdir", "listdir" }) do
    local f = opts[op]
    if f and not caps[op] then
      -- A caller's function: true / a list, or nil and a message.
      fs[op] = function(path)
        local ok, r, err = pcall(f, path)
        if not ok then
          return nil, tostring(r), "io"
        elseif r == nil or r == false then
          return nil, tostring(err or (path .. ": " .. op .. " failed")), "io"
        end
        return r
      end
      caps[op] = true
    end
  end
  function fs.capabilities()
    local copy = {}
    for k, v in pairs(caps) do
      copy[k] = v
    end
    return copy
  end
  return fs
end

return M
