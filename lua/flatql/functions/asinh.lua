-- asinh(X) (func.c math1Func): the asinh of X, a REAL; NULL unless X is a number, or for a NaN
-- (mathfn.lua: C's where Lua has it, else computed).
local m = require("flatql.mathfn")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.unary(m.asinh),
}
