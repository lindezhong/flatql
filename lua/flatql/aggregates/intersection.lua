-- INTERSECTION(M) (the standard's S275, 9075-2 10.9): each value as often as the multiset with the
-- fewest of it has it; the NULLs among the multisets are left out, NULL when there is no other.
local T = require("flatql.types")

return {
  affinity = "multiset",
  of_multisets = true,
  nargs = 1,
  init = function()
    return { v = T.NULL }
  end,
  step = function(ctx, st, m)
    if m ~= T.NULL then
      ctx.check(m)
      st.v = st.v == T.NULL and m or require("flatql.multiset").intersect(st.v, m, false)
    end
    return st
  end,
  final = function(_, st)
    return st.v
  end,
}
