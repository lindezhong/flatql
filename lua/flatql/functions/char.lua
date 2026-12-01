-- char(X1, X2, ...) (func.c charFunc): the text of these code points; NULL is 0, a value
-- outside 0..0x10FFFF is U+FFFD.
local T = require("flatql.types")
local U8 = require("flatql.utf8util")

return {
  nargs = -1,
  deterministic = true,
  fn = function(_, ...)
    local out = {}
    for i = 1, select("#", ...) do
      out[i] = U8.encode(T.intvalue((select(i, ...))))
    end
    return table.concat(out)
  end,
}
