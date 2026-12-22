-- mod(X, Y) (func.c math2Func, fmod): the remainder of X / Y with the sign of X, a REAL, but
-- exact with a decimal beside a decimal or an INTEGER; NULL unless both are numbers, an error
-- for Y = 0.
local T = require("flatql.types")
local m = require("flatql.mathfn")
local real = m.binary(m.mod)

return {
  nargs = 2,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(ctx, x, y)
    local dx, dy = T.is_decimal(x), T.is_decimal(y)
    if dx and (dy or type(y) == "number") or dy and type(x) == "number" then
      return T.arith("%", x, y)
    end
    return real(ctx, x, y)
  end,
}
