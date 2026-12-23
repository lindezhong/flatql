-- percentile_disc(Y, P), the standard's percentile_disc(P) WITHIN GROUP (ORDER BY Y): the
-- first of the non-NULL Ys in order at or past the fraction P (0 to 1) of them, as it is
-- (9075-2 10.9: MIN of them, or MAX with DESC): a number, a text, a date. SQLite's
-- (SQLITE_ENABLE_PERCENTILE) is of numbers only, a REAL, and the one before when P is
-- between two.
-- The state keeps the Ys, equal ones as they came, sorted once a result or a window's
-- inverse needs them so.
local T = require("flatql.types")
local N = require("flatql.numeric")
local acc = require("flatql.aggregates.percentile").acc
local sort = require("flatql.sort").sort

local NULL, floor = T.NULL, math.floor

local function less(a, b, collate)
  if type(a) == "number" and type(b) == "number" then
    return a < b
  end
  return T.compare(a, b, collate) < 0
end

-- The place after the values of st (sorted) below y, and after those equal to it.
local function after(st, y, collate, equal)
  local lo, hi = 1, st.n
  while hi >= lo do
    local mid = floor((lo + hi) / 2)
    local below
    if equal then
      below = not less(y, st[mid], collate)
    else
      below = less(st[mid], y, collate)
    end
    if below then
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  return lo
end

local function sorted(ctx, st)
  if not st.sorted then
    local collate = ctx.collate
    sort(st, function(a, b)
      return T.compare(a, b, collate)
    end)
    st.sorted = true
  end
end

-- Which of n values: the first whose CUME_DIST (its place / n) is not below P (9075-2 10.9,
-- GR 9 b ii). P as it was written, since 0.07 * 100 is above 7 in doubles.
local function place(p, n)
  p = T.is_decimal(p) and p or T.coerce(T.numeric_affinity(p), "DECIMAL")
  ---@cast p flatql.Decimal
  local k = N.integer(N.ceil(N.mul(p, n)))
  return k and k > 1 and k or 1
end

return {
  nargs = 2,
  init = acc.init,
  step = function(ctx, st, y, p)
    acc.fraction(st, "percentile_disc", p, 1)
    if y == NULL then
      return st
    end
    local n = st.n
    if n == 0 or not st.sorted or not less(y, st[n], ctx.collate) then
      st[n + 1] = y
    elseif st.keep then
      table.insert(st, after(st, y, ctx.collate, true), y)
    else
      st[n + 1] = y
      st.sorted = false
    end
    st.n = n + 1
    return st
  end,
  -- A row leaving a window's frame: of equal values the first came first, and leaves first.
  inverse = function(ctx, st, y)
    if y == NULL then
      return st
    end
    sorted(ctx, st)
    st.keep = true
    table.remove(st, after(st, y, ctx.collate, false))
    st.n = st.n - 1
    return st
  end,
  final = function(ctx, st)
    local n = st.n
    if n == 0 then
      return NULL
    end
    sorted(ctx, st)
    st.keep = true
    local k = place(st.p, n)
    return st[ctx.opts and ctx.opts.desc and n + 1 - k or k]
  end,
}
