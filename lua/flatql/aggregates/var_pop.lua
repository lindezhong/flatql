-- var_pop(X) (9075-2 10.9): the population variance, (S2 - S1*S1/N) / N with the sums of the N
-- non-NULL values and of their squares. As PostgreSQL's (numeric.c numeric_stddev_internal,
-- float.c float8_accum): of INTEGERs and decimals the sums are exact and the result a decimal
-- with the digits a quotient has; with a REAL among them it is a REAL, by the Youngs-Cramer
-- algorithm; with a DECFLOAT, a DECFLOAT(34). NULL with no value. var_samp, stddev_pop and
-- stddev_samp share the accumulator (acc).
local T = require("flatql.types")
local N = require("flatql.numeric")
local F = require("flatql.decfloat")
local E = require("flatql.error")
local sum = require("flatql.aggregates.sum").acc

local sqrt = math.sqrt

local acc = {}

-- n, one, two: the count, sum.lua's sums of the values and of their squares while they are
-- exact; then fn, fx, fxx: the count, the sum and the sum of squared differences, of REALs.
function acc.init()
  return { n = 0, one = sum.init(), two = sum.init() }
end

local function square(v)
  if type(v) == "number" and v < 9e7 and v > -9e7 then
    return v * v
  end
  return N.mul(v, v)
end

-- N * S2 - S1 * S1, exact.
local function numerator(st)
  local s1 = sum.exact(st.one)
  return N.sub(N.mul(st.n, sum.exact(st.two)), N.mul(s1, s1))
end

local function add_real(st, x)
  local before = st.fn
  local n, s = before + 1, st.fx + x
  if before > 0 then
    local d = x * n - s
    st.fxx = st.fxx + d * d / (n * before)
  elseif x - x ~= 0 then -- an infinity: no variance
    st.fxx = x - x
  end
  st.fn, st.fx = n, s
end

function acc.step(st, name, x)
  if T.is_datetime(x) then
    E.raise("ERROR", "function %s(%s) does not exist", name, T.type_name(x))
  end
  local kind, v = T.numeric(x)
  if kind == "null" then
    return st
  elseif not st.fn and kind ~= "int" and kind ~= "dec" then
    st.fn, st.fx, st.fxx = st.n, 0.0, 0.0
    if st.n > 0 then
      st.fx, st.fxx = sum.value(st.one), N.div(numerator(st), st.n).n
    end
  end
  if st.fn then
    add_real(st, (kind == "dec" and v.n or v) + 0.0)
    return st
  end
  st.n = st.n + 1
  sum.step(st.one, x)
  sum.step(st.two, square(v))
  return st
end

-- A value leaving a window's frame: exact, else nil, the frame computed anew.
function acc.inverse(st, x)
  local kind, v = T.numeric(x)
  if kind == "null" then
    return st
  elseif st.fn then
    return nil
  end
  st.n = st.n - 1
  sum.inverse(st.one, x)
  sum.inverse(st.two, square(v))
  return st
end

---The variance, or with root the standard deviation, of the values (less 1: of a sample).
function acc.final(st, less, root)
  local n = st.fn or st.n
  if n <= less then
    return T.NULL
  elseif st.fn then
    local v = st.fxx / (n - less)
    if v ~= v then -- of an infinity
      return T.NULL
    end
    return T.real(root and sqrt(v) or v)
  end
  local num, den = numerator(st), N.mul(n, n - less)
  if (st.one.decfloats or 0) > 0 then
    local v = F.ratio(num, den, 34)
    return root and F.sqrt(v) or v
  elseif N.is_zero(num) then
    return N.make(0, 0)
  end
  local v = N.div(num, den)
  return root and N.sqrt(v, v.e) or v
end

return {
  nargs = 1,
  acc = acc,
  no_distinct = true,
  init = acc.init,
  step = function(_, st, x)
    return acc.step(st, "var_pop", x)
  end,
  inverse = function(_, st, x)
    return acc.inverse(st, x)
  end,
  final = function(_, st)
    return acc.final(st, 0)
  end,
}
