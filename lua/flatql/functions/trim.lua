-- trim(X [, Y]) (func.c trimFunc): X without the characters of Y (a space without Y) at
-- either end; ltrim and rtrim share it (variant). Characters are compared as their UTF-8
-- bytes, Y's read up to a NUL. Of a blob, a blob without the octets of Y (X'00' without Y):
-- the standard's binary trim function; SQLite's is a text without spaces.
local T = require("flatql.types")
local U8 = require("flatql.utf8util")

local byte, find, sub = string.byte, string.find, string.sub

local function trim_blob(s, y, flags)
  local set = "\0"
  if y ~= nil then
    set = T.is_blob(y) and y.s or T.totext(y) --[[@as string]]
  end
  local from, to = 1, #s
  while flags % 2 == 1 and from <= to and find(set, sub(s, from, from), 1, true) do
    from = from + 1
  end
  while flags >= 2 and from <= to and find(set, sub(s, to, to), 1, true) do
    to = to - 1
  end
  return T.blob(sub(s, from, to))
end

-- flags: 1 left, 2 right, 3 both.
local function trim(x, y, flags)
  if T.is_blob(x) then
    return trim_blob(x.s, y, flags)
  end
  local s = T.totext(x) --[[@as string]]
  local set
  if y == nil then
    set = { " " }
  else
    local z = T.is_blob(y) and y.s or T.totext(y) --[[@as string]]
    set = {}
    local i = 1
    while byte(z, i) and byte(z, i) ~= 0 do
      local j = U8.skip(z, i)
      set[#set + 1] = sub(z, i, j - 1)
      i = j
    end
  end
  if #set == 0 then
    return s
  end
  local from, to = 1, #s
  if flags % 2 == 1 then
    while from <= to do
      local hit
      for _, c in ipairs(set) do
        if #c <= to - from + 1 and sub(s, from, from + #c - 1) == c then
          hit = c
          break
        end
      end
      if not hit then
        break
      end
      from = from + #hit
    end
  end
  if flags >= 2 then
    while from <= to do
      local hit
      for _, c in ipairs(set) do
        if #c <= to - from + 1 and sub(s, to - #c + 1, to) == c then
          hit = c
          break
        end
      end
      if not hit then
        break
      end
      to = to - #hit
    end
  end
  return sub(s, from, to)
end

return {
  nargs = { 1, 2 },
  deterministic = true,
  returns_null_on_null = true,
  variant = trim,
  fn = function(_, x, y)
    return trim(x, y, 3)
  end,
}
