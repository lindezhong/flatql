-- percentile_disc(Y, P), the standard's percentile_disc(P) WITHIN GROUP (ORDER BY Y): the
-- first of the non-NULL Ys in order at or past the fraction P (0 to 1) of them, as a REAL.
-- SQLite's (SQLITE_ENABLE_PERCENTILE) takes the one before when P is between two.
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
  final = function(ctx, st)
    return acc.final(ctx, st, true)
  end,
}
