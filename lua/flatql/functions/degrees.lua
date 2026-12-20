-- degrees(X) (func.c radToDeg): X radians in degrees, X * (180 / pi), a REAL.
local m = require("flatql.mathfn")

local K = 180 / math.pi

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.unary(function(x)
    return x * K
  end),
}
