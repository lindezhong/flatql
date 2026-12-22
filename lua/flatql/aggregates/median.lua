-- median(Y) (func.c percentStep, SQLITE_ENABLE_PERCENTILE): percentile(Y, 50), the middle
-- non-NULL Y, or the mean of the middle two, a REAL; NULL with no values.
local acc = require("flatql.aggregates.percentile").acc

return {
  nargs = 1,
  init = acc.init,
  step = function(_, st, y)
    return acc.step(st, "median", y, 0.5, nil)
  end,
  inverse = function(_, st, y)
    return acc.inverse(st, y)
  end,
  final = function(ctx, st)
    return acc.final(ctx, st, false)
  end,
}
