-- lower(X) (the standard's fold): Unicode's full mapping to lower case, in every
-- language alike (unicode.lua); SQLite without ICU maps ASCII letters only.
local T = require("flatql.types")
local unicode = require("flatql.unicode")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x)
    return unicode.to_lower(T.is_blob(x) and x.s or T.totext(x) --[[@as string]])
  end,
}
