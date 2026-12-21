-- least(X, ...) (T054): the least argument, the NULLs left out (greatest.lua).
return {
  nargs = -1,
  min_nargs = 1,
  deterministic = true,
  fn = require("flatql.functions.greatest").pick(-1),
}
