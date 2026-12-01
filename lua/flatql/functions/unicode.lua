-- unicode(X) (func.c unicodeFunc): the code point of the first character of X's text;
-- NULL for empty text.
local T = require("flatql.types")
local U8 = require("flatql.utf8util")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x)
    local s = T.is_blob(x) and x.s or T.totext(x) --[[@as string]]
    local b = s:byte(1)
    if not b or b == 0 then
      return T.NULL
    end
    return (U8.read(s, 1))
  end,
}
