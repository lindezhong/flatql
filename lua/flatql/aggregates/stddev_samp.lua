-- stddev_samp(X) (9075-2 10.9): the standard deviation of a sample, the square root of
-- var_samp(X), a decimal with its digits (numeric.c). NULL with fewer than two values.
local acc = require("flatql.aggregates.var_pop").acc

return {
  nargs = 1,
  no_distinct = true,
  init = acc.init,
  step = function(_, st, x)
    return acc.step(st, "stddev_samp", x)
  end,
  inverse = function(_, st, x)
    return acc.inverse(st, x)
  end,
  final = function(_, st)
    return acc.final(st, 1, true)
  end,
}
