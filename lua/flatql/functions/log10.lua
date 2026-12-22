-- log10(X) (func.c logFunc): the logarithm of X base 10, a REAL; NULL unless X is a
-- number, an error unless it is above 0.
local m = require("flatql.mathfn")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.logarithm(m.log10),
}
