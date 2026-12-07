-- json_insert(J, PATH, VALUE, ...) (jsonSetFunc): VALUE at each PATH that is not there yet.
local json = require("flatql.json")

return {
  nargs = -1,
  min_nargs = 1,
  deterministic = true,
  affinity = "json",
  fn = function(_, j, ...)
    return json.edit("insert", "ins", j, ...)
  end,
}
