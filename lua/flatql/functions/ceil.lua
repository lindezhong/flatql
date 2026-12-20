-- ceil(X), ceiling(X) (func.c ceilingFunc): the smallest integer not below X; an INTEGER
-- stays as it is, a REAL gives a REAL (ceil(1.2) is 2.0); NULL unless X is a number.
local m = require("flatql.mathfn")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.rounding(m.ceil),
}
