-- JSON_ARRAYAGG(v [ORDER BY ...] [NULL | ABSENT ON NULL]) (the standard's T813): a JSON array
-- of the values, those that are NULL left out unless NULL ON NULL; NULL with no rows (json.c
-- json_agg_transfn_worker). Its clauses are in ctx.opts (sqljson.lua).
local T = require("flatql.types")
local sqljson = require("flatql.sqljson")

return {
  affinity = "json",
  nargs = 1,
  init = function()
    return { n = 0, lo = 1 }
  end,
  step = function(ctx, st, v)
    local o = ctx.opts or { absent = true }
    st.n = st.n + 1
    st[st.n] = not (o.absent and v == T.NULL) and sqljson.value_text(v, o.fmt and o.fmt[1])
    return st
  end,
  inverse = function(_, st)
    st[st.lo] = nil
    st.lo = st.lo + 1
    return st
  end,
  final = function(_, st)
    if st.n < st.lo then
      return T.NULL
    end
    local out = {}
    for i = st.lo, st.n do
      if st[i] then
        out[#out + 1] = st[i]
      end
    end
    return T.json("[" .. table.concat(out, ",") .. "]")
  end,
}
