-- COLLECT(X) (the standard's S271, 9075-2 10.9): a multiset of the values, NULLs among them; NULL
-- with no rows. array_agg's array as a multiset.
local T = require("flatql.types")
local array_agg = require("flatql.aggregates.array_agg")

return {
  affinity = "multiset",
  collects = true,
  nargs = 1,
  init = array_agg.init,
  step = array_agg.step,
  inverse = array_agg.inverse,
  final = function(ctx, st)
    ctx.mt = T.MULTISET_MT
    return array_agg.final(ctx, st)
  end,
}
