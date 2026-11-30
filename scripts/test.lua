-- `make test`: the busted specs (spec/**/*_spec.lua) on each interpreter in deps/.
--   deps/lua/jit/bin/luajit scripts/test.lua [all|5.1|jit|5.4] [FILE]
-- A spec that does not compile fails the run before busted starts, with its error.
package.path = "./?.lua;" .. package.path
local tools = require("scripts.tools")

local which, file = arg[1], arg[2]
local files = (file and file ~= "") and { file } or tools.lua_files("spec")

for _, f in ipairs(files) do
  local ok, err = loadfile(f)
  if not ok then
    io.stderr:write("cannot load ", f, ": ", tostring(err), "\n")
    os.exit(1)
  end
end

local failed = {}
for _, rt in ipairs(tools.select(which)) do
  io.stdout:write("test: ", rt, "\n")
  io.stdout:flush()
  local cmd = "FLATQL_RT=" .. rt .. " " .. tools.q(tools.runtimes[rt].busted) .. " --run=default"
  if file and file ~= "" then
    cmd = cmd .. " " .. tools.q(file)
  end
  if not tools.run(cmd) then
    failed[#failed + 1] = rt
  end
end
if #failed > 0 then
  io.stderr:write("test: failed on ", table.concat(failed, ", "), "\n")
  os.exit(1)
end
