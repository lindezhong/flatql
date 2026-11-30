-- Where the development tools of `make deps` (scripts/bootstrap.sh) live, read from the pins
-- in scripts/pins.sh, for the Lua recipes: lint, fmt, test, bench. Run by deps/lua/jit.
local M = {}

M.DEPS = "deps"

---The interpreters the tests and benchmarks run on: name -> deps/ paths.
---@type table<string, { lua: string, busted: string }>
M.runtimes = {
  ["5.1"] = { lua = "deps/lua/5.1/bin/lua", busted = "deps/rocks/5.1/bin/busted" },
  ["5.4"] = { lua = "deps/lua/5.4/bin/lua", busted = "deps/rocks/5.4/bin/busted" },
  jit = { lua = "deps/lua/jit/bin/luajit", busted = "deps/rocks/jit/bin/busted" },
}
M.order = { "5.1", "jit", "5.4" }

---KEY=value lines of scripts/pins.sh.
---@return table<string, string>
function M.pins()
  local pins = {}
  for line in io.lines("scripts/pins.sh") do
    local k, v = line:match("^([%w_]+)=(%S+)$")
    if k then
      pins[k] = v
    end
  end
  return pins
end

local function exists(path)
  local f = io.open(path, "rb")
  if f then
    f:close()
  end
  return f ~= nil
end

---The path of a tool's program, or exit telling to run make deps.
---@param name "stylua"|"lua-language-server"|"luacheck"
---@return string
function M.bin(name)
  local pins = M.pins()
  local path
  if name == "stylua" then
    path = ("deps/tools/stylua-%s/stylua"):format(pins.STYLUA_VERSION)
  elseif name == "lua-language-server" then
    path = ("deps/tools/lua-language-server-%s/bin/lua-language-server"):format(pins.LUALS_VERSION)
  elseif name == "luacheck" then
    path = "deps/rocks/jit/bin/luacheck"
  else
    error("unknown tool " .. name)
  end
  if not exists(path) then
    io.stderr:write(("%s is not installed; run make deps\n"):format(name))
    os.exit(1)
  end
  return path
end

---The runtimes named by `which` ("all" or one of M.order), in order.
---@param which string?
---@return string[]
function M.select(which)
  if which == nil or which == "" or which == "all" then
    return M.order
  end
  if not M.runtimes[which] then
    io.stderr:write(("unknown runtime %s (5.1, jit, 5.4 or all)\n"):format(which))
    os.exit(1)
  end
  return { which }
end

---Quote a word for /bin/sh.
---@param s string
---@return string
function M.q(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

---Run a shell command; true when it exits 0 (os.execute's result differs between 5.1 and
---5.2+, LuaJIT returning 5.1's).
---@param cmd string
---@return boolean
function M.run(cmd)
  local a, _, c = os.execute(cmd)
  if type(a) == "number" then
    return a == 0
  end
  return a == true and (c == nil or c == 0)
end

---Every .lua file under a directory (find(1)), sorted.
---@param dir string
---@return string[]
function M.lua_files(dir)
  local out = {}
  local p = io.popen("find " .. M.q(dir) .. " -name '*.lua' -type f 2>/dev/null")
  if p then
    for line in p:lines() do
      out[#out + 1] = line
    end
    p:close()
  end
  table.sort(out)
  return out
end

return M
