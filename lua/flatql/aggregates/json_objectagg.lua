-- JSON_OBJECTAGG(k VALUE v [NULL | ABSENT ON NULL] [WITH | WITHOUT UNIQUE KEYS]) (the
-- standard's T812): a JSON object of the pairs, NULL with no rows (json.c
-- json_object_agg_transfn_worker). Its clauses are in ctx.opts (sqljson.lua).
local T = require("flatql.types")
local json = require("flatql.json")
local sqljson = require("flatql.sqljson")

return {
  affinity = "json",
  nargs = 2,
  init = function()
    return { n = 0, lo = 1, keys = {} }
  end,
  step = function(ctx, st, k, v)
    local o = ctx.opts or {}
    local key = sqljson.key_text(k)
    st.n = st.n + 1
    st.keys[st.n] = key
    -- false: left out, its key among the unique ones still
    st[st.n] = not (o.absent and v == T.NULL)
      and json.quote(key) .. ":" .. sqljson.value_text(v, o.fmt and o.fmt[2])
    return st
  end,
  inverse = function(_, st)
    st[st.lo], st.keys[st.lo] = nil, nil
    st.lo = st.lo + 1
    return st
  end,
  final = function(ctx, st)
    if st.n < st.lo then
      return T.NULL
    end
    local out, seen = {}, ctx.opts and ctx.opts.unique and {}
    for i = st.lo, st.n do
      if seen then
        local key = st.keys[i]
        if seen[key] then
          sqljson.duplicate(key)
        end
        seen[key] = true
      end
      if st[i] then
        out[#out + 1] = st[i]
      end
    end
    return T.json("{" .. table.concat(out, ",") .. "}")
  end,
}
