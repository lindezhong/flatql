-- DECFLOAT as SQL values (types.lua): c * 10^x with up to p digits, p 16 or 34, and IEEE 754's
-- exponents (decimal64 and decimal128). No public draft of the standard has the type (T076);
-- its rules are those Db2's and Firebird's manuals agree on, and IEEE 754's for the exponent of
-- a result: 1.50 keeps its zero, 1 / 4 is 0.25. A result of more than p digits is rounded, halves
-- away from zero as DECIMAL's are; one below the exponents loses digits, down to 0; one beyond
-- them is an error, and there is no NaN, infinity or negative zero.
--
-- c is a Lua number while it is within +-(2^53-1); a longer one is a, decimal.lua's limbs, with
-- its sign in neg, and c is nil. A value has one form only. Its text (s) and its nearest double
-- (n) are made when first asked for and kept. An operand may also be an INTEGER or a decimal
-- (numeric.lua); types.lua gives a REAL as the shortest decimal that gives it back.
local D = require("flatql.decimal")
local N = require("flatql.numeric")

local M = {}

local fmod, floor, format, rep = math.fmod, math.floor, string.format, string.rep
local max, min = math.max, math.min
local cmp, divide, power, digits_of = D.cmp, D.divide, D.power, D.digits_of

local MAXINT = 2 ^ 53 - 1
local TOP = { [16] = 384, [34] = 6144 } -- the exponent of the first digit, at most
local LEAST = { [16] = -398, [34] = -6176 } -- of the last digit, at least
-- Between these no short result (of at most 16 digits) passes either precision's exponents.
local LOW, HIGH = -398, 368

local P = {}
for i = 0, 15 do
  P[i] = tonumber("1e" .. i)
end

---@class flatql.Decfloat
---@field c number?
---@field a table?
---@field neg boolean?
---@field x integer its last digit's exponent
---@field p integer
---@field s string its text
---@field n number the double nearest to it

local text -- below

M.MT = {
  __index = function(v, k)
    if k == "s" then
      local s = text(v)
      v.s = s
      return s
    elseif k == "n" then
      local n = tonumber(v.s) + 0.0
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

local function short(c, x, p)
  return setmetatable({ c = c == 0 and 0 or c, x = x, p = p }, MT)
end

---@return any
local function overflow()
  return require("flatql.error").raise("ERROR", "value overflows decfloat format")
end

M.overflow = overflow

-- How many digits limbs have.
local function count(a)
  local n = #a
  return n == 0 and 0 or n * 7 - 7 + #format("%d", a[n])
end

local function shifted(a, n)
  return n > 0 and D.times(a, power(n)) or a
end

-- Limbs without their last n digits: the quotient, rounded half away from zero.
local function rounded(a, n)
  if n > count(a) then
    return {}
  end
  local unit = power(n)
  local q, r = divide(a, unit)
  return cmp(D.plus(r, r), unit) >= 0 and D.plus(q, { 1 }) or q
end

-- The value of these limbs, whatever their digits and exponent, at precision p.
---@return flatql.Decfloat
local function make(neg, a, x, p)
  local n, least = count(a), LEAST[p]
  if n > 0 then
    local drop = max(n - p, least - x)
    if drop > 0 then
      a, x = rounded(a, drop), x + drop
      n = count(a)
      if n > p then -- 9.99 to 10.0
        a, x, n = divide(a, { 10 }), x + 1, p
      end
    end
  end
  if n == 0 then
    return short(0, min(max(x, least), TOP[p]), p)
  elseif x + n - 1 > TOP[p] then
    return overflow()
  end
  if #a <= 3 and (a[3] or 0) <= 91 then
    local c = a[1] + (a[2] or 0) * 1e7 + (a[3] or 0) * 1e14
    if c <= MAXINT then
      return short(neg and -c or c, x, p)
    end
  end
  return setmetatable({ a = a, neg = neg, x = x, p = p }, MT)
end

-- A number's sign, limbs and exponent, exactly.
local function parts(v)
  local c, x = v, 0
  if type(v) ~= "number" then
    if getmetatable(v) == MT then
      if v.a then
        return v.neg, v.a, v.x
      end
      c, x = v.c, v.x
    else
      local b = v.b
      if b then
        return b.neg, b.int, -b.scale
      end
      c, x = v.c, -v.e
    end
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
  return neg, a, x
end

---Whether p is a precision the type has.
function M.precision(p)
  return TOP[p] ~= nil
end

---A number as a DECFLOAT(p), rounded to it when it has more digits.
---@param v number|flatql.Decimal|flatql.Decfloat
---@param p integer
---@return flatql.Decfloat
function M.from(v, p)
  if type(v) ~= "number" and getmetatable(v) == MT and v.p == p then
    return v --[[@as flatql.Decfloat]]
  end
  local c, e = v, 0
  if type(v) ~= "number" then
    c, e = v.c, v.x or -v.e
  end
  if c and e >= LOW and e <= HIGH then
    return short(c, e, p)
  end
  local neg, a, x = parts(v)
  return make(neg, a, x, p)
end

---A number's text (digits, a point, an exponent; no spaces) as a DECFLOAT(p), or nil when it is
---none.
---@param s string
---@param p integer
---@return flatql.Decfloat?
function M.parse(s, p)
  local sign, int, frac, exp = s:match("^([+-]?)(%d*)%.?(%d*)(.*)$")
  if #int + #frac == 0 or exp ~= "" and not exp:find("^[eE][+-]?%d+$") then
    return nil
  end
  if exp == "" and #int + #frac <= 15 then
    local c = tonumber(int .. frac) --[[@as number]]
    return short(sign == "-" and -c or c, -#frac, p)
  end
  local x = exp == "" and 0 or tonumber(exp:sub(2)) --[[@as number]]
  return make(sign == "-", D.limbs(((int .. frac):gsub("^0+", ""))), x - #frac, p)
end

---Its value as a decimal, exactly.
---@param v flatql.Decfloat
---@return flatql.Decimal
function M.decimal(v)
  if v.c and v.x <= 0 then
    return N.make(v.c, -v.x)
  end
  local neg, a, x = parts(v)
  if x > 0 then
    a, x = shifted(a, x), 0
  end
  return N.from_limbs({ neg = neg and #a > 0, int = a, scale = -x })
end

-- IEEE 754's (and General Decimal Arithmetic's) to-scientific-string: the digits with a point
-- where it stands among them or up to six zeros before them, else an exponent.
function text(v)
  local neg, a, x = parts(v)
  local s = digits_of(a)
  local first = #s + x - 1 -- the first digit's exponent
  if x > 0 or first < -6 then
    if #s > 1 then
      s = s:sub(1, 1) .. "." .. s:sub(2)
    end
    s = s .. format("E%+d", first)
  elseif x < 0 then
    if first < 0 then
      s = rep("0", -first) .. s
    end
    s = s:sub(1, #s + x) .. "." .. s:sub(#s + x + 1)
  end
  return neg and "-" .. s or s
end

---Compare two numbers exactly.
---@return integer -1, 0 or 1
function M.compare(v, w)
  if type(v) ~= "number" and type(w) ~= "number" and v.c and w.c and v.x and v.x == w.x then
    return v.c < w.c and -1 or (v.c > w.c and 1 or 0)
  end
  local na, a, xa = parts(v)
  local nb, b, xb = parts(w)
  if #a == 0 or #b == 0 then
    if #a == #b then
      return 0
    elseif #a == 0 then
      return nb and 1 or -1
    end
    return na and -1 or 1
  elseif na ~= nb then
    return na and -1 or 1
  end
  local more = na and -1 or 1
  local fa, fb = count(a) + xa, count(b) + xb
  if fa ~= fb then
    return fa > fb and more or -more
  end
  return cmp(shifted(a, xa - xb), shifted(b, xb - xa)) * more
end

---Whether it is 0.
function M.is_zero(v)
  return v.c == 0
end

-- The precision of an operation's result: 34 with a DECFLOAT(34), or with a decimal of more
-- than 16 digits (Db2's table; types.lua rounds a REAL's to it).
local function width(v)
  if type(v) == "number" then
    return 16
  elseif getmetatable(v) == MT then
    return v.p
  end
  return v.c and 16 or count(v.b.int) > 16 and 34 or 16
end

local function operands(v, w)
  local p = max(width(v), width(w))
  return M.from(v, p), M.from(w, p), p
end

local function sum(v, w, sign)
  local p
  v, w, p = operands(v, w)
  local c, d, xa, xb = v.c, w.c, v.x, w.x
  if c and d and xa >= LOW and xb >= LOW and xa <= HIGH and xb <= HIGH then
    local up, x = xa - xb, xa
    if up > 0 and up <= 15 then
      c, x = c * P[up], xb
    elseif up < 0 and up >= -15 then
      d = d * P[-up]
    end
    if up <= 15 and up >= -15 and c <= MAXINT and c >= -MAXINT and d <= MAXINT and d >= -MAXINT then
      local r = c + 0.0 + sign * d
      if r <= MAXINT and r >= -MAXINT then
        return short(r, x, p)
      end
    end
  end
  local na, a, nb, b
  na, a = parts(v)
  nb, b = parts(w)
  local x = min(xa, xb)
  a, b = shifted(a, xa - x), shifted(b, xb - x)
  if sign < 0 then
    nb = not nb
  end
  if na == nb then
    return make(na, D.plus(a, b), x, p)
  elseif cmp(a, b) >= 0 then
    return make(na, D.minus(a, b), x, p)
  end
  return make(nb, D.minus(b, a), x, p)
end

function M.add(v, w)
  return sum(v, w, 1)
end

function M.sub(v, w)
  return sum(v, w, -1)
end

function M.mul(v, w)
  local p
  v, w, p = operands(v, w)
  local x = v.x + w.x
  if v.c and w.c and x >= LOW and x <= HIGH then
    local r = (v.c + 0.0) * w.c
    if r <= MAXINT and r >= -MAXINT then
      return short(r, x, p)
    end
  end
  local na, a = parts(v)
  local nb, b = parts(w)
  return make(na ~= nb, D.times(a, b), x, p)
end

---v / w (w not zero) of any numbers, at precision p: an exact quotient with the digits it
---needs, those of v's and w's own scales kept.
function M.ratio(v, w, p)
  local na, a, xa = parts(v)
  local nb, b, xb = parts(w)
  local best = xa - xb
  if #a == 0 then
    return make(false, a, best, p)
  end
  local up = max(0, p + 1 + count(b) - count(a))
  local q, r = divide(shifted(a, up), b)
  local x = best - up
  if #r == 0 and up > 0 then
    local zeros = min(#digits_of(q):match("0*$"), up)
    if zeros > 0 then
      q, x = divide(q, power(zeros)), x + zeros
    end
  end
  return make(na ~= nb, q, x, p) -- (rounded by the digit after the last: what r adds is less)
end

---The square root of v (not negative), at its precision: an exact root with the digits it needs.
function M.sqrt(v)
  local _, a, x = parts(v)
  local p = v.p
  if #a == 0 then
    return make(false, a, floor(x / 2), p)
  end
  local up = max(0, 2 * (p + 1) - count(a))
  up = up + (x - up) % 2
  local n = shifted(a, up)
  local r = D.root(n)
  x = (x - up) / 2
  if up > 1 and cmp(D.times(r, r), n) == 0 then
    local zeros = min(#digits_of(r):match("0*$"), floor(up / 2))
    if zeros > 0 then
      r, x = divide(r, power(zeros)), x + zeros
    end
  end
  return make(false, r, x, p)
end

---v / w, w not zero.
function M.div(v, w)
  return M.ratio(operands(v, w))
end

---The remainder of v by w (not zero), of v's sign, exactly.
function M.mod(v, w)
  local p
  v, w, p = operands(v, w)
  local na, a, xa = parts(v)
  local _, b, xb = parts(w)
  local x = min(xa, xb)
  local _, r = divide(shifted(a, xa - x), shifted(b, xb - x))
  return make(na, r, x, p)
end

function M.negate(v)
  if v.c then
    return short(-v.c, v.x, v.p)
  end
  return setmetatable({ a = v.a, neg = not v.neg, x = v.x, p = v.p }, MT)
end

function M.abs(v)
  if (v.c or v.neg and -1 or 1) < 0 then
    return M.negate(v)
  end
  return v
end

-- v without the digits after the e-th behind the point, by way: "round" (halves away from
-- zero), "trunc", "floor" or "ceil"; one that has none stays as it is.
local function cut(v, e, way)
  local drop = -e - v.x
  if drop <= 0 then
    return v
  end
  local neg, a = parts(v)
  local q
  if way == "round" then
    q = rounded(a, drop)
  else
    local r = a
    q = {}
    if drop <= count(a) then
      q, r = divide(a, power(drop))
    end
    if #r > 0 and (way == "floor" and neg or way == "ceil" and not neg) then
      q = D.plus(q, { 1 })
    end
  end
  local x = -e
  if x > 0 and v.x <= 0 and count(q) + x <= v.p then -- 1250 to hundreds: 1300, not 1.3E+3
    q, x = shifted(q, x), 0
  end
  return make(neg, q, x, v.p)
end

---Rounded to e digits after the point (negative: tens, hundreds, ...).
function M.round(v, e)
  return cut(v, e, "round")
end

function M.trunc(v, e)
  return cut(v, e, "trunc")
end

function M.floor(v)
  return cut(v, 0, "floor")
end

function M.ceil(v)
  return cut(v, 0, "ceil")
end

---What T.key gives for it: that of the decimal of its value (numeric.lua key), and so that of
---the INTEGER or the REAL it equals.
---@return number|string
function M.key(v)
  local c, x = v.c, v.x
  if c == 0 then
    return 0
  elseif c and x == 0 then
    return c
  elseif c and x < 0 and x >= -22 and c < 1e15 and c > -1e15 then
    return c / tonumber("1e" .. -x)
  end
  local neg, a = parts(v)
  local s = digits_of(a)
  local significant = s:gsub("0+$", "")
  return N.digits_key(neg and "-" or "", significant, x + #s - #significant)
end

---The INTEGER it is, or nil when it has a fraction or is beyond +-(2^53-1).
---@return number?
function M.integer(v)
  local k = M.key(v)
  return type(k) == "number" and k == floor(k) and k <= MAXINT and k >= -MAXINT and k or nil
end

return M
