-- json_group_object(LABEL, VALUE) (json.c jsonObjectStep): a JSON object of the pairs,
-- rows with a NULL label left out; {} with no rows.
local T = require("flatql.types")
local json = require("flatql.json")

return {
  affinity = "json",
  nargs = 2,
  init = function()
    return { n = 0, lo = 1 }
  end,
  step = function(_, st, label, value)
    if label ~= T.NULL then
      st.n = st.n + 1
      st[st.n] = json.quote(T.totext(label) --[[@as string]]) .. ":" .. json.value_text(value)
    end
    return st
  end,
  -- The first pair leaving a window's frame (json.c jsonGroupInverse); a row with a NULL
  -- label, never stepped, takes nothing out.
  inverse = function(_, st, label)
    if label ~= T.NULL then
      st[st.lo] = nil
      st.lo = st.lo + 1
    end
    return st
  end,
  final = function(_, st)
    return T.json("{" .. table.concat(st, ",", st.lo, st.n) .. "}")
  end,
}
