-- log2(X) (func.c logFunc): the logarithm of X base 2, a REAL; NULL unless X is a number,
-- an error unless it is above 0 (mathfn.lua: C's log2 on Lua 5.2+, else computed).
local m = require("flatql.mathfn")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.logarithm(m.log2),
}
