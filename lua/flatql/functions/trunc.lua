-- trunc(X) (func.c ceilingFunc): X without its fraction, toward zero; an INTEGER stays as
-- it is, a decimal gives one without a fraction, a REAL a REAL; NULL unless X is a number.
local m = require("flatql.mathfn")
local N = require("flatql.numeric")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.rounding(m.trunc, N.trunc),
}
