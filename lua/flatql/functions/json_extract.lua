-- json_extract(J, PATH, ...) (jsonExtractFunc): the value at PATH (an array or object as
-- JSON, others as SQL values); with several paths a JSON array of the values.
local T = require("flatql.types")
local json = require("flatql.json")

return {
  nargs = -1,
  deterministic = true,
  fn = function(_, j, ...)
    if j == nil then
      return T.NULL
    end
    return json.extract(j, ...)
  end,
}
