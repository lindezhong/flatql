-- json_remove(J, PATH, ...) (jsonRemoveFunc): J without the elements at the paths.
local json = require("flatql.json")

return {
  nargs = -1,
  min_nargs = 1,
  deterministic = true,
  affinity = "json",
  fn = function(_, j, ...)
    return json.remove(j, ...)
  end,
}
