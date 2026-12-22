-- percentile(Y, P) (func.c percentStep / percentCompute, SQLITE_ENABLE_PERCENTILE): the
-- value at P percent of the non-NULL Ys in order, a REAL, by straight lines between
-- neighbours: at P * (N - 1) / 100. P must be a number from 0 to 100, the same (within
-- 0.001) on every row; a Y that is not a number (text, a blob) or is infinite is an error.
-- NULL with no values. The family shares acc: median(Y) is P 50, percentile_cont(Y, P)
-- takes P from 0 to 1, percentile_disc(Y, P) gives one of the Ys. ctx.opts.desc: WITHIN GROUP
-- (ORDER BY Y DESC), P counted from the largest.
-- The state keeps the Ys, sorted once a result or a window's inverse needs them so.
local E = require("flatql.error")
local T = require("flatql.types")
local N = require("flatql.numeric")
local mathfn = require("flatql.mathfn")

local NULL, huge, floor, sort = T.NULL, math.huge, math.floor, table.sort

local acc = {}

function acc.init()
  return { n = 0, sorted = true }
end

-- Where y is in st (sorted), or would go (percentBinarySearch); exact: -1 when absent.
local function search(st, y, exact)
  local lo, hi = 1, st.n
  while hi >= lo do
    local mid = floor((lo + hi) / 2)
    local x = st[mid]
    if x < y then
      lo = mid + 1
    elseif x > y then
      hi = mid - 1
    else
      return mid
    end
  end
  return exact and -1 or lo
end

local function sorted(st)
  if not st.sorted then
    sort(st) -- st[1..n]: the hash part holds n and the flags
    st.sorted = true
  end
end

-- A Y as a double, or nil to skip it (NULL); raises for one that is not a number.
local function value(name, y)
  local t = type(y)
  if t == "number" then
    return y + 0.0
  elseif t == "boolean" then
    return y and 1.0 or 0.0 -- booleans count as 1 / 0 (design 13.10)
  elseif y == NULL then
    return nil
  elseif T.is_real(y) or T.is_decimal(y) then
    local r = y.n
    if r == huge or r == -huge then
      E.raise("ERROR", "Inf input to %s()", name)
    end
    return r
  end
  E.raise("ERROR", "input to %s() is not numeric", name)
end

---A row: P as a fraction from 0 to 1 is pct / scale (scale 100 for percentile, else 1;
---median passes 0.5 with scale nil).
function acc.step(st, name, y, pct, scale)
  local frac = pct
  if scale then
    local k, p = mathfn.number(pct)
    frac = p / scale
    if not k or frac < 0 or frac > 1 then
      E.raise("ERROR", "the fraction argument to %s() is not between 0.0 and %.1f", name, scale)
    end
  end
  local was = st.frac
  if not was then
    st.frac, st.p = frac, pct
  elseif frac - was < -0.001 or frac - was > 0.001 then -- percentSameValue's a - b
    E.raise("ERROR", "the fraction argument to %s() is not the same for all input rows", name)
  end
  local v = value(name, y)
  if not v then
    return st
  end
  st.any = true
  local n = st.n
  if n == 0 or not st.sorted or v >= st[n] then
    st[n + 1] = v
  elseif st.keep then
    table.insert(st, search(st, v, false), v)
  else
    st[n + 1] = v
    st.sorted = false
  end
  st.n = n + 1
  return st
end

-- A row leaving a window's frame (percentInverse): the Ys it put in taken out.
function acc.inverse(st, y)
  local t = type(y)
  local v
  if t == "number" then
    v = y + 0.0
  elseif t == "boolean" then
    v = y and 1.0 or 0.0
  elseif (T.is_real(y) or T.is_decimal(y)) and y.n ~= huge and y.n ~= -huge then
    v = y.n
  else
    return st -- NULL, or what step refused
  end
  sorted(st)
  st.keep = true
  local i = search(st, v, true)
  if i > 0 then
    table.remove(st, i)
    st.n = st.n - 1
  end
  return st
end

-- Which of n values percentile_disc gives: the first whose CUME_DIST (its place / n) is not
-- below P (9075-2 10.9, GR 9 b ii; SQLite takes the one before a place between two). P as it
-- was written, since 0.07 * 100 is above 7 in doubles.
local function place(p, n)
  p = T.is_decimal(p) and p or T.coerce(T.numeric_affinity(p), "DECIMAL")
  ---@cast p flatql.Decimal
  local k = N.integer(N.ceil(N.mul(p, n)))
  return k and k > 1 and k or 1
end

-- The result (percentCompute): NULL without values; discrete: one of the values (place), else
-- on the line between the two around the fraction's place.
function acc.final(ctx, st, discrete)
  local n = st.n
  if not st.any or n == 0 then
    return NULL
  end
  sorted(st)
  st.keep = true
  local desc = ctx.opts and ctx.opts.desc
  if discrete then
    local k = place(st.p, n)
    return T.real(st[desc and n + 1 - k or k])
  end
  local ix = st.frac * (n - 1)
  local i1 = floor(ix)
  local v1 = st[desc and n - i1 or i1 + 1]
  local i2 = (ix == i1 or i1 == n - 1) and i1 or i1 + 1
  local v2 = st[desc and n - i2 or i2 + 1]
  return T.real(v1 + (v2 - v1) * (ix - i1))
end

return {
  nargs = 2,
  acc = acc,
  init = acc.init,
  step = function(_, st, y, p)
    return acc.step(st, "percentile", y, p, 100)
  end,
  inverse = function(_, st, y)
    return acc.inverse(st, y)
  end,
  final = function(ctx, st)
    return acc.final(ctx, st, false)
  end,
}
