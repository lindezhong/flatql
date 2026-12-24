-- Multisets (the standard's S271, S275; 9075-2 4.10): the values of the types T MULTISET, and
-- what compares and combines them. A value is an array's (array.lua, which has its text, its
-- conversions and its storing) with the metatable types.MULTISET_MT. Its elements have an order
-- only for show: the one they came in.
--
-- Elements are matched by their keys (types.key), in linear time; date/time values that are left
-- also as they compare (9075-2 8.2: a DATE and a TIMESTAMP may be equal). A NULL element equals
-- nothing for certain, so it makes = and SUBMULTISET unknown where another element could have been
-- its partner; the set operators take NULLs as one value, as queries do.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local arrays = require("flatql.array")

local NULL, MT = T.NULL, T.MULTISET_MT
local concat = table.concat

---An error: what compares the elements of multisets does not compare arrays or multisets (9075-2
---9.13 SR 3).
---@param of string? the elements' type
function M.not_grouped(of)
  local name = of and T.collection_name(of .. " MULTISET") or "collections"
  E.raise("ERROR", "the elements of type %s cannot be compared: they are collections", name)
end

-- The key of an element: a string.
local function key_of(v, x)
  if type(x) == "table" and T.is_collection(x) then
    M.not_grouped(v.t)
  end
  return T.tuple_key({ x }, 1)
end

-- How many times each value is in a multiset: by key; NULLs apart.
local function counted(v)
  local counts, nulls = {}, 0
  for i = 1, v.n do
    local x = v[i]
    if x == NULL then
      nulls = nulls + 1
    else
      local k = key_of(v, x)
      counts[k] = (counts[k] or 0) + 1
    end
  end
  return counts, nulls
end

-- Pair the elements of a, NULLs apart, with equal ones of b, each once: how many of a have no
-- partner, then how many NULLs a and b have.
local function match(a, b)
  local counts, nulls = counted(b)
  local rest, na = {}, 0
  for i = 1, a.n do
    local x = a[i]
    if x == NULL then
      na = na + 1
    else
      local k = key_of(a, x)
      if (counts[k] or 0) > 0 then
        counts[k] = counts[k] - 1
      else
        rest[#rest + 1] = x
      end
    end
  end
  local left = #rest
  if left == 0 or not (T.reads_text(rest[1]) or T.reads_text(b[1])) then
    return left, na, nulls
  end
  -- Dates and times, and text beside them.
  local others = {}
  for i = 1, b.n do
    local y = b[i]
    if y ~= NULL then
      local k = key_of(b, y)
      if counts[k] > 0 then
        counts[k] = counts[k] - 1
        others[#others + 1] = y
      end
    end
  end
  for _, x in ipairs(rest) do
    for j, y in ipairs(others) do
      local p, q = T.beside(x, y)
      if T.compare(p, q) == 0 then
        table.remove(others, j)
        left = left - 1
        break
      end
    end
  end
  return left, na, nulls
end

---Compare two multisets: 0 when they are not distinct (9075-2 8.15 GR 1: each value, and NULL, as
---often in both), else -1 or 1, which is no order.
---@param a table
---@param b table
---@return integer
function M.compare(a, b)
  if a.n ~= b.n then
    return a.n < b.n and -1 or 1
  end
  local left, na, nb = match(a, b)
  return left == 0 and na == nb and 0 or 1
end

---Whether a = b is unknown (9075-2 8.2): some pairing of all their elements has no unequal pair,
---but none has only equal ones.
---@param a table
---@param b table
---@return boolean
function M.unknown(a, b)
  if a.n ~= b.n or not (a.hole or b.hole) then
    return false
  end
  local left, _, nulls = match(a, b)
  return left <= nulls -- (then a's NULLs are as many as what is left of b)
end

---What T.key gives for a multiset: equal for those that are not distinct.
---@param v table
---@return string
function M.key(v)
  local keys = {}
  for i = 1, v.n do
    keys[i] = v[i] == NULL and "z" or key_of(v, v[i])
  end
  table.sort(keys)
  return "\255m" .. v.n .. ":" .. concat(keys, "|")
end

---a SUBMULTISET OF b (9075-2 8.17): true, false or nil, unknown.
---@param a any
---@param b any
---@return boolean?
function M.submultiset(a, b)
  if a ~= NULL and a.n == 0 then
    return true
  elseif a == NULL or b == NULL then
    return nil
  elseif a.n > b.n then
    return false
  end
  local left, na, nulls = match(a, b)
  if left == 0 and na == 0 then
    return true
  elseif left <= nulls then
    return nil
  end
  return false
end

-- The elements of v that keep says to, of a value's key; NULLs have the key "z".
local function chosen(v, keep)
  local out, n = {}, 0
  for i = 1, v.n do
    local x = v[i]
    if keep(x == NULL and "z" or key_of(v, x)) then
      n = n + 1
      out[n] = x
    end
  end
  return arrays.new(out, n, v.t, MT)
end

---SET(v) (9075-2 6.40): without duplicates, the first of each kept.
---@param v table
---@return table
function M.set(v)
  local seen = {}
  return chosen(v, function(k)
    if seen[k] then
      return false
    end
    seen[k] = true
    return true
  end)
end

-- How many times each value is in a multiset, NULL too.
local function all_counted(v)
  local counts, nulls = counted(v)
  counts.z = nulls
  return counts
end

---a MULTISET UNION b (9075-2 6.39 GR 3): of both, a's first.
---@param a table
---@param b table
---@param distinct boolean
---@return table
function M.union(a, b, distinct)
  local out = {}
  for i = 1, a.n do
    out[i] = a[i]
  end
  for i = 1, b.n do
    out[a.n + i] = b[i]
  end
  local v = arrays.new(out, a.n + b.n, a.t or b.t, MT)
  return distinct and M.set(v) or v
end

---a MULTISET INTERSECT b: each value as often as in the one that has it less often, or once.
---@param a table
---@param b table
---@param distinct boolean
---@return table
function M.intersect(a, b, distinct)
  local counts = all_counted(b)
  return chosen(a, function(k)
    local n = counts[k] or 0
    counts[k] = distinct and 0 or n - 1
    return n > 0
  end)
end

---a MULTISET EXCEPT b: each value as many times as a has it more often than b; or once, those b
---has not.
---@param a table
---@param b table
---@param distinct boolean
---@return table
function M.except(a, b, distinct)
  local counts = all_counted(b)
  return chosen(a, function(k)
    local n = counts[k] or 0
    if distinct then
      counts[k] = 1
      return n == 0
    end
    counts[k] = n - 1
    return n <= 0
  end)
end

---The only element (ELEMENT, 9075-2 6.25: as a scalar subquery of the elements), NULL without any.
---@param v table
---@return any
function M.element(v)
  if v.n > 1 then
    E.raise("ERROR", "ELEMENT() of a multiset of %d elements: it must have one", v.n)
  end
  if v.n == 1 then
    return v[1] -- (which may be false)
  end
  return NULL
end

return M
