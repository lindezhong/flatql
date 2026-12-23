-- SQLite's math functions (func.c, SQLITE_ENABLE_MATH_FUNCTIONS, which every build of its
-- own command line has): the shared parts of functions/ceil.lua ... functions/pi.lua.
-- An argument counts when sqlite3_value_numeric_type makes it a number: an INTEGER, a
-- REAL, a BOOLEAN (1 / 0), text that is a number all of it (' 4 ', '1e3'); anything else
-- (NULL, other text, a blob) gives NULL. A result is a REAL from the C library's function
-- where Lua has it, else computed here (below). An argument the function is not defined for
-- (SQLite: NULL) is an error, as in the standard, in PostgreSQL's words.
local E = require("flatql.error")
local T = require("flatql.types")

-- math.log(x, base) and math.atan(y, x) of Lua 5.2+ (the language server checks for 5.1).
local logb = math.log --[[@as fun(x: number, base: number): number]]
local atan_yx = math.atan --[[@as fun(y: number, x: number): number]]

local M = {}

local NULL, real = T.NULL, T.real
local floor, huge, log, sqrt, exp, frexp =
  math.floor, math.huge, math.log, math.sqrt, math.exp, math.frexp

---An argument as sqlite3_value_numeric_type has it: "int" or "real" and its value, or nil
---(and 0).
---@param v flatql.Value
---@return "int"|"real"|nil kind, number value
function M.number(v)
  local t = type(v)
  if t == "number" then
    return "int", v
  elseif t == "boolean" then
    return "int", v and 1 or 0
  elseif T.is_boxed(v) then
    return "real", T.is_decfloat(v) and T.to_double(v --[[@as flatql.Decfloat]]) or v.n
  elseif t == "string" then
    local n = T.numeric_affinity(v)
    if type(n) == "number" then
      return "int", n
    elseif T.is_boxed(n) then
      return "real", n.n
    end
  end
  return nil, 0
end

local number = M.number

---A double as a result; a NaN is an argument outside the function's domain.
local function result(x)
  if x ~= x then
    E.raise("ERROR", "input is out of range")
  end
  return real(x) -- -0.0 as 0.0 (types.lua)
end
M.result = result

---The fn of a function of one number (math1Func).
---@param f fun(x: number): number
function M.unary(f)
  return function(_, a)
    local k, x = number(a)
    if not k then
      return NULL
    end
    return result(f(x + 0.0))
  end
end

---The fn of a function of two numbers (math2Func).
---@param f fun(x: number, y: number): number
function M.binary(f)
  return function(_, a, b)
    local k, x = number(a)
    if not k then
      return NULL
    end
    local k2, y = number(b)
    if not k2 then
      return NULL
    end
    return result(f(x + 0.0, y + 0.0))
  end
end

-- floor, ceil and trunc of a double as C's, but for a zero's sign: flatql has no -0.0
-- (types.lua arith), so ceil(-0.5) is 0.0 (SQLite's -0.0 shows as 0.0 too).
local function cfloor(x)
  if x ~= x or x >= 4503599627370496 or x <= -4503599627370496 then
    return x -- NaN, an infinity, or no fraction
  end
  return floor(x) + 0.0
end
M.floor = cfloor

function M.ceil(x)
  return -cfloor(-x)
end

function M.trunc(x)
  if x < 0 then
    return M.ceil(x)
  end
  return cfloor(x)
end

---The fn of ceil / ceiling / floor / trunc (ceilingFunc): an INTEGER stays as it is, a
---REAL is f of it, a REAL, a decimal exact(it, 0), a DECFLOAT decfloat(it, 0).
---@param f fun(x: number): number
---@param exact fun(v: flatql.Decimal, e: integer): flatql.Decimal
---@param decfloat fun(v: flatql.Decfloat, e: integer): flatql.Decfloat
function M.rounding(f, exact, decfloat)
  return function(_, a)
    if T.is_decimal(a) then
      return exact(a, 0)
    elseif T.is_decfloat(a) then
      return decfloat(a, 0)
    end
    local k, x = number(a)
    if k == "int" then
      return x
    elseif k == "real" then
      return real(f(x)) -- real() makes -0.0 0.0
    end
    return NULL
  end
end

-- The functions the C library has and some Lua does not: theirs where Lua has them
-- (math.log10 ... math.cosh of 5.1, LuaJIT, and 5.3 / 5.4 built with LUA_COMPAT_MATHLIB),
-- else computed. The computed ones are within an ulp or two of the C library's, so may
-- differ from SQLite's results in the last digit.
local fallback = {}
M.fallback = fallback -- for the specs

-- log1p (Goldberg, "What every computer scientist should know about floating-point
-- arithmetic", theorem 4): log(u) * x / (u - 1) with u = 1 + x is within a few ulps.
function fallback.log1p(x)
  local u = 1 + x
  if u == 1 then
    return x
  elseif u == huge then
    return huge
  end
  return log(u) * x / (u - 1)
end
local log1p = fallback.log1p

-- expm1 the same way: (e^x - 1) * x / log(e^x) with e^x rounded.
local function expm1(x)
  local u = exp(x)
  if u == 1 then
    return x
  end
  local um = u - 1
  if um == -1 then
    return -1
  elseif u == huge then
    return huge
  end
  return um * x / log(u)
end

function fallback.sinh(x)
  if x ~= x or x == huge or x == -huge then
    return x
  end
  local a = x < 0 and -x or x
  local r
  if a < 22 then
    local e = expm1(a) -- sinh = (e + e / (e + 1)) / 2 with e = e^a - 1
    r = (e + e / (e + 1)) / 2
  else
    r = exp(a / 2) / 2 * exp(a / 2)
  end
  return x < 0 and -r or r
end

function fallback.cosh(x)
  local a = x < 0 and -x or x
  if a < 22 then
    local e = exp(a)
    return (e + 1 / e) / 2
  end
  return exp(a / 2) / 2 * exp(a / 2)
end

function fallback.tanh(x)
  if x ~= x then
    return x
  end
  local a = x < 0 and -x or x
  local r
  if a >= 22 then
    r = 1.0
  else
    local e = expm1(2 * a) -- tanh = e / (e + 2) with e = e^2a - 1
    r = e / (e + 2)
  end
  return x < 0 and -r or r
end

function fallback.log10(x)
  return logb(x, 10)
end

function fallback.atan2(y, x)
  return atan_yx(y, x)
end

function fallback.pow(x, y)
  return x ^ y
end

local LN2 = log(2)

-- log2: Lua 5.2+'s math.log(x, 2) is C's log2; on 5.1 and LuaJIT, the exponent (frexp)
-- plus log2 of the mantissa, exact for a power of two.
local C_LOG2 = _VERSION ~= "Lua 5.1"
local function log2(x)
  if C_LOG2 then
    return logb(x, 2)
  elseif x > 0 and x < huge then
    local m, e = frexp(x) -- x = 2m * 2^(e - 1), 2m in [1, 2): the integer part exact
    return (e - 1) + log(2 * m) / LN2
  end
  return log(x) / LN2
end
M.log2 = log2

-- acosh, asinh, atanh: no Lua has them (glibc's formulas, with log1p).
function M.acosh(x)
  if x < 1 then
    return 0 / 0
  elseif x > 268435456 then -- 2^28: sqrt(x^2 - 1) is x
    return log(x) + LN2
  end
  local t = x - 1
  return log1p(t + sqrt(t * (x + 1)))
end

function M.asinh(x)
  if x ~= x or x == huge or x == -huge then
    return x
  end
  local a = x < 0 and -x or x
  local r
  if a > 268435456 then
    r = log(a) + LN2
  elseif a < 3.7252902984e-09 then -- 2^-28: asinh(x) is x
    return x
  else
    r = log1p(a + a * a / (1 + sqrt(1 + a * a)))
  end
  return x < 0 and -r or r
end

function M.atanh(x)
  local a = x < 0 and -x or x
  if a > 1 then
    return 0 / 0
  end
  local r = 0.5 * log1p(2 * a / (1 - a))
  return x < 0 and -r or r
end

---@param x number
---@return number
function M.sqrt(x)
  if x < 0 then
    E.raise("ERROR", "cannot take square root of a negative number")
  end
  return sqrt(x)
end

function M.power(x, y)
  if x == 0 and y < 0 then
    E.raise("ERROR", "zero raised to a negative power is undefined")
  elseif x < 0 and x > -huge and y ~= cfloor(y) then
    E.raise("ERROR", "a negative number raised to a non-integer power yields a complex result")
  end
  return M.pow(x, y)
end

function M.mod(x, y)
  if y == 0 then
    E.raise("ERROR", "division by zero")
  end
  return math.fmod(x, y)
end

-- What a logarithm is taken of.
local function above_zero(x)
  if x <= 0 then
    local what = x == 0 and "zero" or "a negative number"
    E.raise("ERROR", "cannot take logarithm of %s", what)
  end
end

---The fn of ln / log10 / log2 / log (logFunc): f of a number above 0, a REAL; with a second
---argument, log(B, X): ln(X) / ln(B).
---@param f fun(x: number): number
function M.logarithm(f)
  return function(_, a, b)
    local k, x = number(a)
    if not k then
      return NULL
    end
    if b == nil then
      above_zero(x)
      return result(f(x + 0.0))
    end
    local k2, y = number(b)
    if not k2 then
      return NULL
    end
    above_zero(x)
    above_zero(y)
    local base = log(x)
    if base == 0 then
      E.raise("ERROR", "division by zero")
    end
    return result(log(y) / base)
  end
end

M.sinh = math.sinh or fallback.sinh
M.cosh = math.cosh or fallback.cosh
M.tanh = math.tanh or fallback.tanh
M.log10 = math.log10 or fallback.log10
M.atan2 = math.atan2 or fallback.atan2
M.pow = rawget(math, "pow") or fallback.pow -- 5.1, LuaJIT, 5.3 / 5.4 with the compat

return M
