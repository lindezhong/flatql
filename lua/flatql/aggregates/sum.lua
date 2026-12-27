-- sum(X) (func.c sumStep / sumFinalize): integers add exactly, the sum kept as big * 2^53 +
-- isum (|isum| < 2^53), so that it does not depend on the rows' order; the result is an
-- INTEGER when the sum is within +-(2^53-1), else a decimal (SQLite raises "integer
-- overflow" at 2^63). Decimals add exactly too, beside the integers: the result is then a
-- decimal, of the largest scale among the values there are. A REAL operand switches to
-- Kahan-Babuska-Neumaier summation and a REAL result. NULL with no rows; booleans count as
-- 1 / 0 (design 13.10). A DECFLOAT adds as the decimal it is, and the sum is then a DECFLOAT(34),
-- rounded once, whatever the rows' order (of a REAL's sum too). Intervals add up to an interval
-- (PostgreSQL's interval_sum, exact); another date/time value has no sum. avg and total share the
-- accumulator (acc).
local T = require("flatql.types")
local N = require("flatql.numeric")
local F = require("flatql.decfloat")

local abs, huge = math.abs, math.huge
local MAXINT = T.MAXINT
local U = 2 ^ 53

-- kahanBabuskaNeumaierStep (func.c).
local function kbn(st, r)
  local s = st.rsum
  local t = s + r
  if abs(s) > abs(r) then
    st.rerr = st.rerr + ((s - t) + r)
  else
    st.rerr = st.rerr + ((r - t) + s)
  end
  st.rsum = t
end

-- An integer added to the exact sum (negated: one taken out). isum + v is exact once isum
-- moved by 2^53 against v's sign when they would pass the range together.
local function add(st, v)
  local i = st.isum
  if i > 0 and v > MAXINT - i then
    i, st.big = i - U, st.big + 1
  elseif i < 0 and v < -MAXINT - i then
    i, st.big = i + U, st.big - 1
  end
  st.isum = i + v
end

-- The exact sum as an integer, when it is within the range; else nil.
local function exact(st)
  local b, i = st.big, st.isum
  if b == 0 or (b == 1 and i < 0) or (b == -1 and i > 0) then
    return b * U + i
  end
  return nil
end

-- The exact sum as a decimal: the integers' and the decimals', at the largest scale of one.
local function decimal(st)
  local sum = N.add(N.mul(st.big, U), st.isum)
  if st.dsum then
    sum = N.add(sum, st.dsum)
    local e = 0
    for scale, count in pairs(st.scales) do
      e = count > 0 and scale > e and scale or e
    end
    sum = N.round(sum, e)
  end
  return sum
end

-- A decimal added (sign 1) or taken out (-1).
local function add_decimal(st, v, sign)
  if not st.dsum then
    st.dsum, st.scales = N.make(0, 0), {}
  end
  st.dsum = (sign > 0 and N.add or N.sub)(st.dsum, v)
  st.scales[v.e] = (st.scales[v.e] or 0) + sign
  st.decimals = (st.decimals or 0) + sign
end

local acc = {}

function acc.init()
  return { cnt = 0, isum = 0, big = 0, approx = false, rsum = 0.0, rerr = 0.0 }
end

-- An interval added (sign 1) or taken out (-1); a number after one, or another date/time
-- value, is an error as PostgreSQL's.
local function interval_step(st, x, sign, name)
  local dt = require("flatql.datetime")
  if x.k ~= "interval" or (st.cnt > 0 and not st.iv) then
    require("flatql.error").raise(
      "ERROR",
      "function %s(%s) does not exist",
      name or "sum",
      T.type_name(x)
    )
  end
  st.iv = st.iv and dt.add_intervals(st.iv, x, sign) or x
  st.cnt = st.cnt + sign
  return st
end
acc.interval_step = interval_step

function acc.step(st, x)
  if T.is_datetime(x) then
    return interval_step(st, x, 1)
  elseif st.iv and x ~= T.NULL then
    require("flatql.error").raise("ERROR", "function sum(%s) does not exist", T.type_name(x))
  end
  local kind, v = T.numeric(x)
  if kind == "null" then
    return st
  end
  st.cnt = st.cnt + 1
  if T.is_decfloat(x) then
    st.decfloats = (st.decfloats or 0) + 1
  end
  if not st.approx then
    if kind == "int" then
      add(st, v)
      return st
    elseif kind == "dec" then
      add_decimal(st, v, 1)
      return st
    end
    -- kahanBabuskaNeumaierInit with the integers' sum.
    st.approx, st.rsum, st.rerr = true, st.big * U + 0.0, 0.0
    kbn(st, st.isum + 0.0)
    if st.dsum then
      kbn(st, st.dsum.n)
    end
  end
  kbn(st, (kind == "dec" and v.n or v) + 0.0)
  return st
end

-- A value leaving a window's frame (func.c sumInverse): exact for a sum of integers; after
-- a REAL, nil, the frame summed anew (SQLite goes on with the approximate sum, whose result
-- then depends on the rows that left).
function acc.inverse(st, x)
  if T.is_datetime(x) then
    return interval_step(st, x, -1)
  end
  local kind, v = T.numeric(x)
  if kind == "null" then
    return st
  elseif st.approx then
    return nil
  end
  st.cnt = st.cnt - 1
  if T.is_decfloat(x) then
    st.decfloats = st.decfloats - 1
  end
  if kind == "dec" then
    add_decimal(st, v, -1)
  else
    add(st, -v)
  end
  return st
end

-- The sum as an INTEGER or a decimal, nil when a REAL is among the values.
function acc.exact(st)
  if st.approx then
    return nil
  elseif st.decimals and st.decimals > 0 then
    return decimal(st)
  end
  return exact(st) or decimal(st)
end

-- With DECFLOATs among the values: the sum over n as a DECFLOAT(34), else nil.
function acc.decfloat(st, n)
  if (st.decfloats or 0) == 0 then
    return nil
  end
  local value = st.approx and acc.value(st)
  if value ~= value then
    return T.NULL
  end
  local sum = value and T.shortest(value) or decimal(st)
  return n and F.ratio(sum, n, 34) or F.from(sum, 34)
end

-- The sum as a double, the nearest to it (sumFinalize, avgFinalize, totalFinalize).
function acc.value(st)
  if not st.approx then
    if st.dsum then
      return decimal(st).n
    end
    return st.big * U + st.isum + 0.0
  end
  local e = st.rerr
  if e ~= e or e == huge or e == -huge then
    return st.rsum
  end
  return st.rsum + e
end

-- A result as a REAL: of infinities of both signs there is none, NULL (as SQLite's
-- sqlite3VdbeMemSetDouble has a NaN, and as inf - inf is).
function acc.real(v)
  return v == v and T.real(v) or T.NULL
end

return {
  nargs = 1,
  acc = acc,
  init = acc.init,
  step = function(_, st, x)
    return acc.step(st, x)
  end,
  inverse = function(_, st, x)
    return acc.inverse(st, x)
  end,
  final = function(_, st)
    if st.cnt == 0 then
      return T.NULL
    elseif st.iv then
      return st.iv
    end
    return acc.decfloat(st) or acc.exact(st) or acc.real(acc.value(st))
  end,
}
