-- concat(X, ...) (func.c concatFunc): the text of the arguments that are not NULL, joined;
-- one argument at least.
local T = require("flatql.types")

return {
  nargs = -1,
  min_nargs = 1,
  deterministic = true,
  fn = function(_, ...)
    local out = {}
    for i = 1, select("#", ...) do
      local v = select(i, ...)
      if v ~= T.NULL then
        out[#out + 1] = T.totext(v)
      end
    end
    return table.concat(out)
  end,
}
