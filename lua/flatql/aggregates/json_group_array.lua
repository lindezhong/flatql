-- json_group_array(X) (json.c jsonArrayStep): a JSON array of the values of X, NULL as
-- null; [] with no rows.
local T = require("flatql.types")
local json = require("flatql.json")

return {
  affinity = "json",
  nargs = 1,
  init = function()
    return { n = 0 }
  end,
  step = function(_, st, x)
    st.n = st.n + 1
    st[st.n] = json.value_text(x)
    return st
  end,
  final = function(_, st)
    return T.json("[" .. table.concat(st, ",", 1, st.n) .. "]")
  end,
}
