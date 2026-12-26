-- covar_samp(Y, X) (9075-2 10.9): the covariance of a sample, over N - 1, of the rows where
-- neither is NULL: covar_pop.lua's rules. NULL with fewer than two such rows.
local acc = require("flatql.aggregates.covar_pop").acc

local function value(st)
  return st.sxy / (st.n - 1)
end

return {
  nargs = 2,
  no_distinct = true,
  init = acc.init,
  step = function(_, st, y, x)
    return acc.step(st, "covar_samp", y, x)
  end,
  final = function(_, st)
    return acc.final(st, 2, value)
  end,
}
