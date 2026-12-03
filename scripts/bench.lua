-- `make bench` / `make bench-baseline`: the benchmarks (bench/**/*_bench.lua, busted task
-- bench) on LuaJIT and Lua 5.4, reported against bench/baseline/<rt>.json.
--   deps/lua/jit/bin/luajit scripts/bench.lua [all|5.1|jit|5.4] [TAGS]
--   deps/lua/jit/bin/luajit scripts/bench.lua --baseline [all|...]   keep the last results
package.path = "./?.lua;" .. package.path
local tools = require("scripts.tools")

local function runtimes(which)
  if which == nil or which == "" or which == "all" then
    return { "jit", "5.4" }
  end
  return tools.select(which)
end

if arg[1] == "--baseline" then
  os.execute("mkdir -p bench/baseline")
  for _, rt in ipairs(runtimes(arg[2])) do
    local from = ("deps/bench/%s.json"):format(rt)
    if not tools.run("cp " .. tools.q(from) .. " bench/baseline/") then
      io.stderr:write("bench: no ", from, "; run make bench first\n")
      os.exit(1)
    end
    io.stdout:write("bench: baseline ", rt, " <- ", from, "\n")
  end
  os.exit(0)
end

local tags = arg[2]
local failed = {}
for _, rt in ipairs(runtimes(arg[1])) do
  io.stdout:write("bench: ", rt, "\n")
  io.stdout:flush()
  local cmd = "FLATQL_RT=" .. rt .. " " .. tools.q(tools.runtimes[rt].busted) .. " --run=bench"
  if tags and tags ~= "" then
    cmd = cmd .. " --tags=" .. tools.q(tags)
  else
    cmd = cmd .. " --exclude-tags=large" -- 100k rows: TAGS=large
  end
  if not tools.run(cmd) then
    failed[#failed + 1] = rt
  end
end
if #failed > 0 then
  io.stderr:write("bench: failed on ", table.concat(failed, ", "), "\n")
  os.exit(1)
end
