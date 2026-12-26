-- regr_sxy(Y, X) (9075-2 10.9): the sum of the products of the Xs' and the Ys' differences from
-- their means, of the rows where neither is NULL: covar_pop.lua's rules. NULL with no such row.
local acc = require("flatql.aggregates.covar_pop").acc

local function value(st)
  return st.sxy
end

return {
  nargs = 2,
  no_distinct = true,
  init = acc.init,
  step = function(_, st, y, x)
    return acc.step(st, "regr_sxy", y, x)
  end,
  final = function(_, st)
    return acc.final(st, 1, value)
  end,
}
