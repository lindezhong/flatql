-- regr_r2(Y, X) (9075-2 10.9): the square of the correlation coefficient, of the rows where
-- neither is NULL: covar_pop.lua's rules. NULL with no such row, or when all Xs are equal; 1 when
-- all Ys are.
local sqrt = math.sqrt
local acc = require("flatql.aggregates.covar_pop").acc

local function value(st)
  local x, y, xy = st.sxx, st.syy, st.sxy
  if x == 0 then
    return nil
  elseif y == 0 then
    return 1.0
  end
  local over, under = xy * xy, x * y
  local r = over / under
  if over == 0 or over == math.huge or under == 0 or under == math.huge then
    r = (xy / (sqrt(x) * sqrt(y))) ^ 2
  end
  return r > 1 and 1.0 or r
end

return {
  nargs = 2,
  no_distinct = true,
  init = acc.init,
  step = function(_, st, y, x)
    return acc.step(st, "regr_r2", y, x)
  end,
  final = function(_, st)
    return acc.final(st, 1, value)
  end,
}
