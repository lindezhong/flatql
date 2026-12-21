-- btrim(X [, Y]) (the standard's T056; PostgreSQL's): trim(X, Y), both ends.
local trim = require("flatql.functions.trim").variant

return {
  nargs = { 1, 2 },
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x, y)
    return trim(x, y, 3)
  end,
}
