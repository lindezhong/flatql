-- `make test-wine`: the specs that touch the file system (spec/fs/, databases, commit,
-- extensions), run by the Windows LuaJIT (make deps-wine) under Wine, in a Wine prefix of
-- its own (deps/wine/), with spec/wine/runner.lua for busted. Wine itself must be installed.
--   deps/lua/jit/bin/luajit scripts/test_wine.lua [FILE]
package.path = "./?.lua;" .. package.path
local tools = require("scripts.tools")

local exe = "deps/lua/jit-win/luajit.exe"
if not io.open(exe, "rb") then
  io.stderr:write("test-wine: no ", exe, " (make deps-wine)\n")
  os.exit(1)
end
if not tools.run("command -v wine >/dev/null 2>&1") then
  io.stderr:write("test-wine: wine is not installed\n")
  os.exit(1)
end

local files = {}
if arg[1] and arg[1] ~= "" then
  files[1] = arg[1]
else
  local p = assert(
    io.popen(
      "find spec/fs spec/databases_spec.lua spec/commit_spec.lua spec/declare_spec.lua spec/extension_spec.lua spec/upgrade_spec.lua spec/backup_spec.lua spec/alter_spec.lua spec/syswrite_spec.lua spec/vacuum_spec.lua -name '*_spec.lua' | sort"
    )
  )
  for f in p:lines() do
    files[#files + 1] = f
  end
  p:close()
end

local cwd = assert(io.popen("pwd")):read("*l")
local paths = table.concat({
  "./lua/?.lua",
  "./lua/?/init.lua",
  "./?.lua",
  "./?/init.lua",
  "./deps/rocks/jit/share/lua/5.1/?.lua",
  "./deps/rocks/jit/share/lua/5.1/?/init.lua",
}, ";")
local env = table.concat({
  "WINEPREFIX=" .. tools.q(cwd .. "/deps/wine"),
  "WINEDEBUG=-all",
  "LUA_PATH=" .. tools.q(paths),
  "FLATQL_LUA=" .. tools.q("deps\\lua\\jit-win\\luajit.exe"),
}, " ")
io.stdout:write("test-wine: ", #files, " file(s) under ", exe, "\n")
io.stdout:flush()
local ok = tools.run(env .. " wine " .. exe .. " spec/wine/runner.lua " .. table.concat(files, " "))
os.exit(ok and 0 or 1)
