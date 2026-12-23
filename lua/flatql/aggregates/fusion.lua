-- FUSION(M) (the standard's S275, 9075-2 10.9): the elements of all the multisets, each as often as
-- it is in them together; the NULLs among the multisets are left out, NULL when there is no other.
local T = require("flatql.types")

return {
  affinity = "multiset",
  of_multisets = true,
  nargs = 1,
  init = function()
    return { n = 0, lo = 1, multisets = 0 }
  end,
  step = function(ctx, st, m)
    if m ~= T.NULL then
      ctx.check(m)
      st.multisets, st.t = st.multisets + 1, st.t or m.t
      for i = 1, m.n do
        st[st.n + i] = m[i]
      end
      st.n = st.n + m.n
    end
    return st
  end,
  -- The first multiset leaving a window's frame.
  inverse = function(_, st, m)
    if m ~= T.NULL then
      st.multisets = st.multisets - 1
      for i = st.lo, st.lo + m.n - 1 do
        st[i] = nil
      end
      st.lo = st.lo + m.n
    end
    return st
  end,
  final = function(ctx, st)
    if st.multisets < 1 then
      return T.NULL
    end
    local out, n = {}, st.n - st.lo + 1
    for i = 1, n do
      out[i] = st[st.lo + i - 1]
    end
    return require("flatql.array").new(out, n, ctx.of or st.t, T.MULTISET_MT)
  end,
}
