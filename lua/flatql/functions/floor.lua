-- floor(X) (func.c ceilingFunc): the largest integer not above X; an INTEGER stays as it
-- is, a REAL gives a REAL; NULL unless X is a number.
local m = require("flatql.mathfn")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.rounding(m.floor),
}
