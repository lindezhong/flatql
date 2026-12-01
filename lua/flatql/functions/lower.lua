-- lower(X) (func.c lowerFunc): ASCII letters to lower case, as SQLite without ICU.
local T = require("flatql.types")
local U8 = require("flatql.utf8util")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x)
    return U8.lower(T.is_blob(x) and x.s or T.totext(x) --[[@as string]])
  end,
}
