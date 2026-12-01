-- max(X) (func.c minmaxStep): the greatest non-NULL value, as it is (a BOOLEAN stays one,
-- design 13.10); NULL with none. Its row is the one bare columns are read from (select.c).
local T = require("flatql.types")

local NULL = T.NULL

return {
  nargs = 1,
  init = function()
    return { best = NULL }
  end,
  step = function(ctx, st, x)
    if x == NULL then
      return st, false
    end
    if st.best == NULL or T.compare(st.best, x, ctx.collate) < 0 then
      st.best = x
      return st, true
    end
    return st, false
  end,
  final = function(_, st)
    return st.best
  end,
}
