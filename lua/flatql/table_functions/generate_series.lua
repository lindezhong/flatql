-- generate_series(start [, stop [, step]]): the integers from start to stop (default
-- 4294967295) by step (default 1; 0 is 1; a negative one counts down), as SQLite's
-- ext/misc/series.c. A NULL argument gives no rows. Constraints of WHERE on value narrow
-- the range it walks (seriesFilter), so that generate_series(1) WHERE value < 10 ends.
local E = require("flatql.error")
local T = require("flatql.types")

local NULL = T.NULL
local floor, ceil = math.floor, math.ceil
local MAX = 9007199254740991 -- flatql's largest integer
local tointeger = rawget(math, "tointeger") --[[@as function?]] or function(v)
  return v
end

-- A constraint's bound as a number (integer or real), else nil (no narrowing).
local function num(v)
  local ty = T.typeof(v)
  if ty == "integer" then
    return v + 0, true
  elseif ty == "real" then
    return v.n, v.n == floor(v.n)
  elseif ty == "decimal" or ty == "decfloat" then
    local n = T.coerce(v, "INTEGER") --[[@as number?]]
    return n or v.n, n ~= nil
  end
  return nil
end

return {
  columns = { "value" },
  params = { "start", "stop", "step" },
  check = function(_, given)
    if not given[1] then
      E.raise("ERROR", 'first argument to "generate_series()" missing or unusable')
    end
  end,
  rows = function(ctx, args)
    for i = 1, 3 do
      if args[i] == NULL then
        return {}
      end
    end
    local start = T.intvalue(args[1]) + 0
    local stop = args[2] ~= nil and T.intvalue(args[2]) + 0 or 4294967295
    local step = args[3] ~= nil and T.intvalue(args[3]) + 0 or 1
    if step == 0 then
      step = 1
    end
    local lo, hi = -MAX, MAX
    local bounded = false
    for _, c in ipairs(ctx.constraints or {}) do
      if c.value == NULL then
        return {}
      end
      local r, whole = num(c.value)
      if r then
        local op = c.op
        if op == "=" then
          if not whole then
            return {}
          end
          lo, hi = math.max(lo, r), math.min(hi, r)
        elseif op == ">=" then
          lo = math.max(lo, ceil(r))
        elseif op == ">" then
          lo = math.max(lo, whole and r + 1 or ceil(r))
        elseif op == "<=" then
          hi = math.min(hi, floor(r))
        elseif op == "<" then
          hi = math.min(hi, whole and r - 1 or floor(r))
        end
        bounded = bounded or op == "=" or op == "<" or op == "<="
      end
    end
    if args[2] == nil and args[3] == nil and bounded then
      stop = MAX -- seriesFilter: no stop, a bound on value instead
    end
    local first, last, st, desc = start, stop, step, step < 0
    if desc then
      st = -step
      if first < last then
        return {}
      end
      if first > hi then
        first = first - ceil((first - hi) / st) * st
      end
      last = math.max(last, lo)
    else
      if first > last then
        return {}
      end
      if first < lo then
        first = first + ceil((lo - first) / st) * st
      end
      last = math.min(last, hi)
    end
    local v = first
    return function()
      if (desc and v < last) or (not desc and v > last) then
        return nil
      end
      local r = { tointeger(v), tointeger(start), tointeger(stop), tointeger(step) }
      v = desc and v - st or v + st
      return r
    end
  end,
}
