-- json_object(LABEL, VALUE, ...) (jsonObjectFunc): a JSON object of the pairs; labels must
-- be TEXT.
local E = require("flatql.error")
local T = require("flatql.types")
local json = require("flatql.json")

return {
  nargs = -1,
  deterministic = true,
  affinity = "json",
  fn = function(_, ...)
    local n = select("#", ...)
    if n % 2 == 1 then
      E.raise("ERROR", "json_object() requires an even number of arguments")
    end
    local args = { ... }
    local out = {}
    for i = 1, n, 2 do
      if T.typeof(args[i]) ~= "text" then
        E.raise("ERROR", "json_object() labels must be TEXT")
      end
      out[#out + 1] = json.quote(args[i]) .. ":" .. json.value_text(args[i + 1])
    end
    return T.json("{" .. table.concat(out, ",") .. "}")
  end,
}
