-- atan(X) (func.c math1Func): C's atan of X, a REAL; NULL unless X is a number, or for a NaN.
local m = require("flatql.mathfn")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.unary(math.atan),
}
