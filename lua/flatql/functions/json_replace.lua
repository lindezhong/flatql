-- json_replace(J, PATH, VALUE, ...) (jsonReplaceFunc): VALUE at each PATH that is there.
local json = require("flatql.json")

return {
  nargs = -1,
  min_nargs = 1,
  deterministic = true,
  affinity = "json",
  fn = function(_, j, ...)
    return json.edit("replace", "repl", j, ...)
  end,
}
