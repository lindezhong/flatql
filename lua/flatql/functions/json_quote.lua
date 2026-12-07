-- json_quote(X) (jsonQuoteFunc): X as a JSON value: text as a string, numbers, NULL null,
-- JSON as itself.
local T = require("flatql.types")
local json = require("flatql.json")

return {
  nargs = 1,
  deterministic = true,
  affinity = "json",
  fn = function(_, x)
    return T.json(json.value_text(x))
  end,
}
