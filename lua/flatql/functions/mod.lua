-- mod(X, Y) (func.c math2Func, fmod): the remainder of X / Y with the sign of X, a REAL, but
-- exact with a decimal beside a decimal or an INTEGER, a DECFLOAT with a DECFLOAT; NULL unless
-- both are numbers, an error for Y = 0.
local T = require("flatql.types")
local m = require("flatql.mathfn")
local real = m.binary(m.mod)

return {
  nargs = 2,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(ctx, x, y)
    local dx, dy = T.is_decimal(x), T.is_decimal(y)
    if T.is_decfloat(x) or T.is_decfloat(y) then
      local other = T.is_decfloat(x) and y or x
      return (T.is_decfloat(other) or m.number(other)) and T.arith("%", x, y) or T.NULL
    elseif dx and (dy or type(y) == "number") or dy and type(x) == "number" then
      return T.arith("%", x, y)
    end
    return real(ctx, x, y)
  end,
}
