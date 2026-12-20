-- The ordered index type, the default (design 14.4, 16.13): every row of the index in a
-- list, by its key (each term by its collation, DESC reversed, NULL first as the
-- smallest value), then by its place in the table (ctx.less).
--
-- The list is kept sorted lazily: a write records the row added or removed, and the next
-- read applies them, a few one by one (binary search), many by a merge (each row of a
-- statement updating many rows would otherwise move the whole list). A row removed stays
-- in the list until removals are an eighth of it, a read leaving it out of what it gives:
-- rows deleted one at a time between reads (a foreign key's CASCADE) cost no move each.
local M = {
  unique = true,
  ordered = true,
  operators = { "=", "<", "<=", ">", ">=" },
}

local NULL = require("flatql.types").NULL

-- The first place in a list whose row is not before row.
local function lower_bound(list, row, lt)
  local lo, hi = 1, #list + 1
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    if lt(list[mid], row) then
      lo = mid + 1
    else
      hi = mid
    end
  end
  return lo
end

function M.build(ctx, rows)
  local list = {}
  for i, row in ipairs(rows) do
    list[i] = row
  end
  table.sort(list, ctx.less())
  return { list = list, nadds = 0, ndels = 0 }
end

function M.insert(_, s, row)
  local dels = s.dels
  if dels and dels[row] then
    dels[row] = nil -- still in the list
    s.ndels = s.ndels - 1
  else
    s.adds = s.adds or {}
    s.adds[row] = true
    s.nadds = s.nadds + 1
  end
end

function M.delete(_, s, row)
  local adds = s.adds
  if adds and adds[row] then
    adds[row] = nil
    s.nadds = s.nadds - 1
  else
    s.dels = s.dels or {}
    s.dels[row] = true
    s.ndels = s.ndels + 1
  end
end

-- Apply the writes recorded: all of them before the core numbers the rows again (all
-- true: a removed row then has no number to be ordered by), the additions and many
-- removals before a read.
function M.flush(ctx, s, all)
  local nadds, ndels = s.nadds, s.ndels
  if nadds == 0 and (ndels == 0 or (not all and ndels * 8 <= #s.list)) then
    return
  end
  local adds, dels = s.adds or {}, s.dels or {}
  s.adds, s.dels, s.nadds, s.ndels = nil, nil, 0, 0
  local list, lt = s.list, ctx.less()
  if nadds + ndels <= 16 then
    for row in pairs(dels) do
      local p = lower_bound(list, row, lt)
      if list[p] == row then
        table.remove(list, p)
      end
    end
    for row in pairs(adds) do
      table.insert(list, lower_bound(list, row, lt), row)
    end
    return
  end
  local new = {}
  for row in pairs(adds) do
    new[#new + 1] = row
  end
  table.sort(new, lt)
  local out, i, j, n = {}, 1, 1, 0
  local nl, nn = #list, #new
  while i <= nl or j <= nn do
    local a, b = list[i], new[j]
    if a ~= nil and dels[a] then
      i = i + 1
    elseif b == nil or (a ~= nil and lt(a, b)) then
      n = n + 1
      out[n] = a
      i = i + 1
    else
      n = n + 1
      out[n] = b
      j = j + 1
    end
  end
  s.list = out
end

-- scan's first..last, the rows removed and still in the list among them.
local function bounds(ctx, s, eq, range)
  M.flush(ctx, s)
  local list = s.list
  local n, desc, value, cmp = #eq, ctx.desc, ctx.value, ctx.compare
  -- The sign of a row against eq in the list's order.
  local function prefix(row)
    for i = 1, n do
      local c = cmp(value(row, i), eq[i], i)
      if c ~= 0 then
        return desc[i] and -c or c
      end
    end
    return 0
  end
  local before, after
  if range then
    local k = n + 1
    local lo, hi = range.lo, range.hi
    local function below(v) -- under the range in value order (NULL is)
      if v == NULL then
        return true
      end
      if lo == nil then
        return false
      end
      local c = cmp(v, lo, k)
      return c < 0 or (c == 0 and not range.lo_incl)
    end
    local function above(v)
      if hi == nil or v == NULL then
        return false
      end
      local c = cmp(v, hi, k)
      return c > 0 or (c == 0 and not range.hi_incl)
    end
    local d = desc[k]
    before = function(row)
      local p = prefix(row)
      if p ~= 0 then
        return p < 0
      end
      local v = value(row, k)
      if d then
        return above(v)
      end
      return below(v)
    end
    after = function(row)
      local p = prefix(row)
      if p ~= 0 then
        return p > 0
      end
      local v = value(row, k)
      if d then
        return below(v)
      end
      return above(v)
    end
  else
    before = function(row)
      return prefix(row) < 0
    end
    after = function(row)
      return prefix(row) > 0
    end
  end
  local function search(pred) -- the first place whose row is not pred (pred holds first)
    local lo, hi = 1, #list + 1
    while lo < hi do
      local mid = math.floor((lo + hi) / 2)
      if pred(list[mid]) then
        lo = mid + 1
      else
        hi = mid
      end
    end
    return lo
  end
  local first = search(before)
  local last = search(function(row)
    return not after(row)
  end) - 1
  return list, first, last
end

---The rows whose first #eq values are eq's (each may be NULL: IS) and, when range is
---given, whose next value is in it: { lo, lo_incl, hi, hi_incl } (lo or hi nil: no bound;
---NULL never in a range), as positions first..last of the list (empty when last <
---first), in the index's order.
function M.scan(ctx, s, eq, range)
  local list, first, last = bounds(ctx, s, eq, range)
  local dels = s.dels
  if s.ndels > 0 and dels then
    -- Rows removed still in the list: the range without them.
    for i = first, last do
      if dels[list[i]] then
        local out, m = {}, 0
        for j = first, last do
          local r = list[j]
          if not dels[r] then
            m = m + 1
            out[m] = r
          end
        end
        return out, 1, m
      end
    end
  end
  return list, first, last
end

---How many rows scan gives, about: rows removed and not yet out of the list are counted
---(the planner compares indexes by it, design 14.4).
function M.count(ctx, s, eq, range)
  local _, first, last = bounds(ctx, s, eq, range)
  return last >= first and last - first + 1 or 0
end

-- op "=": the rows of a key, or of its first values.
function M.lookup(ctx, s, _, vals)
  local list, first, last = M.scan(ctx, s, vals)
  local out = {}
  for i = first, last do
    out[#out + 1] = list[i]
  end
  return out
end

return M
