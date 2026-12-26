-- var_samp(X) (9075-2 10.9): the variance of a sample, the squared differences from the mean over
-- N - 1: var_pop.lua's rules. NULL with fewer than two values.
local acc = require("flatql.aggregates.var_pop").acc

return {
  nargs = 1,
  no_distinct = true,
  init = acc.init,
  step = function(_, st, x)
    return acc.step(st, "var_samp", x)
  end,
  inverse = function(_, st, x)
    return acc.inverse(st, x)
  end,
  final = function(_, st)
    return acc.final(st, 1)
  end,
}
