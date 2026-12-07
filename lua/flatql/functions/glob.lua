-- glob(X, Y) (func.c likeFunc with globInfo): Y GLOB X, as the operator.
local T = require("flatql.types")
local pattern = require("flatql.pattern")

return {
  nargs = 2,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, pat, s)
    return pattern.glob(T.totext(pat) --[[@as string]], T.totext(s) --[[@as string]]) and 1 or 0
  end,
}
