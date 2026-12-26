-- Exact decimal numbers of any size, for the SQL/JSON path language (jsonpath.lua): a sign,
-- a whole number of limbs in base 10^7, the least first, and the count of its digits after
-- the point (scale), as PostgreSQL's numeric has them, whose results' scales these are
-- (numeric.c): 1.10 + 2 is 3.10. A product of two limbs stays below 2^53, so every step is
-- exact on Lua 5.1's doubles.
local M = {}

local floor, max = math.floor, math.max

local BASE, WIDTH = 10000000, 7
local MAX_SCALE = 1000 -- a quotient's (NUMERIC_MAX_DISPLAY_SCALE)
local MAX_DIGITS = 131072 -- before the point (NUMERIC's)

local function trim(a)
  local n = #a
  while n > 0 and a[n] == 0 do
    a[n] = nil
    n = n - 1
  end
  return a
end

local function limbs(digits)
  local a = {}
  for stop = #digits, 1, -WIDTH do
    a[#a + 1] = tonumber(digits:sub(max(1, stop - WIDTH + 1), stop))
  end
  return trim(a)
end

local function digits_of(a)
  local n = #a
  if n == 0 then
    return "0"
  end
  local out = { ("%d"):format(a[n]) }
  for i = n - 1, 1, -1 do
    out[#out + 1] = ("%07d"):format(a[i])
  end
  return table.concat(out)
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

local function plus(a, b)
  local out, carry = {}, 0
  for i = 1, max(#a, #b) do
    local s = (a[i] or 0) + (b[i] or 0) + carry
    carry = s >= BASE and 1 or 0
    out[i] = s - carry * BASE
  end
  if carry > 0 then
    out[#out + 1] = carry
  end
  return out
end

-- a - b, a not less than b.
local function minus(a, b)
  local out, borrow = {}, 0
  for i = 1, #a do
    local s = a[i] - (b[i] or 0) - borrow
    borrow = s < 0 and 1 or 0
    out[i] = s + borrow * BASE
  end
  return trim(out)
end

local function times(a, b)
  local out = {}
  for i = 1, #a + #b do
    out[i] = 0
  end
  for i = 1, #a do
    local carry, x = 0, a[i]
    for j = 1, #b do
      local s = out[i + j - 1] + x * b[j] + carry
      local r = s % BASE
      out[i + j - 1] = r
      carry = (s - r) / BASE
    end
    out[i + #b] = carry
  end
  return trim(out)
end

-- The quotient and remainder of a by b (Knuth's algorithm D).
local function divide(a, b)
  if cmp(a, b) < 0 then
    return {}, a
  end
  local n = #b
  if n == 1 then
    local q, r, d = {}, 0, b[1]
    for i = #a, 1, -1 do
      local x = r * BASE + a[i]
      r = x % d
      q[i] = (x - r) / d
    end
    return trim(q), r > 0 and { r } or {}
  end
  local shift = floor(BASE / (b[n] + 1))
  local u, v = times(a, { shift }), times(b, { shift })
  for i = #u + 1, #a + 1 do
    u[i] = 0
  end
  local q = {}
  local top, second = v[n], v[n - 1]
  for j = #u - n, 1, -1 do
    local x = u[j + n] * BASE + u[j + n - 1]
    local guess = floor(x / top)
    local rest = x - guess * top
    while rest < BASE and (guess >= BASE or guess * second > rest * BASE + u[j + n - 2]) do
      guess, rest = guess - 1, rest + top
    end
    local borrow = 0
    for i = 1, n do
      local s = u[i + j - 1] - guess * v[i] - borrow
      local r = s % BASE
      u[i + j - 1] = r
      borrow = (r - s) / BASE
    end
    local s = u[j + n] - borrow
    if s < 0 then
      guess = guess - 1
      local carry = 0
      for i = 1, n do
        local t = u[i + j - 1] + v[i] + carry
        carry = t >= BASE and 1 or 0
        u[i + j - 1] = t - carry * BASE
      end
      s = s + carry
    end
    u[j + n] = s
    q[j] = guess
  end
  local r = divide(trim(u), { shift })
  return trim(q), r
end

-- 10^n as limbs.
local function power(n)
  local out = {}
  for i = 1, floor(n / WIDTH) do
    out[i] = 0
  end
  out[#out + 1] = 10 ^ (n % WIDTH)
  return out
end

local function shifted(a, n)
  return n > 0 and times(a, power(n)) or a
end

local function make(neg, int, scale)
  return { neg = neg and #int > 0, int = int, scale = scale }
end

---A decimal from a number's text (digits, a point, an exponent); nil when it has more digits
---than PostgreSQL's numeric may.
---@param lit string
---@return table?
function M.new(lit)
  local sign, body = lit:match("^([+-]?)(.*)$")
  local mant, exp = body:match("^([^eE]+)[eE]([+-]?%d+)$")
  mant = mant or body
  local int, frac = mant:match("^(%d*)%.?(%d*)$")
  local scale = #frac - tonumber(exp or "0")
  local digits = (int .. frac):gsub("^0+", "")
  if #digits > 0 and (#digits - scale > MAX_DIGITS or scale > 16383) then
    return nil
  end
  if scale < 0 then
    digits, scale = digits ~= "" and digits .. ("0"):rep(-scale) or "", 0
  end
  return make(sign == "-", limbs(digits), math.min(scale, 16383))
end

---Its text: every digit of its scale, no exponent.
---@param a table
---@return string
function M.text(a)
  local s = digits_of(a.int)
  if a.scale > 0 then
    if #s <= a.scale then
      s = ("0"):rep(a.scale - #s + 1) .. s
    end
    s = s:sub(1, #s - a.scale) .. "." .. s:sub(#s - a.scale + 1)
  end
  return (a.neg and "-" or "") .. s
end

local function aligned(a, b)
  local scale = max(a.scale, b.scale)
  return shifted(a.int, scale - a.scale), shifted(b.int, scale - b.scale), scale
end

---@return integer -1, 0 or 1
function M.compare(a, b)
  if a.neg ~= b.neg then
    return a.neg and -1 or 1
  end
  local x, y = aligned(a, b)
  local c = cmp(x, y)
  return a.neg and -c or c
end

function M.negate(a)
  return make(not a.neg, a.int, a.scale)
end

function M.abs(a)
  return make(false, a.int, a.scale)
end

function M.is_zero(a)
  return #a.int == 0
end

function M.add(a, b)
  local x, y, scale = aligned(a, b)
  if a.neg == b.neg then
    return make(a.neg, plus(x, y), scale)
  elseif cmp(x, y) >= 0 then
    return make(a.neg, minus(x, y), scale)
  end
  return make(b.neg, minus(y, x), scale)
end

function M.sub(a, b)
  return M.add(a, M.negate(b))
end

function M.mul(a, b)
  return make(a.neg ~= b.neg, times(a.int, b.int), a.scale + b.scale)
end

---Rounded to scale digits after the point, halves away from zero; more digits kept as zeros.
---@param a table
---@param scale integer may be negative: tens, hundreds, ...
---@return table
function M.round(a, scale)
  if scale >= a.scale then
    return make(a.neg, shifted(a.int, scale - a.scale), scale)
  end
  local unit = power(a.scale - scale)
  local q, r = divide(a.int, unit)
  if cmp(plus(r, r), unit) >= 0 then
    q = plus(q, { 1 })
  end
  return scale < 0 and make(a.neg, shifted(q, -scale), 0) or make(a.neg, q, scale)
end

-- Where numeric's first base-10000 digit is and what it is (select_div_scale).
local function leading(a)
  if #a.int == 0 then
    return 0, 0
  end
  local s = digits_of(a.int)
  local e = #s - a.scale - 1 -- the first digit's power of ten
  local n = e % 4 + 1
  return floor(e / 4), tonumber((s .. "000"):sub(1, n))
end

---a / b (b not zero), with as many digits as PostgreSQL gives: 16 significant ones at least.
function M.div(a, b)
  local w1, d1 = leading(a)
  local w2, d2 = leading(b)
  local weight = w1 - w2 - (d1 <= d2 and 1 or 0)
  local scale = math.min(max(16 - weight * 4, a.scale, b.scale), MAX_SCALE)
  -- one digit more, to round by
  local up = scale + 1 + b.scale - a.scale
  local x, y = shifted(a.int, up), shifted(b.int, -up)
  local q = divide(x, y)
  return M.round(make(a.neg ~= b.neg, q, scale + 1), scale)
end

-- The whole square root of limbs n: Newton's steps, down to it from above.
local function root(n)
  if #n == 0 then
    return n
  end
  local s = digits_of(n)
  local rest = max(#s - 14, 0)
  rest = rest + rest % 2
  local top = floor((tonumber(s:sub(1, #s - rest)) or 0) ^ 0.5) + 1
  local x = shifted(limbs(("%d"):format(top)), rest / 2)
  while true do
    local y = divide(plus(x, (divide(n, x))), { 2 })
    if cmp(y, x) >= 0 then
      return x
    end
    x = y
  end
end
M.root = root

---The square root of a (not negative), rounded to scale digits after the point.
---@param a table
---@param scale integer
---@return table
function M.sqrt(a, scale)
  local up = 2 * (scale + 1) - a.scale -- one digit more, to round by
  local n = up >= 0 and shifted(a.int, up) or (divide(a.int, power(-up)))
  return M.round(make(false, root(n), scale + 1), scale)
end

---The remainder of a by b (b not zero), of a's sign.
function M.mod(a, b)
  local x, y, scale = aligned(a, b)
  local _, r = divide(x, y)
  return make(a.neg, r, scale)
end

local function whole(a, up)
  if a.scale == 0 then
    return a
  end
  local q, r = divide(a.int, power(a.scale))
  if #r > 0 and a.neg ~= up then
    q = plus(q, { 1 })
  end
  return make(a.neg, q, 0)
end

function M.floor(a)
  return whole(a, false)
end

function M.ceil(a)
  return whole(a, true)
end

-- The limbs' own arithmetic, for decfloat.lua.
M.limbs, M.digits_of, M.power = limbs, digits_of, power
M.cmp, M.plus, M.minus, M.times, M.divide = cmp, plus, minus, times, divide

return M
