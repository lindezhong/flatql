-- typeof(X): 'null', 'integer', 'real', 'text', 'blob' or 'boolean' (design 13.10).
local T = require("flatql.types")

return {
  nargs = 1,
  deterministic = true,
  fn = function(_, x)
    return T.typeof(x)
  end,
}
