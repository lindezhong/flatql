-- covar_pop(Y, X) (9075-2 10.9): the population covariance of the rows where neither is NULL, as
-- PostgreSQL's (float.c float8_regr_accum: the Youngs-Cramer algorithm, in REALs whatever the
-- values are). NULL with no such row. The other functions of two arguments, corr and regr_*,
-- share the accumulator (acc). Y, the dependent variable, comes first.
local T = require("flatql.types")
local E = require("flatql.error")

local acc = {}

-- sx, sxx: the sum of the Xs and that of their squared differences from the mean, sy and syy of
-- the Ys, sxy that of the products of both; cx, cy: the value all Xs (Ys) had so far, else nil.
function acc.init()
  return { n = 0, sx = 0.0, sxx = 0.0, sy = 0.0, syy = 0.0, sxy = 0.0 }
end

local function real(name, x)
  if T.is_datetime(x) then
    E.raise("ERROR", "function %s(%s) does not exist", name, T.type_name(x))
  end
  local kind, v = T.numeric(x)
  if kind == "null" then
    return nil
  end
  return (kind == "dec" and v.n or v) + 0.0
end

function acc.step(st, name, y, x)
  local fy, fx = real(name, y), real(name, x)
  if not fy or not fx then
    return st
  end
  local before = st.n
  local n = before + 1
  st.n, st.sx, st.sy = n, st.sx + fx, st.sy + fy
  if before == 0 then
    st.cx, st.cy = fx, fy
    -- (0, or no number with an infinity)
    st.sxx, st.syy = fx - fx, fy - fy
    st.sxy = st.sxx + st.syy
    return st
  end
  st.cx, st.cy = fx == st.cx and fx or nil, fy == st.cy and fy or nil
  local dx, dy, scale = fx * n - st.sx, fy * n - st.sy, 1.0 / (n * before)
  -- With one value only, the sum of its differences stays exactly 0.
  if not st.cx then
    st.sxx = st.sxx + dx * dx * scale
  end
  if not st.cy then
    st.syy = st.syy + dy * dy * scale
  end
  if not st.cx and not st.cy then
    st.sxy = st.sxy + dx * dy * scale
  else
    st.sxy = st.sxy + (fx - fx) + (fy - fy)
  end
  return st
end

---value of the state, NULL when it is nil, no number, or of fewer than least rows.
function acc.final(st, least, value)
  local v = st.n >= least and value(st)
  return v and v == v and T.real(v) or T.NULL
end

local function value(st)
  return st.sxy / st.n
end

return {
  nargs = 2,
  acc = acc,
  no_distinct = true,
  init = acc.init,
  step = function(_, st, y, x)
    return acc.step(st, "covar_pop", y, x)
  end,
  final = function(_, st)
    return acc.final(st, 1, value)
  end,
}
