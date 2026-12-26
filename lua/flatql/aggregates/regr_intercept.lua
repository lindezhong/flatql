-- regr_intercept(Y, X) (9075-2 10.9): where the least-squares line through the points meets the Y
-- axis, of the rows where neither is NULL: covar_pop.lua's rules. NULL with no such row, or when
-- all Xs are equal.
local acc = require("flatql.aggregates.covar_pop").acc

local function value(st)
  if st.sxx == 0 then
    return nil
  end
  local d = st.sx * st.sxy / st.sxx
  if d == 0 or d == math.huge or d == -math.huge then -- the product left the doubles' range
    d = st.sx * (st.sxy / st.sxx)
  end
  return (st.sy - d) / st.n
end

return {
  nargs = 2,
  no_distinct = true,
  init = acc.init,
  step = function(_, st, y, x)
    return acc.step(st, "regr_intercept", y, x)
  end,
  final = function(_, st)
    return acc.final(st, 1, value)
  end,
}
