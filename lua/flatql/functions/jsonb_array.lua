-- jsonb_array(X, ...) (json.c jsonArrayFunc): SQLite's json_array, NULL as null, giving JSON
-- where SQLite gives a JSONB blob (flatql has no JSONB).
local T = require("flatql.types")
local json = require("flatql.json")

return {
  nargs = -1,
  deterministic = true,
  affinity = "json",
  fn = function(_, ...)
    local out = {}
    for i = 1, select("#", ...) do
      out[i] = json.value_text((select(i, ...)))
    end
    return T.json("[" .. table.concat(out, ",") .. "]")
  end,
}
