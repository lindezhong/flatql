-- octet_length(X) (func.c bytelengthFunc): the bytes of a blob or of a value's text.
local T = require("flatql.types")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(cx, x)
    if T.is_blob(x) then
      return #x.s
    end
    local text = T.totext(x) --[[@as string]]
    return cx and cx.units and cx.units.length(text) or #text
  end,
}
