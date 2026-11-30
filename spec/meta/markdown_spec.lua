-- ARCHITECTURE.md#conventions: Markdown lines fit in 100 columns, tables excepted (a row
-- cannot be wrapped). Columns are display columns: an East Asian wide character counts 2.
local LIMIT = 100

local function files()
  local out = {}
  local p = assert(io.popen("find . -name '*.md' -not -path './deps/*' -type f"))
  for line in p:lines() do
    out[#out + 1] = line:gsub("^%./", "")
  end
  p:close()
  table.sort(out)
  return out
end

-- The display width of a UTF-8 line: code points U+1100..U+115F, U+2E80..U+A4CF,
-- U+AC00..U+D7A3, U+F900..U+FAFF, U+FE30..U+FE4F, U+FF00..U+FF60, U+FFE0..U+FFE6 and
-- U+20000.. are wide (2 columns), every other code point 1.
local function width(s)
  local w = 0
  for ch in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
    local b1, b2, b3, b4 = ch:byte(1, -1)
    local cp = b1
    if b1 >= 240 then
      cp = (b1 - 240) * 262144 + (b2 - 128) * 4096 + (b3 - 128) * 64 + (b4 - 128)
    elseif b1 >= 224 then
      cp = (b1 - 224) * 4096 + (b2 - 128) * 64 + (b3 - 128)
    elseif b1 >= 192 then
      cp = (b1 - 192) * 64 + (b2 - 128)
    end
    local wide = (cp >= 0x1100 and cp <= 0x115F)
      or (cp >= 0x2E80 and cp <= 0xA4CF)
      or (cp >= 0xAC00 and cp <= 0xD7A3)
      or (cp >= 0xF900 and cp <= 0xFAFF)
      or (cp >= 0xFE30 and cp <= 0xFE4F)
      or (cp >= 0xFF00 and cp <= 0xFF60)
      or (cp >= 0xFFE0 and cp <= 0xFFE6)
      or cp >= 0x20000
    w = w + (wide and 2 or 1)
  end
  return w
end

describe("markdown line width", function()
  it("counts display columns", function()
    assert.are.equal(3, width("abc"))
    assert.are.equal(4, width("中文"))
    assert.are.equal(5, width("┌──►┐"))
  end)

  for _, path in ipairs(files()) do
    it(path, function()
      local long = {}
      local n = 0
      for line in io.lines(path) do
        n = n + 1
        if not line:match("^%s*|") and width(line) > LIMIT then
          long[#long + 1] = ("%s:%d: %d columns"):format(path, n, width(line))
        end
      end
      assert.are.same({}, long)
    end)
  end
end)
