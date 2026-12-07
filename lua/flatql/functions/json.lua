-- json(X) (json.c jsonRemoveFunc): X as minified JSON (JSON5 made JSON); "malformed JSON"
-- when it is not JSON.
local json = require("flatql.json")

return {
  nargs = 1,
  deterministic = true,
  affinity = "json",
  fn = function(_, x)
    return json.remove(x)
  end,
}
