-- `make example TOPIC=basics`: run a topic of example/ and show each statement with its
-- result. The topic's db/ (when it has one) is copied to deps/example/<topic>/ first, fresh
-- for each file, so running an example never changes example/ (example/README.md).
--   deps/lua/jit/bin/luajit scripts/example.lua <topic>
package.path = "./?.lua;./lua/?.lua;./lua/?/init.lua;" .. package.path
local tools = require("scripts.tools")
local flatql = require("flatql")
local ex = require("spec.exampletest")

local topic = arg[1]
if not topic or topic == "" then
  io.stderr:write("usage: make example TOPIC=<topic> (a directory of example/)\n")
  os.exit(2)
end
local dir = "example/" .. topic
local p = assert(io.popen("find " .. tools.q(dir) .. " -maxdepth 1 -name '*.sql' | sort"))
local files = {}
for path in p:lines() do
  files[#files + 1] = path
end
p:close()
if #files == 0 then
  io.stderr:write("no .sql files in ", dir, "\n")
  os.exit(1)
end

local work = "deps/example/" .. topic

for _, path in ipairs(files) do
  -- A fresh copy of db/ for each file, as the tests run it.
  tools.run("rm -rf " .. tools.q(work) .. " && mkdir -p " .. tools.q(work))
  tools.run(
    "test -d "
      .. tools.q(dir .. "/db")
      .. " && cp -R "
      .. tools.q(dir .. "/db")
      .. " "
      .. tools.q(work)
      .. " || true"
  )
  io.stdout:write("== ", path, "\n")
  local f = assert(io.open(path, "rb"))
  local lines = {}
  for l in f:read("*a"):gmatch("([^\n]*)\n?") do
    lines[#lines + 1] = l
  end
  f:close()
  local data = work .. "/db"
  local has_db = tools.run("test -d " .. tools.q(data))
  local opts = { extension_path = { "example/extensions" } } -- the extensions topic's
  local db = assert(flatql.open(has_db and data or ":memory:", opts))
  for _, s in ipairs(ex.statements(lines)) do
    io.stdout:write("\n", s.sql, "\n")
    for _, l in ipairs(ex.result(db, s.sql)) do
      io.stdout:write(l, "\n")
    end
  end
  io.stdout:write("\n")
end
