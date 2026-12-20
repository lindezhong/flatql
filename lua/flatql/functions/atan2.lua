-- atan2(Y, X) (func.c math2Func): the angle of the point (X, Y), a REAL; NULL unless both
-- are numbers.
local m = require("flatql.mathfn")

return {
  nargs = 2,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.binary(m.atan2),
}
