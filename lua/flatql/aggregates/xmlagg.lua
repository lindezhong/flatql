-- XMLAGG(X [ORDER BY ...] [RETURNING ...]) (the standard's X034, X035; 9075-14 11.2): the XML
-- values one after the other; NULLs are left out, NULL when there is nothing else.
local E = require("flatql.error")
local T = require("flatql.types")

return {
  affinity = "xml",
  takes_xml = true,
  no_distinct = true,
  nargs = 1,
  init = function()
    return { n = 0, lo = 1 }
  end,
  step = function(_, st, v)
    if v ~= T.NULL and not T.is_xml(v) then
      E.raise("ERROR", "function xmlagg(%s) does not exist", T.type_name(v))
    end
    st.n = st.n + 1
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
    return require("flatql.sqlxml").concat(st, st.lo, st.n, (ctx.opts or {}).sequence)
  end,
}
