-- sqrt(X) (func.c math1Func): C's sqrt of X, a REAL; NULL unless X is a number, an
-- error for X below 0.
local m = require("flatql.mathfn")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.unary(m.sqrt),
}
