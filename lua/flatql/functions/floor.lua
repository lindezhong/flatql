-- floor(X) (func.c ceilingFunc): the largest integer not above X; an INTEGER stays as it
-- is, a decimal or a DECFLOAT gives one without a fraction, a REAL a REAL; NULL unless X is a
-- number.
local m = require("flatql.mathfn")
local F = require("flatql.decfloat")
local N = require("flatql.numeric")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.rounding(m.floor, N.floor, F.floor),
}
