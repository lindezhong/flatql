-- rpad(X, N [, F]) (T055): lpad's fill at the right (lpad.lua).
local pad = require("flatql.functions.lpad").pad

return {
  nargs = { 2, 3 },
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x, n, f)
    return pad(x, n, f, false)
  end,
}
