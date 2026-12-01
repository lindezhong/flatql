-- substr(X, Y [, Z]) (func.c substrFunc): Z characters of X from the Y-th (from 1; a
-- negative Y counts from the end, a negative Z takes the characters before Y). Bytes for a
-- blob; text stops at a NUL.
local T = require("flatql.types")
local U8 = require("flatql.utf8util")

local byte, sub = string.byte, string.sub
local huge = math.huge

-- The index n characters after byte i (SQLite's loop, tag-20260418-01): ASCII is one
-- byte, a NUL ends the text, any other byte takes its continuation bytes.
local function skip(s, i, n)
  while n > 0 do
    local b = byte(s, i)
    if not b or b == 0 then
      break
    end
    i = i + 1
    if b >= 0x80 then
      while true do
        local c = byte(s, i)
        if not c or c < 0x80 or c > 0xBF then
          break
        end
        i = i + 1
      end
    end
    n = n - 1
  end
  return i
end

return {
  nargs = { 2, 3 },
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x, y, z)
    local blob = T.is_blob(x)
    local s = blob and x.s or T.totext(x) --[[@as string]]
    local p1 = T.intvalue(y)
    local len = 0
    if blob then
      len = #s
    elseif p1 < 0 then
      len = U8.length(s)
    end
    local p2 = z == nil and huge or T.intvalue(z)
    if p1 < 0 then
      p1 = p1 + len
      if p1 < 0 then
        if p2 < 0 then
          p2 = 0
        elseif z ~= nil then
          p2 = p2 + p1
        end
        p1 = 0
      end
    elseif p1 > 0 then
      p1 = p1 - 1
    elseif p2 > 0 then
      p2 = p2 - 1
    end
    if p2 < 0 then
      if p2 < -p1 then
        p2 = p1
      else
        p2 = -p2
      end
      p1 = p1 - p2
    end
    if blob then
      if p1 >= len then
        return T.blob("")
      end
      if p2 > len - p1 then
        p2 = len - p1
      end
      return T.blob(sub(s, p1 + 1, p1 + p2))
    end
    local from = skip(s, 1, p1)
    return sub(s, from, skip(s, from, p2) - 1)
  end,
}
