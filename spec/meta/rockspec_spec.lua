-- The rockspecs install every module: build.modules lists each file of lua/flatql/ under
-- its module name, no more, no less (a new module that is not listed would be missing
-- from an installed flatql).
local function files()
  local out = {}
  local p = assert(io.popen("find lua/flatql -name '*.lua' | sort"))
  for path in p:lines() do
    local m = path:gsub("^lua/", ""):gsub("%.lua$", ""):gsub("/", "."):gsub("%.init$", "")
    out[m] = path
  end
  p:close()
  return out
end

-- A rockspec's variables (it is Lua: assignments only).
local function rockspec(path)
  local f = assert(io.open(path, "rb"))
  local src = f:read("*a")
  f:close()
  local env = {}
  local setfenv, loadstring = rawget(_G, "setfenv"), rawget(_G, "loadstring")
  local load52 = load --[[@as fun(s: string, name: string, mode: string, env: table): function?]]
  local chunk
  if setfenv then
    chunk = assert(loadstring(src, path))
    setfenv(chunk, env)
  else
    chunk = assert(load52(src, path, "t", env))
  end
  chunk()
  return env
end

describe("rockspecs", function()
  local want = files()
  local p = assert(io.popen("ls flatql-scm-1.rockspec rockspecs/*.rockspec"))
  for path in p:lines() do
    it(path .. " lists every module", function()
      local spec = rockspec(path)
      assert.are.same(want, spec.build.modules)
      assert.are.same({ "bin/flatql" }, spec.build.install.bin)
    end)
  end
  p:close()
end)
