-- json_array(X, ...) (jsonArrayFunc): a JSON array of the arguments (text as strings,
-- JSON as itself).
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
