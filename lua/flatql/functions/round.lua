-- round(X [, Y]) (func.c roundFunc): X rounded to Y decimal places (0 to 30), as a REAL.
-- SQLite rounds the exact binary value, halfway cases away from zero (round(2.5) is 3.0,
-- round(1.005e0, 2) is 1.0 since 1.005e0 is stored as 1.00499999...); so does this. A decimal
-- gives a decimal of Y places (round(1.005, 2) is 1.01), Y negative too (PostgreSQL's
-- numeric_round: round(1250.0, -2) is 1300); so does a DECFLOAT, but for zeros it has not.
local T = require("flatql.types")
local N = require("flatql.numeric")

local abs, floor, format = math.abs, math.floor, string.format

-- The decimal text of a positive x, rounded at n places.
local function rounded(x, n)
  -- x = m / 2^k with m odd: x is halfway between two n-place decimals exactly when
  -- k == n + 1 (then x has n + 1 places, the last a 5).
  local m, k = x, 0
  while m ~= floor(m) do
    m, k = m * 2, k + 1
  end
  if k ~= n + 1 then
    return format("%." .. n .. "f", x) -- correctly rounded, no tie to break
  end
  local s = format("%." .. (n + 1) .. "f", x):sub(1, -2) -- exact; drop the 5
  local digits, carry = {}, 1
  for i = #s, 1, -1 do
    local c = s:sub(i, i)
    if c ~= "." and carry == 1 then
      if c == "9" then
        c = "0"
      else
        c, carry = string.char(c:byte() + 1), 0
      end
    end
    digits[i] = c
  end
  return (carry == 1 and "1" or "") .. table.concat(digits)
end

return {
  nargs = { 1, 2 },
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x, y)
    local n = y ~= nil and T.intvalue(y) or 0
    if T.is_decimal(x) then
      ---@cast x flatql.Decimal
      return N.round(x, n > 16383 and 16383 or (n < -131072 and -131072 or n))
    elseif T.is_decfloat(x) then
      ---@cast x flatql.Decfloat
      return require("flatql.decfloat").round(x, n)
    elseif y ~= nil then
      n = n > 30 and 30 or (n < 0 and 0 or n)
    end
    local r = T.realvalue(x)
    if r < -4503599627370496 or r > 4503599627370496 or r ~= r then
      return T.real(r) -- no fractional part to round
    end
    local v = tonumber(rounded(abs(r), n)) + 0.0
    if r < 0 and v ~= 0 then
      v = -v
    end
    return T.real(v)
  end,
}
