-- ceil(X), ceiling(X) (func.c ceilingFunc): the smallest integer not below X; an INTEGER
-- stays as it is, a decimal or a DECFLOAT gives one without a fraction (ceil(1.2) is 2), a REAL a
-- REAL (ceil(1.2e0) is 2.0); NULL unless X is a number.
local m = require("flatql.mathfn")
local F = require("flatql.decfloat")
local N = require("flatql.numeric")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.rounding(m.ceil, N.ceil, F.ceil),
}
