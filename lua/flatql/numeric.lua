-- Exact decimals as SQL values (types.lua, DECIMAL): c * 10^-e, e the count of digits after the
-- point (the scale, never negative). c is a Lua number while it is within +-(2^53-1); a longer
-- one is b, decimal.lua's limbs, and c is nil. A value has one form only, so equal digits and
-- scales mean equal forms. Its text (s) and its nearest double (n) are made when first asked for
-- and kept. The results' scales are PostgreSQL's (numeric.c): the larger of the two for + and -,
-- their sum for *, at least 16 significant digits for /.
--
-- An operand may also be an INTEGER, a Lua number, which has scale 0. Products are computed in
-- floating point: on Lua 5.3+ those of integers would wrap.
local D = require("flatql.decimal")

local M = {}

local abs, floor, fmod, format, rep = math.abs, math.floor, math.fmod, string.format, string.rep
local max = math.max

local MAXINT = 2 ^ 53 - 1
local MAX_SCALE = 16383 -- NUMERIC_MAX_RESULT_SCALE
local MAX_WHOLE = 131072 -- the most digits before the point (PostgreSQL's)

local P = {} -- the powers of ten a double holds exactly
for i = 0, 22 do
  P[i] = tonumber("1e" .. i)
end

---@class flatql.Decimal
---@field c number?
---@field e integer
---@field b table?
---@field s string its text
---@field n number the double nearest to it

local text, double -- below

M.MT = {
  __index = function(v, k)
    if k == "s" then
      local s = text(v)
      v.s = s
      return s
    elseif k == "n" then
      local n = double(v)
      v.n = n
      return n
    end
    return nil
  end,
  __tostring = function(v)
    return v.s
  end,
}
local MT = M.MT

local function make(c, e)
  return setmetatable({ c = c == 0 and 0 or c, e = e }, MT)
end
M.make = make

local function overflow()
  require("flatql.error").raise("ERROR", "value overflows numeric format")
end

-- Limbs (base 10^7) as a value: in the short form when its digits fit it.
local function wrap(b)
  if b.scale > MAX_SCALE then
    b = D.round(b, MAX_SCALE)
  end
  local a = b.int
  local n = #a
  if n <= 3 and (a[3] or 0) <= 91 then
    local c = (a[1] or 0) + (a[2] or 0) * 1e7 + (a[3] or 0) * 1e14
    if c <= MAXINT then
      return make(b.neg and -c or c, b.scale)
    end
  elseif n * 7 - b.scale > MAX_WHOLE and #format("%d", a[n]) + n * 7 - 7 - b.scale > MAX_WHOLE then
    overflow()
  end
  return setmetatable({ e = b.scale, b = b }, MT)
end

M.from_limbs = wrap

-- A value, or an INTEGER, as limbs.
local function big(v)
  local c, e = v, 0
  if type(v) ~= "number" then
    if v.b then
      return v.b
    end
    c, e = v.c, v.e
  end
  local neg = c < 0
  if neg then
    c = -c
  end
  local a = {}
  while c > 0 do
    local r = fmod(c, 1e7)
    a[#a + 1] = r
    c = (c - r) / 1e7
  end
  return { neg = neg, int = a, scale = e }
end

local function parts(v)
  if type(v) == "number" then
    return v, 0
  end
  return v.c, v.e
end

---A number's text (digits, a point, an exponent; no spaces) as a decimal, or nil when it is none.
---@param s string
---@return flatql.Decimal?
function M.parse(s)
  local sign, int, frac = s:match("^([+-]?)(%d*)%.?(%d*)$")
  if int and #int + #frac <= 15 then
    if #int + #frac == 0 then
      return nil
    end
    local c = tonumber(int .. frac) --[[@as number]]
    return make(sign == "-" and -c or c, #frac)
  elseif not int and not s:find("^[+-]?%d+%.?%d*[eE][+-]?%d+$") then
    if not s:find("^[+-]?%.%d+[eE][+-]?%d+$") then
      return nil
    end
  end
  local exp = s:match("[eE]([+-]?%d+)$")
  local b = (not exp or #exp < 9) and D.new(s) or nil
  if not b then
    if exp and (exp:sub(1, 1) == "-" or not s:gsub("[eE].*", ""):find("[1-9]")) then
      return make(0, 0)
    end
    overflow()
  end
  ---@cast b -nil
  return wrap(b)
end

---An INTEGER as a decimal of scale 0.
function M.from_integer(n)
  return make(n, 0)
end

function text(v)
  if v.b then
    return D.text(v.b)
  end
  local c, e = v.c, v.e
  local neg = c < 0
  local s = format("%d", neg and -c or c)
  if e > 0 then
    if #s <= e then
      s = rep("0", e - #s + 1) .. s
    end
    s = s:sub(1, #s - e) .. "." .. s:sub(#s - e + 1)
  end
  return neg and "-" .. s or s
end

function double(v)
  local c, e = v.c, v.e
  if c and e <= 22 then
    return c / P[e] -- both exact, so the quotient is the nearest double
  end
  return tonumber(v.s) + 0.0
end

---Compare two decimals or INTEGERs exactly.
---@return integer -1, 0 or 1
function M.compare(a, b)
  local x, ea = parts(a)
  local y, eb = parts(b)
  if x and y then
    if ea == eb then
      return x < y and -1 or (x > y and 1 or 0)
    end
    local up = ea - eb
    if up < 0 then
      if -up <= 15 then
        x = x * P[-up]
      else
        x = nil
      end
    elseif up <= 15 then
      y = y * P[up]
    else
      y = nil
    end
    -- One of them is exact; the other's rounding cannot take it across an exact number.
    if x and y and x ~= y then
      return x < y and -1 or 1
    elseif x and y and x <= MAXINT and x >= -MAXINT then
      return 0
    end
  end
  return D.compare(big(a), big(b))
end

-- x + sign * y at the larger scale.
local function sum(a, b, sign)
  local x, ea = parts(a)
  local y, eb = parts(b)
  if x and y then
    local e = ea
    if ea < eb then
      e = eb
      x = eb - ea <= 15 and x * P[eb - ea] or nil
    elseif eb < ea then
      y = ea - eb <= 15 and y * P[ea - eb] or nil
    end
    if x and y and x <= MAXINT and x >= -MAXINT and y <= MAXINT and y >= -MAXINT then
      local r = x + 0.0 + sign * y
      if r <= MAXINT and r >= -MAXINT then
        return make(r, e)
      end
    end
  end
  return wrap(sign > 0 and D.add(big(a), big(b)) or D.sub(big(a), big(b)))
end

function M.add(a, b)
  return sum(a, b, 1)
end

function M.sub(a, b)
  return sum(a, b, -1)
end

function M.mul(a, b)
  local x, ea = parts(a)
  local y, eb = parts(b)
  if x and y then
    local r = (x + 0.0) * y
    if r <= MAXINT and r >= -MAXINT and ea + eb <= MAX_SCALE then
      return make(r, ea + eb)
    end
  end
  return wrap(D.mul(big(a), big(b)))
end

function M.is_zero(v)
  if type(v) == "number" then
    return v == 0
  end
  return v.c == 0
end

-- Where the first base-10000 digit of x * 10^-e (x > 0) is and what it is, by which PostgreSQL
-- chooses a quotient's scale (select_div_scale; decimal.lua's leading).
local function leading(x, e)
  local n = 1
  while n < 16 and x >= P[n] do
    n = n + 1
  end
  local ten = n - e - 1 -- the first digit's power of ten
  local w = ten % 4 + 1
  return (ten - w + 1) / 4, n > w and floor(x / P[n - w]) or x * P[w - n]
end

local LONG = 9e8 -- a divisor below it: a remainder times 10^7 is below 2^53

-- a / b in the short form (b < LONG): long division, seven digits a step, each a limb; nil when
-- a step would pass 2^53.
local function short_div(x, ea, y, eb)
  local neg = (x < 0) ~= (y < 0)
  x, y = abs(x) + 0.0, abs(y) + 0.0
  local w1, d1 = leading(x, ea)
  local w2, d2 = leading(y, eb)
  local scale = max(16 - (w1 - w2 - (d1 <= d2 and 1 or 0)) * 4, ea, eb)
  local up = scale + eb - ea
  if up < 0 or scale > 300 then
    return nil
  end
  local first = up % 7
  local rest = fmod(x, y)
  local top = (x - rest) / y * P[first]
  if top > 9e15 then
    return nil
  end
  local t = rest * P[first]
  rest = fmod(t, y)
  top = top + (t - rest) / y
  local int = {}
  local m = (up - first) / 7
  for i = 1, m do
    int[i] = 0
  end
  for i = m, 1, -1 do
    t = rest * 1e7
    rest = fmod(t, y)
    int[i] = (t - rest) / y
  end
  while top > 0 do
    local r = fmod(top, 1e7)
    m = m + 1
    int[m] = r
    top = (top - r) / 1e7
  end
  if rest * 2 >= y then -- halves away from zero
    local i = 1
    while int[i] == 9999999 do
      int[i] = 0
      i = i + 1
    end
    int[i] = (int[i] or 0) + 1
  end
  for i = #int, 1, -1 do
    if int[i] ~= 0 then
      break
    end
    int[i] = nil
  end
  return wrap({ neg = neg and #int > 0, int = int, scale = scale })
end

---a / b, b not zero.
function M.div(a, b)
  local x, ea = parts(a)
  local y, eb = parts(b)
  if x and y and x ~= 0 and y < LONG and y > -LONG then
    local q = short_div(x, ea, y, eb)
    if q then
      return q
    end
  end
  return wrap(D.div(big(a), big(b)))
end

---The square root of v (not negative), rounded to e digits after the point.
function M.sqrt(v, e)
  return wrap(D.sqrt(big(v), e))
end

---The remainder of a by b (not zero), of a's sign, at the larger scale.
function M.mod(a, b)
  local x, ea = parts(a)
  local y, eb = parts(b)
  if x and y and ea == eb then
    return make(fmod(x + 0.0, y), ea)
  end
  return wrap(D.mod(big(a), big(b)))
end

function M.negate(v)
  if v.c then
    return make(-v.c, v.e)
  end
  return wrap(D.negate(v.b))
end

function M.abs(v)
  if v.c then
    return v.c < 0 and make(-v.c, v.e) or v
  end
  return v.b.neg and wrap(D.negate(v.b)) or v
end

---Rounded to e digits after the point (negative: tens, hundreds, ...), halves away from zero;
---more digits than it has are zeros.
---@param v flatql.Decimal
---@param e integer
---@return flatql.Decimal
function M.round(v, e)
  if v.e == e then
    return v
  end
  local c, up = v.c, e - v.e
  if c and e >= 0 and up >= -15 and up <= 15 then
    if up > 0 then
      local r = c * P[up]
      if r <= MAXINT and r >= -MAXINT then
        return make(r, e)
      end
    else
      local x, unit = c < 0 and -c or c, P[-up]
      local r = fmod(x, unit)
      x = (x - r) / unit
      if r * 2 >= unit then
        x = x + 1
      end
      return make(c < 0 and -x or x, e)
    end
  end
  return wrap(D.round(big(v), e))
end

---Cut to e digits after the point (never more than it has).
function M.trunc(v, e)
  if e >= v.e then
    return v
  end
  local b = big(v)
  -- Its value at 10^-e as a whole number, cut, and moved back.
  local whole = D.mul(b, D.new("1e" .. e))
  whole = whole.neg and D.ceil(whole) or D.floor(whole)
  return wrap(D.round(D.mul(whole, D.new("1e" .. -e)), max(e, 0)))
end

function M.floor(v)
  return wrap(D.floor(big(v)))
end

function M.ceil(v)
  return wrap(D.ceil(big(v)))
end

---The INTEGER a decimal is, or nil when it has a fraction or is beyond +-(2^53-1).
---@param v flatql.Decimal
---@return number?
function M.integer(v)
  if v.e == 0 then
    return v.c
  end
  local w = M.trunc(v, 0)
  return M.compare(w, v) == 0 and w.c or nil
end

---Whether it has no fraction, whatever its size.
function M.integral(v)
  return v.e == 0 or M.compare(M.trunc(v, 0), v) == 0
end

---Its digits before the point, 0 for a value below 1.
---@return integer
function M.whole_digits(v)
  local s = v.s:match("^-?0*(%d*)")
  return #s
end

---The number a REAL is where decimals are exact (DECFLOAT, keys): the first of 15, 16 and 17
---digits that give the double back. One of at most 15 digits is so its own double's.
---@param x number finite
---@return string
function M.shortest(x)
  for digits = 15, 16 do
    local s = format("%." .. digits .. "g", x)
    if tonumber(s) == x then
      return s
    end
  end
  return format("%.17g", x)
end

---The key of a number of these digits (no zero first or last) times 10^exp: its nearest double,
---when the digits are a REAL's (M.shortest: any of at most 15 are, and no other number is that
---double's) or an INTEGER's; else the digits.
---@param neg string "-" or ""
---@param digits string
---@param exp integer
---@return number|string
function M.digits_key(neg, digits, exp)
  local n = #digits
  if n <= 17 then
    local top = exp + n - 1
    local x = tonumber(digits .. "e" .. exp) --[[@as number]]
    local same = n <= 15 and top >= -307 and top <= 307 or x <= MAXINT and exp >= 0
    if not same and x > 0 and x < math.huge then
      local mant, e = M.shortest(x):match("^([%d.]+)e?(.*)$")
      local int, frac = mant:match("^(%d*)%.?(%d*)$")
      frac = frac:gsub("0+$", "")
      local all = (int .. frac):gsub("^0+", "")
      local short = all:gsub("0+$", "")
      same = short == digits and (tonumber(e) or 0) - #frac + #all - #short == exp
    end
    if same then
      return neg == "-" and -x or x
    end
  end
  return "\255n" .. neg .. digits .. "e" .. exp
end

---What T.key gives for it: equal exactly for equal values, an INTEGER's and a REAL's too (as
---the number M.shortest is).
---@param v flatql.Decimal
---@return number|string
function M.key(v)
  local c, e = v.c, v.e
  if c and c < 1e15 and c > -1e15 and e <= 290 then
    return v.n
  elseif c and e == 0 then
    return c
  end
  local neg, digits = v.s:match("^(-?)0*(.*)$")
  local int, frac = digits:match("^(%d*)%.?(%d*)$")
  frac = frac:gsub("0+$", "")
  local all = int .. frac
  local zeros = #all:match("0*$")
  local start = #all:match("^0*")
  if start == #all then
    return 0
  end
  return M.digits_key(neg, all:sub(start + 1, #all - zeros), zeros - #frac)
end

return M
