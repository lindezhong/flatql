-- Exact non-negative integers of any size, for the few computations whose operands may lie
-- beyond what a double holds exactly (2^53) but whose result must be the exact one (design
-- 13.4: the remainder of a REAL or of an integer text beyond flatql's range). A number is
-- an array of 24-bit limbs, least significant first: a product of a limb and a small
-- factor stays below 2^53, so every step is exact on Lua 5.1's doubles.
local M = {}

local floor = math.floor

local BASE = 16777216.0 -- 2^24 (a float: Lua 5.3+ integer products must not wrap)

local function trim(a)
  while #a > 0 and a[#a] == 0 do
    a[#a] = nil
  end
  return a
end

---a * f + add, in place (f, add small enough that a limb * f + carry < 2^53).
local function mul_add(a, f, add)
  local carry = add
  for i = 1, #a do
    local v = a[i] * f + carry
    carry = floor(v / BASE)
    a[i] = v - carry * BASE
  end
  while carry > 0 do
    local q = floor(carry / BASE)
    a[#a + 1] = carry - q * BASE
    carry = q
  end
  return a
end

---The magnitude of an integral double (|x| may be beyond 2^53: it is still an integer).
---@param x number integral, finite
---@return integer[]
function M.from_double(x)
  if x < 0 then
    x = -x
  end
  local a = {}
  -- x = m * 2^k with m < 2^53 exact: split m into limbs, then multiply by 2^k.
  local k = 0
  while x >= 2 ^ 53 do
    x, k = x / 2, k + 1 -- exact: x is even while it is >= 2^53
  end
  while x > 0 do
    local q = floor(x / BASE)
    a[#a + 1] = x - q * BASE
    x = q
  end
  while k > 0 do
    local s = k > 24 and 24 or k
    mul_add(a, 2 ^ s, 0)
    k = k - s
  end
  return a
end

---The magnitude of a string of decimal digits.
---@param digits string
---@return integer[]
function M.from_digits(digits)
  local a = {}
  local i = 1
  local first = #digits % 7
  if first == 0 then
    first = 7
  end
  local j = first
  while i <= #digits do
    mul_add(a, 10 ^ (j - i + 1), tonumber(digits:sub(i, j)))
    i, j = j + 1, j + 7
  end
  return trim(a)
end

local function cmp(a, b)
  if #a ~= #b then
    return #a < #b and -1 or 1
  end
  for i = #a, 1, -1 do
    if a[i] ~= b[i] then
      return a[i] < b[i] and -1 or 1
    end
  end
  return 0
end

local function sub_in_place(a, b) -- a -= b, a >= b
  local borrow = 0
  for i = 1, #a do
    local v = a[i] - (b[i] or 0) - borrow
    if v < 0 then
      v, borrow = v + BASE, 1
    else
      borrow = 0
    end
    a[i] = v
  end
  return trim(a)
end

---b mod a for magnitudes (a not zero): shift-and-subtract over the bits of b.
---@param b integer[]
---@param a integer[]
---@return integer[]
function M.mod(b, a)
  local r = {}
  for i = #b, 1, -1 do
    local limb = b[i]
    for bit = 23, 0, -1 do
      local p = 2 ^ bit
      local v = floor(limb / p) % 2
      mul_add(r, 2, v)
      if cmp(r, a) >= 0 then
        sub_in_place(r, a)
      end
    end
  end
  return trim(r)
end

---The decimal digits of a magnitude ("0" for zero).
---@param a integer[]
---@return string
function M.digits(a)
  local l = {}
  for i = 1, #a do
    l[i] = a[i]
  end
  trim(l)
  local chunks = {}
  while #l > 0 do
    local rem = 0
    for k = #l, 1, -1 do
      local cur = rem * BASE + l[k]
      local q = floor(cur / 10000000)
      rem = cur - q * 10000000
      l[k] = q
    end
    trim(l)
    table.insert(chunks, 1, ("%07d"):format(rem))
  end
  local s = table.concat(chunks):gsub("^0+", "")
  return s == "" and "0" or s
end

---The exact decimal value of a finite double other than zero: its digits (without leading
---or trailing zeros) and the power of ten of the last one, |x| = digits * 10^exp. A double
---is m * 2^e: for e < 0 that is m * 5^-e * 10^e.
---@param x number
---@return string digits, integer exp
function M.decimal(x)
  if x < 0 then
    x = -x
  end
  local e = 0
  while x ~= floor(x) do
    x, e = x * 2, e - 1 -- exact: a double with a fraction is below 2^52
  end
  local a = M.from_double(x)
  local k = -e
  while k > 0 do
    local s = k > 9 and 9 or k -- 5^9 * 2^24 < 2^53
    mul_add(a, 5 ^ s, 0)
    k = k - s
  end
  local d = M.digits(a)
  local stripped = d:gsub("0+$", "")
  return stripped, e + (#d - #stripped)
end

---A magnitude as the nearest double (correctly rounded, through its decimal digits).
---@param a integer[]
---@return number
function M.tonumber(a)
  return tonumber(M.digits(a)) + 0.0
end

return M
