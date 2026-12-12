-- group_concat(X [, Y]) (func.c groupConcatStep): the non-NULL values of X as text, joined
-- by Y (',' without Y; nothing when Y is NULL), each separator from the row it precedes.
-- NULL with no values. string_agg(X, Y) is the same with Y required. The state: the pieces
-- st[lo..n], values and the separators before them.
local T = require("flatql.types")

local NULL = T.NULL

---@return string
local function text(v)
  return T.is_blob(v) and v.s or T.totext(v) --[[@as string]]
end

return {
  nargs = { 1, 2 },
  init = function()
    return { n = 0, lo = 1 }
  end,
  step = function(_, st, x, ...)
    if x == NULL then
      return st
    end
    if st.n >= st.lo then
      local sep = ","
      if select("#", ...) > 0 then
        local y = ...
        sep = y == NULL and "" or text(y)
      end
      st.n = st.n + 1
      st[st.n] = sep
    end
    st.n = st.n + 1
    st[st.n] = text(x)
    return st
  end,
  -- The first value leaving a window's frame, with the separator after it, which was the
  -- second value's (func.c groupConcatInverse).
  inverse = function(_, st, x)
    if x == NULL then
      return st
    end
    st[st.lo] = nil
    st.lo = st.lo + 1
    if st.lo < st.n then
      st[st.lo] = nil
      st.lo = st.lo + 1
    end
    return st
  end,
  final = function(_, st)
    if st.n < st.lo then
      return NULL
    end
    return table.concat(st, "", st.lo, st.n)
  end,
}
