-- mod(X, Y) (func.c math2Func, fmod): the remainder of X / Y with the sign of X, a REAL;
-- NULL unless both are numbers, an error for Y = 0.
local m = require("flatql.mathfn")

return {
  nargs = 2,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.binary(m.mod),
}
