-- Which collation compares texts (the standard's 9075-2 9.15, as PostgreSQL's parse_collate.c
-- applies it): one written with COLLATE, else a column's declared one, else a data type's own
-- order, else CHAR(n)'s, else BINARY. Two of the same rank that order differently are an error,
-- whichever is on the left (SQLite takes the left one's).
--
-- The operands are the planner's compiled expressions: coll the collation (nil: none), explicit
-- when COLLATE gave it.
local E = require("flatql.error")

local M = {}

local function rank(x)
  local c = x.coll
  if x.explicit then
    return 4
  elseif not c then
    return 0
  elseif c.pad then
    return 1
  end
  return c.name:sub(1, 5) == "type:" and 2 or 3
end

-- The collation of a value made of columns of different ones (a UNION ALL's column): no
-- comparison can tell which to use, unless it has a COLLATE. text: what the two are.
local function undetermined(a, b)
  local function fail()
    E.raise("ERROR", "could not determine which collation to use for string comparison")
  end
  return { name = a.name, compare = fail, key = fail, conflict = { a.name, b.name } }
end

local function mismatch(kind, a, b)
  E.raise("ERROR", 'collation mismatch between %s collations "%s" and "%s"', kind, a, b)
end

-- What two operands have together: { coll, explicit }, one of them or a new one.
local function both(l, r)
  local a, b = rank(l), rank(r)
  if a ~= b then
    return a > b and l or r
  elseif a < 3 or l.coll == r.coll or l.coll.compare == r.coll.compare or l.coll.conflict then
    return l
  elseif r.coll.conflict then
    return r
  elseif a == 4 then
    mismatch("explicit", l.coll.name, r.coll.name)
  end
  return { coll = undetermined(l.coll, r.coll) }
end

---The collation of the operands of a function or the SELECTs of a compound: one no comparison
---can use (conflict) when they do not agree. strict: that is an error at once.
---@param list table[] compiled expressions
---@param strict? boolean
---@return table? collation
---@return boolean? explicit
function M.merge(list, strict)
  local x = list[1]
  for i = 2, #list do
    x = both(x, list[i])
  end
  local conflict = strict and x and x.coll and x.coll.conflict
  if conflict then
    mismatch("implicit", conflict[1], conflict[2])
  end
  return x and x.coll, x and x.explicit
end

---The collation two sides are compared with; nil: BINARY.
---@param l table a compiled expression
---@param r table
---@return table?
function M.of(l, r)
  local coll = both(l, r).coll
  if coll and coll.conflict then
    coll.compare()
  end
  return coll
end

return M
