-- unistr(X) (func.c unistrFunc, PostgreSQL's UNISTR): X with \XXXX, \uXXXX, \+XXXXXX and
-- \UXXXXXXXX made the code point they name, and \\ a backslash; any other backslash is an
-- error.
local T = require("flatql.types")
local E = require("flatql.error")
local U8 = require("flatql.utf8util")

local function hex(s, i, n)
  local h = s:sub(i, i + n - 1)
  if #h ~= n or h:find("[^%x]") then
    E.raise("ERROR", "invalid Unicode escape")
  end
  return tonumber(h, 16)
end

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x)
    local s = T.totext(x) --[[@as string]]
    local out, i = {}, 1
    while true do
      local b = s:find("\\", i, true)
      if not b then
        out[#out + 1] = s:sub(i)
        break
      end
      out[#out + 1] = s:sub(i, b - 1)
      local c = s:sub(b + 1, b + 1)
      if c == "\\" then
        out[#out + 1], i = "\\", b + 2
      elseif c:find("%x") then
        out[#out + 1], i = U8.encode(hex(s, b + 1, 4)), b + 5
      elseif c == "+" then
        out[#out + 1], i = U8.encode(hex(s, b + 2, 6)), b + 8
      elseif c == "u" then
        out[#out + 1], i = U8.encode(hex(s, b + 2, 4)), b + 6
      elseif c == "U" then
        out[#out + 1], i = U8.encode(hex(s, b + 2, 8)), b + 10
      else
        E.raise("ERROR", "invalid Unicode escape")
      end
    end
    return table.concat(out)
  end,
}
