-- pow(X, Y), power(X, Y) (func.c math2Func): X to the power Y, a REAL; NULL unless both
-- are numbers, or for a NaN (pow(-8, 0.5)).
local m = require("flatql.mathfn")

return {
  nargs = 2,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.binary(m.pow),
}
