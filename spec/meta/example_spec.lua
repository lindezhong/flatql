-- example/: its index (example/README.md) and its topics agree: every topic directory is
-- linked from the index, every link points to an existing directory. Running the examples
-- and comparing their results is spec/examples_spec.lua (once flatql runs SQL).
local function topics()
  local out = {}
  local p = assert(io.popen("find example -mindepth 1 -maxdepth 1 -type d"))
  for line in p:lines() do
    out[#out + 1] = line:gsub("^example/", "")
  end
  p:close()
  table.sort(out)
  return out
end

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

describe("example/", function()
  local index = read("example/README.md")

  it("links every topic from its index", function()
    local unlinked = {}
    for _, t in ipairs(topics()) do
      if not index:find("](" .. t .. "/)", 1, true) then
        unlinked[#unlinked + 1] = t
      end
    end
    assert.are.same({}, unlinked)
  end)

  it("links only to topics that exist", function()
    local missing = {}
    for target in index:gmatch("%]%(([^)]+)/%)") do
      local p = io.popen("test -d 'example/" .. target .. "' && echo yes")
      local yes = p and p:read("*l")
      if p then
        p:close()
      end
      if yes ~= "yes" then
        missing[#missing + 1] = target
      end
    end
    assert.are.same({}, missing)
  end)
end)
