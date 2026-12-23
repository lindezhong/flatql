-- sign(X) (func.c signFunc): -1, 0 or 1 for a number, or text that is one; NULL otherwise
-- (blobs included).
local T = require("flatql.types")

return {
  nargs = 1,
  deterministic = true,
  fn = function(_, x)
    local t = type(x)
    local n
    if t == "number" then
      n = x
    elseif t == "boolean" then
      n = x and 1 or 0
    elseif T.is_decimal(x) or T.is_decfloat(x) then
      return T.compare(x, 0) -- not by its double, which may be 0
    elseif T.is_real(x) then
      n = x.n
    elseif t == "string" then
      local r, full = T.atof(x)
      if not full then
        return T.NULL
      end
      n = r
    else
      return T.NULL
    end
    if n ~= n then
      return T.NULL
    end
    return n < 0 and -1 or (n > 0 and 1 or 0)
  end,
}
