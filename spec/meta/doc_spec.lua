-- doc/: the user guide's index (doc/README.md) and its chapters agree: every chapter file
-- is linked from the index, every link of the index points to an existing file.
local function chapters()
  local out = {}
  local p = assert(io.popen("find doc -maxdepth 1 -name '*.md' ! -name README.md -type f"))
  for line in p:lines() do
    out[#out + 1] = line:gsub("^doc/", "")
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

describe("doc/", function()
  local index = read("doc/README.md")

  it("links every chapter from its index", function()
    local unlinked = {}
    for _, c in ipairs(chapters()) do
      if
        not index:find("](" .. c .. ")", 1, true) and not index:find("](" .. c .. "#", 1, true)
      then
        unlinked[#unlinked + 1] = c
      end
    end
    assert.are.same({}, unlinked)
  end)

  it("links only to files that exist", function()
    local missing = {}
    for target in index:gmatch("%]%(([^)#]+)[^)]*%)") do
      if not target:match("^%a+://") then
        local f = io.open("doc/" .. target, "rb")
        if f then
          f:close()
        else
          missing[#missing + 1] = target
        end
      end
    end
    assert.are.same({}, missing)
  end)
end)
