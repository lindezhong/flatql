-- Periods (the standard's T502; ISO/IEC 9075-2 4.14, 8.20): the predicates on them, their syntax
-- for parser.lua and what they compile to for planner.lua. A period is the time from its start to
-- its end, the end not in it:
--
--   { kind = "period", op = "overlaps" | "equals" | "contains" | "precedes" | "succeeds" |
--     "iprecedes" | "isucceeds" (IMMEDIATELY), left = "pair", right = "pair" | "point",
--     args = { the left one's start and end, the right one's, or the point } }
--
-- None of the words is reserved: PERIOD (a, b) with no such word after it calls a function, and a
-- word that nothing follows is an alias (SELECT a contains FROM t).
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local overload = require("flatql.overload")

local NULL = T.NULL

-- The words after a period, and what they are.
M.WORDS = {
  OVERLAPS = "overlaps",
  EQUALS = "equals",
  CONTAINS = "contains",
  PRECEDES = "precedes",
  SUCCEEDS = "succeeds",
  IMMEDIATELY = "i",
}

local NAMES = {
  overlaps = "OVERLAPS",
  equals = "EQUALS",
  contains = "CONTAINS",
  precedes = "PRECEDES",
  succeeds = "SUCCEEDS",
  iprecedes = "IMMEDIATELY PRECEDES",
  isucceeds = "IMMEDIATELY SUCCEEDS",
}

-- What an operand is: PERIOD (a, b), which was read as a call; nil: no period.
local function pair(e)
  return e.kind == "call"
      and not (e.schema or e.over or e.filter or e.star or e.distinct or e.order_by or e.quoted)
      and #e.args == 2
      and e.name:upper() == "PERIOD"
      and e.args
    or nil
end

-- Whether an operand is at the n-th token on, and not what follows an alias.
local NOW = { CURRENT_DATE = true, CURRENT_TIMESTAMP = true }
local function operand_at(p, n)
  local t = p.peek(n)
  return p.operand(n)
    or t.type == "integer"
    or t.type == "float"
    or t.type == "keyword" and NOW[t.value]
end

---The predicate that follows left at the cursor, of a precedence >= min, else nil.
---@param p table parser.lua's helpers (parsemultiset.lua's)
---@param left table
---@param min integer
---@return table?
function M.infix(p, left, min)
  local t = p.peek()
  local op, n = M.WORDS[t.value:upper()], 1
  local a = pair(left)
  if op == "i" then
    n = 2
    op = p.is_word("PRECEDES", 1) and "iprecedes" or p.is_word("SUCCEEDS", 1) and "isucceeds"
  end
  if not op or not a or p.PREC.EQ < min or not operand_at(p, n) then
    return nil
  end
  p.advance(n)
  local right = p.parse_expr(p.PREC.EQ + 1)
  local b = pair(right)
  if not b and op ~= "contains" then
    p.fail_at(t, "SYNTAX", "%s takes a period on each side", NAMES[op])
  end
  return {
    kind = "period",
    op = op,
    left = "pair",
    right = b and "pair" or "point",
    args = { a[1], a[2], b and b[1] or right, b and b[2] },
    line = t.line,
    col = t.col,
  }
end

---Such a node as text (parser.lua's dump).
---@param e table
---@param dump fun(e: table): string
---@return string
function M.dump(e, dump)
  local out = {}
  for i, a in ipairs(e.args) do
    out[i] = dump(a)
  end
  return ("(period %s %s)"):format(e.op, table.concat(out, " "))
end

local TIMES = { DATE = true, TIMESTAMP = true, TIMESTAMPTZ = true }

-- An operand's function, giving a date, a timestamp or NULL, whether it is constant, and its type
-- (nil when that is not known: a parameter, whose text is read; NULL).
local function operand(e, i, cx)
  local a = e.args[i]
  local x = require("flatql.planner").compile(a, cx)
  local t = overload.type_of(a, cx)
  local key = t and overload.plain(cx.session, t)
  local function refuse(name)
    E.raise("ERROR", "%s takes periods of dates or timestamps, not type %s", NAMES[e.op], name)
  end
  if key and key ~= "ANY" and not TIMES[key] then
    refuse(overload.name(t))
  end
  local f = x.f
  local datetime = require("flatql.datetime")
  return function(row)
    local v = f(row)
    if v == NULL then
      return v
    elseif type(v) == "string" and not key then
      return datetime.parse("timestamptz", v)
    end
    local k = T.typeof(v):upper()
    if not TIMES[k] then
      refuse(T.type_name(v))
    end
    return v
  end,
    x.const,
    t
end

-- Two times on one line, a date being its midnight in the session's zone (8.20 GR 4: both CAST to
-- TIMESTAMP WITH TIME ZONE).
local compare = T.compare

---What a predicate says of two periods, or of one and a point: s1 to e1, s2 to e2.
local TESTS = {
  overlaps = function(s1, e1, s2, e2)
    return compare(s1, e2) < 0 and compare(e1, s2) > 0
  end,
  equals = function(s1, e1, s2, e2)
    return compare(s1, s2) == 0 and compare(e1, e2) == 0
  end,
  contains = function(s1, e1, s2, e2)
    return compare(s1, s2) <= 0 and compare(e1, e2) >= 0
  end,
  point = function(s1, e1, v)
    return compare(s1, v) <= 0 and compare(e1, v) > 0
  end,
  precedes = function(_, e1, s2)
    return compare(e1, s2) <= 0
  end,
  succeeds = function(s1, _, _, e2)
    return compare(s1, e2) >= 0
  end,
  iprecedes = function(_, e1, s2)
    return compare(e1, s2) == 0
  end,
  isucceeds = function(s1, _, _, e2)
    return compare(s1, e2) == 0
  end,
}

-- PERIOD (a, b) of two types (8.20 SR 1 b).
local function same_type(cx, a, b)
  if a and b and overload.plain(cx.session, a) ~= overload.plain(cx.session, b) then
    local names = { overload.name(a), overload.name(b) }
    E.raise("ERROR", "the start and the end of a PERIOD are of types %s and %s", names[1], names[2])
  end
end

---Compile such a node.
---@param e table
---@param cx table
---@param fold function planner.lua's
---@return table
function M.compile(e, cx, fold)
  local fs, types, const = {}, {}, true
  for i = 1, #e.args do
    local c
    fs[i], c, types[i] = operand(e, i, cx)
    const = const and c
  end
  same_type(cx, types[1], types[2])
  if e.right == "pair" then
    same_type(cx, types[3], types[4])
  end
  local test = TESTS[e.right == "point" and "point" or e.op]
  local f1, f2, f3, f4 = fs[1], fs[2], fs[3], fs[4]
  local first, second = e.left == "pair", e.right == "pair"
  local r = { const = const }
  r.f = function(row)
    local s1, e1, s2, e2 = f1(row), f2(row), f3(row), f4 and f4(row)
    if s1 == NULL or e1 == NULL or s2 == NULL or e2 == NULL then
      return NULL
    elseif first and compare(s1, e1) >= 0 or second and compare(s2, e2) >= 0 then
      E.raise("ERROR", "invalid period value: a period starts before it ends")
    end
    return test(s1, e1, s2, e2) and 1 or 0
  end
  return fold(r, r.f)
end

return M
