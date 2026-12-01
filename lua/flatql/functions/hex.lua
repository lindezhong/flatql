-- hex(X) (func.c hexFunc): the bytes of a blob, or of a value's text, as upper-case hex;
-- NULL gives ''.
local T = require("flatql.types")

return {
  nargs = 1,
  deterministic = true,
  fn = function(_, x)
    if x == T.NULL then
      return ""
    elseif T.is_blob(x) then
      return T.hex(x.s)
    end
    return T.hex(T.totext(x) --[[@as string]])
  end,
}
