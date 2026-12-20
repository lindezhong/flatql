-- pi() (func.c piFunc): the REAL nearest to pi.
local T = require("flatql.types")
return {
  nargs = 0,
  deterministic = true,
  fn = function()
    return T.real(math.pi)
  end,
}
