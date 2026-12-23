-- trim_array(a, n) (the standard's S404, 9075-2 6.37): an array without its last n elements.
local T = require("flatql.types")

return {
  nargs = 2,
  deterministic = true,
  returns_null_on_null = true,
  affinity = "array",
  fn = function(_, a, n)
    local E = require("flatql.error")
    local k = T.coerce(n, "INTEGER") --[[@as integer?]]
    if not T.is_array(a) or not k then
      E.raise("ERROR", "function trim_array(%s, %s) does not exist", T.type_name(a), T.type_name(n))
    end
    ---@cast k integer
    return require("flatql.array").trim(a, k)
  end,
}
