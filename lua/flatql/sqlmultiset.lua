-- The operators and predicates of multisets (the standard's S271, S275): the nodes that
-- parsemultiset.lua describes, compiled for planner.lua, and their types for overload.lua. The
-- values and what is computed with them: multiset.lua.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local multisets = require("flatql.multiset")
local overload = require("flatql.overload")

local NULL = T.NULL

local NAMES = {
  set = "SET()",
  element = "ELEMENT()",
  union = "MULTISET UNION",
  intersect = "MULTISET INTERSECT",
  except = "MULTISET EXCEPT",
  member = "MEMBER OF",
  submultiset = "SUBMULTISET OF",
  isset = "IS A SET",
}
local PREDICATE = { member = true, submultiset = true, isset = true }

local function no_multiset(op, name)
  E.raise("ERROR", "%s takes a multiset, not type %s", NAMES[op], name)
end

---The type of such a node: its designator.
---@param e table
---@param cx table
---@return string?
function M.type_of(e, cx)
  if PREDICATE[e.op] then
    return "BOOLEAN"
  end
  local t = overload.collection(cx.session, overload.type_of(e.args[1], cx))
  if e.op == "element" then
    return (overload.element_type(t))
  elseif e.args[2] then
    local other = overload.collection(cx.session, overload.type_of(e.args[2], cx))
    return overload.common({ t, other }, 2)
  end
  return t
end

-- An operand: its function, giving a multiset or NULL, whether it is constant, and the type of
-- its elements when that is known.
local function operand(e, i, cx)
  local a, op = e.args[i], e.op
  local x = require("flatql.planner").compile(a, cx)
  local t = overload.collection(cx.session, overload.type_of(a, cx))
  local of, kind = overload.element_type(t)
  if t and kind ~= "MULTISET" then
    no_multiset(op, overload.name(t))
  end
  local compares = op ~= "element" and op ~= "member" and not (op == "union" and not e.distinct)
  if of and compares and overload.element_type(overload.plain(cx.session, of)) then
    multisets.not_grouped(of)
  end
  local f = x.f
  return function(row)
    local v = f(row)
    if v ~= NULL and not T.is_multiset(v) then
      no_multiset(op, T.type_name(v))
    end
    return v
  end,
    x.const,
    of
end

-- x MEMBER OF m (9075-2 8.16 GR 3), as x compares with a column of the elements' type.
local function member(e, cx)
  local planner = require("flatql.planner")
  local x = planner.compile(e.args[1], cx)
  local get, const, of = operand(e, 2, cx)
  local plain = of and overload.plain(cx.session, of)
  local current, value
  local left = setmetatable({
    f = function()
      return value
    end,
  }, { __index = x })
  local equal = planner.comparison("=", left, {
    f = function()
      return current
    end,
    aff = plain and planner.AFFINITY[T.affinity(plain)] or nil,
  })
  local xf, test = x.f, equal.f ---@type function, function
  return function(row)
    local m = get(row)
    if m ~= NULL and m.n == 0 then
      return false
    end
    value = xf(row)
    if m == NULL or value == NULL then
      return nil
    end
    local v, unknown = value, false
    for i = 1, m.n do
      current, value = m[i], v
      local r = test(row)
      if r == NULL then
        unknown = true
      elseif r == 1 then
        return true
      end
    end
    if unknown then
      return nil
    end
    return false
  end,
    x.const and const
end

---Compile such a node. convert(of) makes values of the type of what elements of it are.
---@param e table
---@param cx table
---@param fold function planner.lua's
---@param convert function
---@return table
function M.compile(e, cx, fold, convert)
  local op, f, const = e.op, nil, nil ---@type string, function?, boolean?
  if op == "member" then
    f, const = member(e, cx)
  elseif op == "submultiset" then
    local a, ca = operand(e, 1, cx)
    local b, cb = operand(e, 2, cx)
    const = ca and cb
    f = function(row)
      return multisets.submultiset(a(row), b(row))
    end
  elseif op == "isset" then
    local a, ca = operand(e, 1, cx)
    const = ca
    f = function(row)
      local v = a(row)
      if v == NULL then
        return nil
      end
      return multisets.set(v --[[@as table]]).n == v.n
    end
  end
  if f then
    local yes, no = e.negated and 0 or 1, e.negated and 1 or 0
    local r = {
      f = function(row)
        local t = f(row)
        if t == nil then
          return NULL
        end
        return t and yes or no
      end,
      const = const,
    }
    return fold(r, r.f)
  end
  local a, ca, of = operand(e, 1, cx)
  local r = { aff = "multiset", const = ca }
  if e.args[2] then
    local b, cb, other = operand(e, 2, cx)
    r.const = ca and cb
    local apply, distinct = multisets[op], e.distinct == true
    local t = overload.common({ of, other }, 2)
    if of and other and not t then
      local names = { overload.name(of), overload.name(other) }
      E.raise("ERROR", "%s types %s and %s cannot be matched", NAMES[op], names[1], names[2])
    end
    local to = of ~= other and t and convert(overload.plain(cx.session, t) .. " MULTISET")
    r.f = function(row)
      local x, y = a(row), b(row)
      if x == NULL or y == NULL then
        return NULL
      elseif to then
        x, y = to(x), to(y)
      end
      return apply(x, y, distinct)
    end
  else
    local apply = multisets[op]
    r.f = function(row)
      local x = a(row)
      return x == NULL and NULL or apply(x)
    end
  end
  if op == "element" then
    local plain = of and overload.plain(cx.session, of)
    r.aff = plain and require("flatql.planner").AFFINITY[T.affinity(plain)] or nil
  end
  return fold(r, r.f)
end

return M
