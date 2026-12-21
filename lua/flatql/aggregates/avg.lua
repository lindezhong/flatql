-- avg(X) (func.c avgFinalize): the sum, as sum() computes it, over the number of non-NULL
-- values, a REAL; NULL with no rows. Of intervals, an interval (interval_avg: the sum
-- over the count, as interval / number divides).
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
    elseif st.iv then
      return require("flatql.datetime").scale(st.iv, st.cnt, true)
    end
    return T.real(acc.value(st) / st.cnt)
  end,
}
