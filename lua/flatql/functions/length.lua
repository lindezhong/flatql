-- length(X) (func.c lengthFunc): characters of text (up to a NUL), bytes of a blob, and
-- the length of a number's or a boolean's text (length(true) is 4, design 13.10).
local T = require("flatql.types")
local U8 = require("flatql.utf8util")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x)
    if type(x) == "string" then
      return U8.length(x)
    elseif T.is_blob(x) then
      return #x.s
    end
    return #T.totext(x)
  end,
}
