-- json_set(J, PATH, VALUE, ...) (jsonSetFunc): VALUE at each PATH, there or not.
local json = require("flatql.json")

return {
  nargs = -1,
  min_nargs = 1,
  deterministic = true,
  affinity = "json",
  fn = function(_, j, ...)
    return json.edit("set", "set", j, ...)
  end,
}
