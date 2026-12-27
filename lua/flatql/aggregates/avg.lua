-- avg(X) (func.c avgFinalize): the sum, as sum() computes it, over the number of non-NULL
-- values: a decimal of PostgreSQL's digits for INTEGERs and decimals (9075-2 10.9: AVG of an
-- exact number is exact), a REAL with a REAL among them, a DECFLOAT(34) with a
-- DECFLOAT; NULL with no rows. Of intervals, an interval (interval_avg: the sum over the count,
-- as interval / number divides).
local T = require("flatql.types")
local N = require("flatql.numeric")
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
    local average = acc.decfloat(st, st.cnt)
    local sum = acc.exact(st)
    if average then
      return average
    elseif sum then
      return N.div(sum, st.cnt)
    end
    return acc.real(acc.value(st) / st.cnt)
  end,
}
