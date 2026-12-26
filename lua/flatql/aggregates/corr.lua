-- corr(Y, X) (9075-2 10.9): the correlation coefficient, from -1 to 1, of the rows where neither
-- is NULL: covar_pop.lua's rules. NULL with no such row, or when all Xs or all Ys are equal.
local sqrt = math.sqrt
local acc = require("flatql.aggregates.covar_pop").acc

local function value(st)
  local x, y = st.sxx, st.syy
  if x == 0 or y == 0 then
    return nil
  end
  local product = x * y
  local under = (product == 0 or product == math.huge) and sqrt(x) * sqrt(y) or sqrt(product)
  local r = st.sxy / under
  return r < -1 and -1.0 or r > 1 and 1.0 or r
end

return {
  nargs = 2,
  no_distinct = true,
  init = acc.init,
  step = function(_, st, y, x)
    return acc.step(st, "corr", y, x)
  end,
  final = function(_, st)
    return acc.final(st, 1, value)
  end,
}
