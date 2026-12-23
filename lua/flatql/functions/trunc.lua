-- trunc(X) (func.c ceilingFunc): X without its fraction, toward zero; an INTEGER stays as
-- it is, a decimal or a DECFLOAT gives one without a fraction, a REAL a REAL; NULL unless X is a
-- number.
local m = require("flatql.mathfn")
local F = require("flatql.decfloat")
local N = require("flatql.numeric")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.rounding(m.trunc, N.trunc, F.trunc),
}
