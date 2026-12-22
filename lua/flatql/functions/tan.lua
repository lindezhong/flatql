-- tan(X) (func.c math1Func): C's tan of X, a REAL; NULL unless X is a number,
-- an error for an infinite one.
local m = require("flatql.mathfn")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.unary(math.tan),
}
