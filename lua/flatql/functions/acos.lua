-- acos(X) (func.c math1Func): C's acos of X, a REAL; NULL unless X is a number,
-- an error outside its domain.
local m = require("flatql.mathfn")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.unary(math.acos),
}
