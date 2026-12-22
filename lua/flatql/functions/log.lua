-- log(X) (func.c logFunc): log10(X); log(B, X): the logarithm of X base B, ln(X) / ln(B),
-- a REAL. NULL unless the arguments are numbers, an error unless they are above 0 and for
-- B = 1; a base between 0 and 1 and X read as a number only when it is one, as SQLite trunk
-- 3cf93639e3 (the pinned 3.54.1 gives NULL for such a base and reads X by its numeric
-- prefix).
local m = require("flatql.mathfn")

return {
  nargs = { 1, 2 },
  deterministic = true,
  returns_null_on_null = true,
  fn = m.logarithm(m.log10),
}
