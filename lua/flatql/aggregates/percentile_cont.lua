-- percentile_cont(Y, P) (func.c, SQLITE_ENABLE_PERCENTILE): percentile(Y, P * 100), P a
-- fraction from 0 to 1; the standard's percentile_cont(P) WITHIN GROUP (ORDER BY Y).
local acc = require("flatql.aggregates.percentile").acc

return {
  nargs = 2,
  init = acc.init,
  step = function(_, st, y, p)
    return acc.step(st, "percentile_cont", y, p, 1)
  end,
  inverse = function(_, st, y)
    return acc.inverse(st, y)
  end,
  final = function(ctx, st)
    return acc.final(ctx, st, false)
  end,
}
