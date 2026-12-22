-- width_bucket(X, LOW, HIGH, N) (the standard's T621; PostgreSQL's float.c
-- width_bucket_float8): which of N equal buckets from LOW to HIGH holds X, 1 to N; 0 before
-- LOW, N + 1 from HIGH on (LOW > HIGH counts down). Exactly for INTEGERs and decimals
-- (width_bucket_numeric), as doubles with a REAL.
local E = require("flatql.error")
local T = require("flatql.types")
local N = require("flatql.numeric")

local floor = math.floor

local EXACT = 9007199254740992

-- The bucket of INTEGERs and decimals: floor(n * (x - lo) / (hi - lo)) + 1.
local function exact(x, lo, hi, n)
  local way = N.compare(lo, hi)
  if way == 0 then
    E.raise("ERROR", "lower bound cannot equal upper bound")
  elseif N.compare(x, hi) * way <= 0 then
    return n + 1
  elseif N.compare(x, lo) * way > 0 then
    return 0
  end
  local a, b = N.mul(N.abs(N.sub(x, lo)), n), N.abs(N.sub(hi, lo))
  local whole = N.div(N.sub(a, N.mod(a, b)), b)
  return N.integer(whole) + 1
end

-- A bound's kind and its double (a decimal's: the nearest).
local function number(v)
  local k, x = T.numeric(v)
  return k, k == "dec" and x.n or x
end

local function bucket(x, lo, hi, n)
  local kx, vx = number(x)
  local kl, vl = number(lo)
  local kh, vh = number(hi)
  if
    (kx == "dec" or kl == "dec" or kh == "dec")
    and kx ~= "real"
    and kl ~= "real"
    and kh ~= "real"
  then
    return exact(select(2, T.numeric(x)), select(2, T.numeric(lo)), select(2, T.numeric(hi)), n)
  end
  if vl ~= vl or vh ~= vh then
    E.raise("ERROR", "lower and upper bounds cannot be NaN")
  elseif vl == math.huge or vl == -math.huge or vh == math.huge or vh == -math.huge then
    E.raise("ERROR", "lower and upper bounds must be finite")
  elseif vl == vh then
    E.raise("ERROR", "lower bound cannot equal upper bound")
  end
  local a, b -- X's distance into the range, the range's width: 0 <= a < b
  if vl < vh then
    if vx ~= vx or vx >= vh then
      return n + 1
    elseif vx < vl then
      return 0
    end
    a, b = vx - vl, vh - vl
  else
    if vx ~= vx or vx > vl then
      return 0
    elseif vx <= vh then
      return n + 1
    end
    a, b = vl - vx, vl - vh
  end
  local r
  if kx == "int" and kl == "int" and kh == "int" and a * n < EXACT and b < EXACT then
    r = floor(a * n / b) -- a * n and b exact: the quotient's floor is
    if r * b > a * n then
      r = r - 1
    end
  else
    r = floor(n * (a / b))
  end
  if r >= n then
    r = n - 1 -- a quotient rounded to 1
  end
  return r + 1
end

return {
  nargs = 4,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x, lo, hi, count)
    local n = T.intvalue(count)
    if n <= 0 then
      E.raise("ERROR", "count must be greater than zero")
    end
    return bucket(x, lo, hi, n)
  end,
}
