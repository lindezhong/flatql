-- regr_sxx(Y, X) (9075-2 10.9): the sum of the Xs' squared differences from their mean, of the
-- rows where neither is NULL: covar_pop.lua's rules. NULL with no such row.
local acc = require("flatql.aggregates.covar_pop").acc

local function value(st)
  return st.sxx
end

return {
  nargs = 2,
  no_distinct = true,
  init = acc.init,
  step = function(_, st, y, x)
    return acc.step(st, "regr_sxx", y, x)
  end,
  final = function(_, st)
    return acc.final(st, 1, value)
  end,
}
