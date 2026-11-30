-- `make lint` / `make fmt`: StyLua (format), luacheck (static checks) and
-- lua-language-server (types, Warning and up) on the repository.
--   deps/lua/jit/bin/luajit scripts/lint.lua        check everything; exits 1 on a problem
--   deps/lua/jit/bin/luajit scripts/lint.lua fmt    format with StyLua
package.path = "./?.lua;" .. package.path
local tools = require("scripts.tools")

-- What is ours (deps/ is not), those that exist; bin/flatql is Lua without the extension.
local PATHS = {}
for _, p in ipairs({ "lua", "spec", "bench", "scripts", "bin/flatql" }) do
  if tools.run("test -e " .. tools.q(p)) then
    PATHS[#PATHS + 1] = p
  end
end

local function words(list)
  local out = {}
  for i, w in ipairs(list) do
    out[i] = tools.q(w)
  end
  return table.concat(out, " ")
end

local function stylua(check)
  return tools.run(tools.q(tools.bin("stylua")) .. (check and " --check " or " ") .. words(PATHS))
end

local function luacheck()
  return tools.run(
    tools.q(tools.bin("luacheck")) .. " --formatter plain --codes --quiet " .. words(PATHS)
  )
end

---lua-language-server --check prints its findings and exits 1 when there are some.
local function luals()
  local log = os.tmpname()
  os.remove(log)
  local ok = tools.run(
    tools.q(tools.bin("lua-language-server"))
      .. " --check=. --checklevel=Warning --check_format=pretty --logpath="
      .. tools.q(log)
  )
  os.execute("rm -rf " .. tools.q(log))
  return ok
end

if arg[1] == "fmt" then
  os.exit(stylua(false) and 0 or 1)
end

local failed = {}
for _, step in ipairs({ { "stylua", stylua, true }, { "luacheck", luacheck }, { "luals", luals } }) do
  io.stdout:write("lint: ", step[1], "\n")
  io.stdout:flush()
  if not step[2](step[3]) then
    failed[#failed + 1] = step[1]
  end
end
if #failed > 0 then
  io.stderr:write("lint: failed: ", table.concat(failed, ", "), "\n")
  os.exit(1)
end
io.stdout:write("lint: ok\n")
