-- The rockspecs install every module: build.modules lists each file of lua/flatql/ under
-- its module name, no more, no less (a new module that is not listed would be missing
-- from an installed flatql). The scm rockspec is checked against the working tree, a
-- release's against the files of its tag (once the tag exists).
local function files(tag)
  local out = {}
  local cmd = "find lua/flatql -name '*.lua' | sort"
  if tag then
    cmd = ("git ls-tree -r --name-only '%s' lua/flatql | grep '\\.lua$'"):format(tag)
  end
  local p = assert(io.popen(cmd))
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

local function tagged(tag)
  local p = assert(io.popen(("git rev-parse -q --verify 'refs/tags/%s' 2>/dev/null"):format(tag)))
  local out = p:read("*a")
  p:close()
  return out ~= ""
end

describe("rockspecs", function()
  local p = assert(io.popen("ls flatql-scm-1.rockspec rockspecs/*.rockspec"))
  for path in p:lines() do
    it(path .. " lists every module", function()
      local spec = rockspec(path)
      local tag = spec.source.tag
      local want = files(tag and tagged(tag) and tag or nil)
      assert.are.same(want, spec.build.modules)
      assert.are.same({ "bin/flatql" }, spec.build.install.bin)
    end)
  end
  p:close()
end)
