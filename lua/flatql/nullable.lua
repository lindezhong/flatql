-- Whether a query's column can be NULL (9075-2 4.13, 7.7, 7.12, 7.13; the standard's T101),
-- for INFORMATION_SCHEMA.COLUMNS' is_nullable of a view: worked out from the query as planned
-- (planner.lua: a plan's cx, exprs, cores), not from its rows. What is not known to be never
-- NULL may be.
local M = {}

local T = require("flatql.types")
local planner = require("flatql.planner")

local NULL = T.NULL

local known -- below: they call each other

-- A column of the tables of FROM, bare: of a table, NOT NULL (or its domain); of a subquery,
-- a view or a CTE, its query's.
local function base_known(sc, cid)
  local def = sc.def
  if def.plan then
    return M.never(def.plan, cid)
  elseif def.foreign then
    return false -- nothing holds its rows to it
  end
  local col = def.columns[cid]
  return col.notnull or col.domain ~= nil and col.domain.notnull or false
end

-- Whether an outer join gives the table k rows of NULLs in its column cid: not the join
-- that column partitions it in.
local function extended(cx, k, cid)
  local parted = cx.scopes[k].parted
  local keeps = parted and parted[cid]
  if cx.scopes[k].left and not keeps then
    return true
  end
  for m = k + 1, #cx.scopes do
    if cx.scopes[m].right and not (keeps and k == 1 and m == 2) then
      return true
    end
  end
  return false
end

local function column(e, cx, plan)
  local x
  if e.kind == "column" then
    x = planner.lookup_name(e, cx)
  else
    x = { src = e.src or 1, cid = e.cid }
  end
  if not x then
    local ok, c = pcall(planner.compile, e, cx)
    return ok and c.const and c.f({}) ~= NULL or false -- TRUE, CURRENT_USER
  elseif plan.agg and not plan.grouped then
    -- A grouping set without the column, or the one row of an aggregate over none.
    return false
  elseif x.using then
    -- coalesce() of a FULL JOIN's USING columns
    for _, u in ipairs(x.using) do
      for m = u.scope.index + 1, #cx.scopes do
        local later = true
        for _, v in ipairs(x.using) do
          later = later and v.scope.index ~= m
        end
        if later and cx.scopes[m].right then
          return false
        end
      end
      if not base_known(u.scope, u.cid) then
        return false
      end
    end
    return true
  end
  local sc = cx.scopes[x.src]
  return sc and x.cid and not extended(cx, x.src, x.cid) and base_known(sc, x.cid) or false
end

-- Exact values, whose arithmetic is a value or an error: a REAL's may be infinite, and
-- infinite less infinite is NULL.
local EXACT = {
  integer = true,
  decimal = true,
  date = true,
  time = true,
  timetz = true,
  timestamp = true,
  timestamptz = true,
  interval = true,
}
local ARITHMETIC = { ["+"] = true, ["-"] = true, ["*"] = true, ["/"] = true, ["%"] = true }

local function exact(e, cx)
  if e.kind == "literal" then
    return type(e.value) == "number" or T.is_decimal(e.value)
  elseif e.kind == "unary" then
    return e.op ~= "NOT" and exact(e.expr, cx)
  elseif e.kind == "binary" and ARITHMETIC[e.op] then
    return exact(e.left, cx) and exact(e.right, cx)
  elseif e.kind == "call" and e.name:lower() == "count" then
    return true
  end
  local ok, x = pcall(planner.compile, e, cx)
  return ok and EXACT[x.aff] or false
end

-- Operators of two values that give NULL for a NULL only.
local STRICT = {}
for op in ("|| & | << >> = == <> != < <= > >= AND OR"):gmatch("%S+") do
  STRICT[op] = true
end

-- Functions that never give NULL: a count, a row's place in its window, the time.
local NEVER = {}
for name in
  ([[count row_number rank dense_rank percent_rank cume_dist ntile grouping current_date
    current_time current_timestamp typeof]]):gmatch("%S+")
do
  NEVER[name] = true
end

local COMPARING = {}
for op in ("= == <> != < <= > >="):gmatch("%S+") do
  COMPARING[op] = true
end

-- Whether an operand of a comparison is a row, an array or a multiset, which can have a NULL in it:
-- the comparison may be NULL though no operand is (9075-2 7.12 SR 21 b xviii).
local COMPOSITE = { row = true, array = true, multiset = true }
local function composite(e, cx)
  local ok, x = pcall(planner.compile, e, cx)
  return ok and COMPOSITE[x.aff] or false
end

local function all(list, cx, plan)
  for _, e in ipairs(list) do
    if not known(e, cx, plan) then
      return false
    end
  end
  return true
end

local KINDS = {
  literal = function(e)
    return e.value ~= NULL
  end,
  column = column,
  colref = column,
  unary = function(e, cx, plan)
    return known(e.expr, cx, plan)
  end,
  collate = function(e, cx, plan)
    return known(e.expr, cx, plan)
  end,
  binary = function(e, cx, plan)
    if not STRICT[e.op] and not (ARITHMETIC[e.op] and exact(e, cx)) then
      return false
    elseif COMPARING[e.op] and (composite(e.left, cx) or composite(e.right, cx)) then
      return false
    end
    return known(e.left, cx, plan) and known(e.right, cx, plan)
  end,
  cast = function(e, cx, plan)
    -- (JSON's null, cast, is NULL)
    return T.affinity(e.type) ~= "JSON" and known(e.expr, cx, plan)
  end,
  isnull = function()
    return true
  end,
  is = function()
    return true
  end,
  like = function(e, cx, plan)
    local esc = e.escape == nil or known(e.escape, cx, plan)
    return esc and known(e.expr, cx, plan) and known(e.pattern, cx, plan)
  end,
  exists = function()
    return true
  end,
  period = function(e, cx, plan)
    return all(require("flatql.period").expand(e, cx).args, cx, plan)
  end,
  inlist = function(e, cx, plan)
    return e.list ~= nil
      and not composite(e.expr, cx)
      and known(e.expr, cx, plan)
      and all(e.list, cx, plan)
  end,
  between = function(e, cx, plan)
    return not composite(e.expr, cx)
      and known(e.expr, cx, plan)
      and known(e.low, cx, plan)
      and known(e.high, cx, plan)
  end,
  case = function(e, cx, plan)
    for _, w in ipairs(e.whens) do
      if not known(w["then"], cx, plan) then
        return false
      end
    end
    return e["else"] ~= nil and known(e["else"], cx, plan)
  end,
  call = function(e, cx, plan)
    local name = e.name:lower()
    if name == "coalesce" or name == "ifnull" then
      for _, a in ipairs(e.args) do
        if known(a, cx, plan) then
          return true
        end
      end
      return false
    end
    return NEVER[name] or false
  end,
}

---Whether an expression of a query is known never to be NULL.
function known(e, cx, plan)
  local fn = KINDS[e.kind]
  return fn ~= nil and fn(e, cx, plan) and true or false
end

---Whether a query's column i is known never to be NULL.
---@param plan table planner.select's
---@param i integer
---@return boolean
function M.never(plan, i)
  if plan.cores then
    if plan.recursive then
      return false
    end
    local v
    for k, core in ipairs(plan.cores) do
      local op = plan.ops[k]
      if k == 1 then
        v = M.never(core, i)
      elseif op == "intersect" or op == "intersect all" then
        v = v or M.never(core, i)
      elseif op ~= "except" and op ~= "except all" then
        v = v and M.never(core, i)
      end
    end
    return v or false
  elseif not (plan.cx and plan.exprs) then
    return false
  end
  for _, row in ipairs(plan.rows or { plan.exprs }) do
    if not (row[i] and known(row[i], plan.cx, plan)) then
      return false
    end
  end
  return true
end

---Whether an expression of a planned SELECT is known never to be NULL.
---@param e table
---@param plan table
---@return boolean
function M.known(e, plan)
  return known(e, plan.cx, plan)
end

return M
