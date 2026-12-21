-- any_value(X) (the standard's T626; PostgreSQL's): one of the non-NULL Xs (the first),
-- NULL with none.
local T = require("flatql.types")

return {
  nargs = 1,
  init = function()
    return { v = T.NULL }
  end,
  step = function(_, st, x)
    if st.v == T.NULL then
      st.v = x
    end
    return st
  end,
  final = function(_, st)
    return st.v
  end,
}
