-- concat_ws(SEP, X, ...) (func.c concatwsFunc): the text of the arguments that are not NULL,
-- joined by SEP; NULL when SEP is NULL.
local T = require("flatql.types")

return {
  nargs = -1,
  min_nargs = 2,
  deterministic = true,
  fn = function(_, sep, ...)
    if sep == T.NULL then
      return T.NULL
    end
    local out = {}
    for i = 1, select("#", ...) do
      local v = select(i, ...)
      if v ~= T.NULL then
        out[#out + 1] = T.totext(v)
      end
    end
    return table.concat(out, T.totext(sep) --[[@as string]])
  end,
}
