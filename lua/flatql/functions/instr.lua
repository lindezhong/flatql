-- instr(X, Y) (func.c instrFunc): the position of the first Y in X, from 1, in characters
-- (in bytes when both are blobs); 0 when there is none, 1 when Y is empty.
local T = require("flatql.types")

local byte, find = string.byte, string.find

return {
  nargs = 2,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x, y)
    local text = not (T.is_blob(x) and T.is_blob(y))
    local hay = T.is_blob(x) and x.s or T.totext(x) --[[@as string]]
    local needle = T.is_blob(y) and y.s or T.totext(y) --[[@as string]]
    if needle == "" then
      return 1
    end
    -- Positions advance a character at a time (a byte, then its continuation bytes).
    local i, n = 1, 1
    while true do
      local p = find(hay, needle, i, true)
      if not p then
        return 0
      end
      while i < p do
        i, n = i + 1, n + 1
        while text do
          local b = byte(hay, i)
          if not b or b < 0x80 or b > 0xBF then
            break
          end
          i = i + 1
        end
      end
      if i == p then
        return n
      end
    end
  end,
}
