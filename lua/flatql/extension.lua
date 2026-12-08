-- Extensions (design 16): packages of functions, aggregates, collations, command-line
-- output modes and file formats, found by name in a search path the caller gives
-- (open's extension_path, FLATQL_EXTENSION_PATH, the CLI's -ext-dir) and never in the data
-- directory. A package is a directory named after it:
--
--   textkit/textkit.control           comment, version, flatql_api, requires, compatible,
--                                     provides (PG's key = 'value' lines, parsed only)
--   textkit/lua/flatql/functions/slugify.lua      an object, named by its file
--   textkit/lua/flatql/formats/txt/init.lua       a format, named by its directory
--   textkit/lua/textkit/util.lua      the package's own module: require("textkit.util")
--
-- Its code runs in an environment of its own (globals read through to _G, written to the
-- environment), whose require finds the package's modules first: flatql's package.path and
-- globals do not change. Objects load when first used (realm.lua).
local M = {}

local E = require("flatql.error")

M.API = 1

-- The kinds of objects a package may provide (provides = 'functions/slugify, ...'), and
-- where each one's file is.
M.KINDS = {
  functions = "lua/flatql/functions/%s.lua",
  aggregates = "lua/flatql/aggregates/%s.lua",
  collations = "lua/flatql/collations/%s.lua",
  ["cli/modes"] = "lua/flatql/cli/modes/%s.lua",
  formats = "lua/flatql/formats/%s/init.lua",
}
local LATER = { types = true, index_types = true } -- phase 3

local function join(a, b)
  if a:sub(-1) == "/" or a:sub(-1) == "\\" then
    return a .. b
  end
  return a .. "/" .. b
end
M.join = join

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function list(s)
  local out = {}
  for item in (s or ""):gmatch("[^,]+") do
    item = trim(item)
    if item ~= "" then
      out[#out + 1] = item
    end
  end
  return out
end

---The search path: the option's directories (a string or a list), then
---FLATQL_EXTENSION_PATH's (':' between them; ';' on Windows).
---@param opt string|string[]|nil
---@return string[]
function M.search_path(opt)
  local out = {}
  if type(opt) == "string" then
    out[1] = opt
  elseif type(opt) == "table" then
    for _, d in ipairs(opt) do
      out[#out + 1] = d
    end
  end
  local env = os.getenv("FLATQL_EXTENSION_PATH")
  if env and env ~= "" then
    local sep = package.config:sub(1, 1) == "\\" and ";" or ":"
    for d in env:gmatch("[^" .. sep .. "]+") do
      out[#out + 1] = d
    end
  end
  return out
end

---A .control file's settings (PostgreSQL's format: key = 'value', # comments), checked.
---@param text string
---@param file string for errors
---@return table
function M.parse_control(text, file)
  local kv = {}
  local n = 0
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    local l = trim((line:gsub("\r$", "")))
    if l ~= "" and l:sub(1, 1) ~= "#" then
      local k, v = l:match("^([%a_][%w_]*)%s*=%s*(.-)%s*$")
      if v then
        local q = v:match("^'(.*)'%s*$") or v:match("^'(.*)'%s*#.*$")
        if q then
          v = q:gsub("''", "'")
        else
          v = trim((v:gsub("%s#.*$", "")))
        end
      end
      if not k then
        E.raise("ERROR", "%s:%d: expected key = 'value'", file, n)
      end
      kv[k] = v
    end
  end
  local api = tonumber(kv.flatql_api)
  if kv.version == nil or kv.version == "" then
    E.raise("ERROR", "%s: no version", file)
  elseif api ~= M.API then
    E.raise(
      "ERROR",
      "%s: flatql_api %s is not supported (this flatql has %d)",
      file,
      tostring(kv.flatql_api),
      M.API
    )
  end
  local provides = {}
  for _, p in ipairs(list(kv.provides)) do
    local kind, name = p:match("^(.+)/([^/]+)$")
    if kind and LATER[kind] then
      E.raise("UNSUPPORTED", "%s: %s is not supported yet (phase 3)", file, p)
    elseif not (kind and M.KINDS[kind]) or name:find("[^%w_]") then
      E.raise("ERROR", "%s: provides %s: not kind/name (functions, aggregates, ...)", file, p)
    end
    provides[#provides + 1] = { kind = kind, name = name:lower(), id = kind .. "/" .. name:lower() }
  end
  return {
    comment = kv.comment,
    version = kv.version,
    flatql_api = api,
    requires = list(kv.requires),
    compatible = list(kv.compatible),
    provides = provides,
  }
end

---The package of an extension in the search path (the first directory that has it), or
---nil.
---@param fs table
---@param path string[]
---@param name string
---@return table? { name, dir, control fields... }
function M.find(fs, path, name)
  if not name:find("^[%w_%-]+$") then
    E.raise("ERROR", "bad extension name: %s", name)
  end
  for _, d in ipairs(path) do
    local dir = join(d, name)
    local file = join(dir, name .. ".control")
    if fs.exists(file) == "file" then
      local text, err = fs.read(file)
      if not text then
        E.raise("IOERR", "%s", tostring(err))
      end
      local ext = M.parse_control(text, file)
      ext.name, ext.dir, ext.control = name, dir, file
      return ext
    end
  end
  return nil
end

---A Lua chunk compiled in env (Lua 5.1 / LuaJIT: set the function's environment; 5.2+:
---load's env argument).
local set_env, load_string = rawget(_G, "setfenv"), rawget(_G, "loadstring")
local function compile(text, chunkname, env)
  if set_env then
    local f, err = load_string(text, chunkname)
    if f then
      set_env(f, env)
    end
    return f, err
  end
  return (load --[[@as function]])(text, chunkname, "t", env)
end

---The environment an extension's code runs in: its own globals over _G, and a require
---that finds modules of the enabled packages (lua/<module path>.lua) before flatql's.
---@param fs table
---@param packages table name -> package (the realm's enabled ones)
---@return table env
function M.environment(fs, packages)
  local env = setmetatable({}, { __index = _G })
  local loaded = {}
  env.require = function(mod)
    if loaded[mod] ~= nil then
      return loaded[mod]
    end
    local top = mod:match("^([^.]+)")
    local pkg = packages[top]
    if pkg then
      local file = join(pkg.dir, "lua/" .. mod:gsub("%.", "/") .. ".lua")
      local what = fs.exists(file)
      if what ~= "file" then
        file = join(pkg.dir, "lua/" .. mod:gsub("%.", "/") .. "/init.lua")
        what = fs.exists(file)
      end
      if what == "file" then
        local text = assert(fs.read(file))
        local f, err = compile(text, "@" .. file, env)
        if not f then
          error(err, 2)
        end
        local v = f(mod)
        if v == nil then
          v = true
        end
        loaded[mod] = v
        return v
      end
    end
    return require(mod)
  end
  return env
end

---Load one object of a package: its descriptor table.
---@param fs table
---@param env table from M.environment
---@param pkg table
---@param kind string
---@param name string
---@return table
function M.load_object(fs, env, pkg, kind, name)
  local file = join(pkg.dir, M.KINDS[kind]:format(name))
  local text, err = fs.read(file)
  if not text then
    E.raise("ERROR", "extension %s: %s/%s: %s", pkg.name, kind, name, tostring(err))
  end
  local f, cerr = compile(text, "@" .. file, env)
  if not f then
    E.raise("ERROR", "extension %s: %s", pkg.name, tostring(cerr))
  end
  local ok, d = pcall(f, name)
  if not ok then
    E.raise("ERROR", "extension %s: %s", pkg.name, tostring(d))
  elseif type(d) ~= "table" then
    E.raise("ERROR", "extension %s: %s does not return a table", pkg.name, file)
  end
  return d
end

---With a backend that lists directories: the objects a package's files provide, as
---"kind/name" ids (to check provides against).
---@param fs table
---@param pkg table
---@return table? set of ids, nil when the backend cannot list
function M.scan(fs, pkg)
  if not fs.capabilities().listdir then
    return nil
  end
  local out = {}
  for kind, pattern in pairs(M.KINDS) do
    local dir = join(pkg.dir, pattern:match("^(.*)/[^/]*%%s"))
    for _, n in ipairs(fs.listdir(dir) or {}) do
      if kind == "formats" then
        if fs.exists(join(join(dir, n), "init.lua")) == "file" then
          out[kind .. "/" .. n:lower()] = true
        end
      else
        local stem = n:match("^(.+)%.lua$")
        if stem then
          out[kind .. "/" .. stem:lower()] = true
        end
      end
    end
  end
  return out
end

return M
