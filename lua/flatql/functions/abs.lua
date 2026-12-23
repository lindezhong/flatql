-- abs(X) (func.c absFunc): an INTEGER (or BOOLEAN) stays an INTEGER, a decimal a decimal,
-- a DECFLOAT one;
-- anything else is a REAL, text by its numeric prefix (abs('-5') is 5.0, abs('x') 0.0).
local T = require("flatql.types")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x)
    local t = type(x)
    if t == "number" or t == "boolean" then
      local v = T.intvalue(x)
      return v < 0 and -v or v
    elseif T.is_decimal(x) then
      return require("flatql.numeric").abs(x)
    elseif T.is_decfloat(x) then
      return require("flatql.decfloat").abs(x)
    end
    return T.real(math.abs(T.realvalue(x)))
  end,
}
