-- ARRAY_AGG(X [ORDER BY ...]) (the standard's S098, 9075-2 10.9 GR 10): an array of the values,
-- NULLs among them; NULL with no rows. The planner gives the elements' type (ctx.of,
-- ctx.convert).
local T = require("flatql.types")
local arrays = require("flatql.array")

return {
  affinity = "array",
  collects = true,
  nargs = 1,
  init = function()
    return { n = 0, lo = 1 }
  end,
  step = function(ctx, st, v)
    st.n = st.n + 1
    if ctx.convert then
      v = ctx.convert(v)
    end
    st[st.n] = v
    return st
  end,
  -- The first value leaving a window's frame.
  inverse = function(_, st)
    st[st.lo] = nil
    st.lo = st.lo + 1
    return st
  end,
  final = function(ctx, st)
    local n = st.n - st.lo + 1
    if n < 1 then
      return T.NULL
    end
    local out = {}
    for i = 1, n do
      out[i] = st[st.lo + i - 1]
    end
    return arrays.new(out, n, ctx.of or arrays.type_of(out, n), ctx.mt)
  end,
}
