-- radians(X) (func.c degToRad): X degrees in radians, X * (pi / 180), a REAL.
local m = require("flatql.mathfn")

local K = math.pi / 180

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = m.unary(function(x)
    return x * K
  end),
}
