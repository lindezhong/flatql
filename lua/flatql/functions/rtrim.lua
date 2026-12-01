-- rtrim(X [, Y]) (func.c trimFunc): trim at the right end only.
local trim = require("flatql.functions.trim").variant

return {
  nargs = { 1, 2 },
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x, y)
    return trim(x, y, 2)
  end,
}
