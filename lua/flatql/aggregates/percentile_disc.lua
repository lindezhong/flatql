-- percentile_disc(Y, P) (func.c, SQLITE_ENABLE_PERCENTILE): the Y at the fraction P (0 to
-- 1) of the non-NULL Ys in order, the lower one between two: always one of the Ys, as a
-- REAL; the standard's percentile_disc(P) WITHIN GROUP (ORDER BY Y).
local acc = require("flatql.aggregates.percentile").acc

return {
  nargs = 2,
  init = acc.init,
  step = function(_, st, y, p)
    return acc.step(st, "percentile_disc", y, p, 1)
  end,
  inverse = function(_, st, y)
    return acc.inverse(st, y)
  end,
  final = function(_, st)
    return acc.final(st, true)
  end,
}
