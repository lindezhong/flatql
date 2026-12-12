-- avg(X) (func.c avgFinalize): the sum, as sum() computes it, over the number of non-NULL
-- values, a REAL; NULL with no rows.
local T = require("flatql.types")
local acc = require("flatql.aggregates.sum").acc

return {
  nargs = 1,
  init = acc.init,
  step = function(_, st, x)
    return acc.step(st, x)
  end,
  inverse = function(_, st, x)
    return acc.inverse(st, x)
  end,
  final = function(_, st)
    if st.cnt == 0 then
      return T.NULL
    end
    return T.real(acc.value(st) / st.cnt)
  end,
}
