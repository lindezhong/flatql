-- replace(X, Y, Z) (func.c replaceFunc): X with every Y replaced by Z; an empty Y leaves
-- X as it is (even when Z is NULL).
local T = require("flatql.types")

local find, sub = string.find, string.sub
local NULL = T.NULL

---@return string
local function text(v)
  return T.is_blob(v) and v.s or T.totext(v) --[[@as string]]
end

return {
  nargs = 3,
  deterministic = true,
  fn = function(_, x, y, z)
    if x == NULL or y == NULL then
      return NULL
    end
    local s, p = text(x), text(y)
    if p == "" then
      return s
    elseif z == NULL then
      return NULL
    end
    local r = text(z)
    local out, i = {}, 1
    while true do
      local a, b = find(s, p, i, true)
      if not a then
        break
      end
      out[#out + 1] = sub(s, i, a - 1)
      out[#out + 1] = r
      i = b + 1
    end
    out[#out + 1] = sub(s, i)
    return table.concat(out)
  end,
}
