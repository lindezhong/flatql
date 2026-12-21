-- total(X) (func.c totalFinalize): the sum as a REAL, 0.0 with no rows.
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
    if st.iv then
      require("flatql.error").raise("ERROR", "function total(interval) does not exist")
    end
    return T.real(acc.value(st))
  end,
}
