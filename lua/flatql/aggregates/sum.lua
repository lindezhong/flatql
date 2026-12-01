-- sum(X) (func.c sumStep / sumFinalize): integers add exactly while the sum stays within
-- +-(2^53-1); a REAL operand, or a sum beyond the range, switches to Kahan-Babuska-Neumaier
-- summation and a REAL result (SQLite raises "integer overflow" at 2^63 instead; flatql
-- turns results beyond its range into REALs, design 13.2). NULL with no rows; booleans
-- count as 1 / 0 (design 13.10). avg and total share the accumulator (acc).
local T = require("flatql.types")

local abs, huge = math.abs, math.huge
local MAXINT = T.MAXINT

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

local acc = {}

function acc.init()
  return { cnt = 0, isum = 0, approx = false, rsum = 0.0, rerr = 0.0 }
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
      local s = st.isum + v
      if s <= MAXINT and s >= -MAXINT then
        st.isum = s
        return st
      end
    end
    st.approx, st.rsum, st.rerr = true, st.isum + 0.0, 0.0
  end
  kbn(st, v + 0.0)
  return st
end

-- The sum as a double (sumFinalize, avgFinalize, totalFinalize).
function acc.value(st)
  if not st.approx then
    return st.isum + 0.0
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
  final = function(_, st)
    if st.cnt == 0 then
      return T.NULL
    elseif st.approx then
      return T.real(acc.value(st))
    end
    return st.isum
  end,
}
