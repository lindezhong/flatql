-- json_array(X, ...): a JSON array of the arguments (text as strings, JSON as itself), NULL
-- left out as the standard's JSON_ARRAY does (SQLite's puts null). With its clauses:
-- sqljson.lua.
local T = require("flatql.types")
local json = require("flatql.json")

return {
  nargs = -1,
  deterministic = true,
  affinity = "json",
  fn = function(_, ...)
    local out = {}
    for i = 1, select("#", ...) do
      local v = (select(i, ...))
      if v ~= T.NULL then
        out[#out + 1] = json.value_text(v)
      end
    end
    return T.json("[" .. table.concat(out, ",") .. "]")
  end,
}
