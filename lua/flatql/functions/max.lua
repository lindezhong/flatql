-- max(X, Y, ...) (func.c minmaxFunc): the greatest argument, NULL if any is NULL; with one
-- argument, max is the aggregate. Compared with the collation of the arguments.
local T = require("flatql.types")

return {
  nargs = -1,
  min_nargs = 2,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(ctx, ...)
    local best = ...
    for i = 2, select("#", ...) do
      local v = select(i, ...)
      local a, b = T.alike(best, v)
      if T.is_multiset(a) then
        T.no_multiset("max()")
      end
      if T.compare(a, b, ctx.collate) < 0 then
        best = v
      end
    end
    return best
  end,
}
