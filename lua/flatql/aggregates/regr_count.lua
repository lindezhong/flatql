-- regr_count(Y, X) (9075-2 10.9): the number of rows where neither is NULL; 0 with none.
local acc = require("flatql.aggregates.covar_pop").acc

return {
  nargs = 2,
  no_distinct = true,
  init = acc.init,
  step = function(_, st, y, x)
    return acc.step(st, "regr_count", y, x)
  end,
  final = function(_, st)
    return st.n
  end,
}
