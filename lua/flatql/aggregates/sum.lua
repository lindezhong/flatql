-- sum(X) (func.c sumStep / sumFinalize): integers add exactly, the sum kept as big * 2^53 +
-- isum (|isum| < 2^53), so that it does not depend on the rows' order; the result is an
-- INTEGER when the sum is within +-(2^53-1), else the REAL nearest to it (SQLite raises
-- "integer overflow" at 2^63; flatql turns results beyond its range into REALs, design
-- 13.2). A REAL operand switches to Kahan-Babuska-Neumaier summation and a REAL result.
-- NULL with no rows; booleans count as 1 / 0 (design 13.10). avg and total share the
-- accumulator (acc).
local T = require("flatql.types")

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

local acc = {}

function acc.init()
  return { cnt = 0, isum = 0, big = 0, approx = false, rsum = 0.0, rerr = 0.0 }
end

function acc.step(st, x)
  local kind, v = T.numeric(x)
  if kind == "null" then
    return st
  end
  ---@cast v number
  st.cnt = st.cnt + 1
  if not st.approx then
    if kind == "int" then
      add(st, v)
      return st
    end
    -- kahanBabuskaNeumaierInit with the integers' sum.
    st.approx, st.rsum, st.rerr = true, st.big * U + 0.0, 0.0
    kbn(st, st.isum + 0.0)
  end
  kbn(st, v + 0.0)
  return st
end

-- A value leaving a window's frame (func.c sumInverse): exact for a sum of integers; after
-- a REAL, nil, the frame summed anew (SQLite goes on with the approximate sum, whose result
-- then depends on the rows that left).
function acc.inverse(st, x)
  local kind, v = T.numeric(x)
  if kind == "null" then
    return st
  elseif st.approx then
    return nil
  end
  ---@cast v number
  st.cnt = st.cnt - 1
  add(st, -v)
  return st
end

-- The sum as a double, the nearest to it (sumFinalize, avgFinalize, totalFinalize).
function acc.value(st)
  if not st.approx then
    return st.big * U + st.isum + 0.0
  end
  local e = st.rerr
  if e ~= e or e == huge or e == -huge then
    return st.rsum
  end
  return st.rsum + e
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
    elseif not st.approx then
      local n = exact(st)
      if n then
        return n
      end
    end
    return T.real(acc.value(st))
  end,
}
