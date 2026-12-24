-- Periods (the standard's T502; ISO/IEC 9075-2 4.14, 8.20): the predicates on them, their syntax
-- for parser.lua and what they compile to for planner.lua. A period is the time from its start to
-- its end, the end not in it:
--
--   { kind = "period", op = "overlaps" | "equals" | "contains" | "precedes" | "succeeds" |
--     "iprecedes" | "isucceeds" (IMMEDIATELY), left = "pair" | "name",
--     right = "pair" | "name" | "point", args = { the left one's start and end, or its name; the
--     right one's, or the point } }
--
-- A table's own period (T181; 11.3's PERIOD FOR p (s, e), flatql.periods) is there a node
-- { kind = "period_name", name, table, schema }: expand() puts its columns in its place. This
-- module also checks such a definition, and the rows of a key whose periods may not overlap
-- (index.lua).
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

-- A table's period named p or t.p, read as a column.
local function named(e)
  if e.kind ~= "column" then
    return nil
  end
  local out = {}
  for k, v in pairs(e) do
    out[k] = v
  end
  out.kind = "period_name"
  return out
end

---The predicate that follows left at the cursor, of a precedence >= min, else nil.
---@param p table parser.lua's helpers (parsemultiset.lua's)
---@param left table
---@param min integer
---@return table?
function M.infix(p, left, min)
  local t = p.peek()
  local op, n = M.WORDS[t.value:upper()], 1
  local a = pair(left) or { named(left) }
  if op == "i" then
    n = 2
    op = p.is_word("PRECEDES", 1) and "iprecedes" or p.is_word("SUCCEEDS", 1) and "isucceeds"
  end
  if not op or not a[1] or p.PREC.EQ < min or not operand_at(p, n) then
    return nil
  end
  p.advance(n)
  local right = p.parse_expr(p.PREC.EQ + 1)
  local b, as = pair(right), "pair"
  if not b and op == "contains" then
    b, as = { right }, "point" -- a time, or a column's name that may be a period's (expand)
  elseif not b then
    b, as = { named(right) }, "name"
  end
  if not b[1] then
    p.fail_at(t, "SYNTAX", "%s takes a period on each side", NAMES[op])
  end
  local args = { a[1], a[2] }
  args[#args + 1], args[#args + 2] = b[1], b[2]
  return {
    kind = "period",
    op = op,
    left = a[2] and "pair" or "name",
    right = as,
    args = args,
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

-- The table of FROM (of an outer query too) whose period a name is, and the period; nil: none, or
-- the name is a column's (which a period's may not be, in one table).
local function find(e, cx)
  local planner = require("flatql.planner")
  local name = e.name:lower()
  local level = cx
  while level do
    local scope, per
    for _, sc in ipairs(level.scopes or {}) do
      local p = sc.def.periods and sc.def.periods[name]
      local mine = not sc.hidden and (not e.table or planner.scope_matches(sc, e.schema, e.table))
      if mine and p and not (sc.qualified_only and not e.table) then
        if scope and not (sc.qualified_only or scope.qualified_only) then
          E.raise("ERROR", "ambiguous period name: %s", e.name)
        end
        scope, per = scope or sc, per or p
      elseif e.kind == "column" and planner.name_matches(sc, e, name) then
        return nil
      end
    end
    if scope then
      return scope, per
    end
    level = level.outer
  end
  local tg = e.table and not e.schema and cx.session and cx.session.trigger
  local row = tg and e.table:lower()
  if tg and tg.def.periods and (row == tg.new_name or row == tg.old_name) then
    return { alias = e.table, def = tg.def }, tg.def.periods[name]
  end
  return nil
end

---A predicate's node with the columns of the periods named in it, as they are read here.
---@param e table
---@param cx table
---@return table
function M.expand(e, cx)
  if e.left ~= "name" and e.right ~= "name" and e.right ~= "point" then
    return e
  end
  local args, left, right = {}, e.left, e.right
  local function add(a, need)
    local scope, per
    if a.kind == "period_name" or a.kind == "column" then
      scope, per = find(a, cx)
      if need and not per then
        E.raise("ERROR", "no such period: %s%s", a.table and a.table .. "." or "", a.name)
      end
    end
    if not scope or not per then
      args[#args + 1] = a
      return false
    end
    local rn = cx.session and cx.session.renaming
    if rn and rn.period then
      rn.period(a, scope, per)
    end
    for i, cid in ipairs({ per.from, per.to }) do
      args[#args + 1] = {
        kind = "column",
        schema = a.schema,
        table = scope.alias or scope.def.name,
        name = scope.def.columns[cid].name,
        ttok = i == 1 and a.ttok or nil,
        stok = i == 1 and a.stok or nil,
      }
    end
    return true
  end
  local n = left == "pair" and 2 or 1
  for i, a in ipairs(e.args) do
    local mine = i <= n and left or right
    if mine == "pair" then
      args[#args + 1] = a
    elseif add(a, mine == "name") then
      if i <= n then
        left = "pair"
      else
        right = "pair"
      end
    end
  end
  return { kind = "period", op = e.op, left = left, right = right, args = args }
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
  e = M.expand(e, cx)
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
  local second = e.right == "pair"
  local r = { const = const }
  r.f = function(row)
    local s1, e1, s2, e2 = f1(row), f2(row), f3(row), f4 and f4(row)
    if s1 == NULL or e1 == NULL or s2 == NULL or e2 == NULL then
      return NULL
    elseif compare(s1, e1) >= 0 or second and compare(s2, e2) >= 0 then
      E.raise("ERROR", "invalid period value: a period starts before it ends")
    end
    return test(s1, e1, s2, e2) and 1 or 0
  end
  return fold(r, r.f)
end

-- The digits of a column's type: timestamp(3)'s 3.
local function digits(col)
  return (col.type or ""):match("%((%d+)%)")
end

-- Tables' periods ------------------------------------------------------------------------

---Check a PERIOD FOR of a table's (11.3 SR 2, 11.27 SR 5), its columns known: { name, from, to }.
---@param def table the table's definition
---@param per table the parser's
---@param before boolean? whether the table has another
function M.check(def, per, before)
  local name = per.name:lower()
  if name == "system_time" then
    E.raise("ERROR", "SYSTEM_TIME is the name of the system's period")
  elseif def.schema == "temp" then
    E.raise("ERROR", "a temporary table has no periods")
  elseif def.foreign then
    E.raise("ERROR", "a foreign table has no periods")
  elseif before then
    E.raise("ERROR", 'table "%s" has more than one application-time period', def.name)
  elseif def.by_name[name] then
    E.raise("ERROR", 'the period "%s" has the name of a column', per.name)
  end
  local cols = {}
  for i, n in ipairs({ per.from, per.to }) do
    local col = def.columns[def.by_name[n:lower()]]
    if not col then
      E.raise("ERROR", "no such column: %s", n)
    elseif col.generated or col.identity or col.system then
      E.raise("ERROR", 'column "%s" of period "%s" is generated', n, per.name)
    elseif not col.notnull then
      E.raise("ERROR", 'column "%s" of period "%s" must be NOT NULL', n, per.name)
    elseif not TIMES[col.affinity] then
      E.raise(
        "ERROR",
        'column "%s" of period "%s" is a date or a timestamp, not %s',
        n,
        per.name,
        col.type or "without a type"
      )
    end
    cols[i] = col
  end
  if cols[1].affinity ~= cols[2].affinity or digits(cols[1]) ~= digits(cols[2]) then
    E.raise("ERROR", 'the columns of period "%s" are of two types', per.name)
  end
end

---Check what a CREATE TABLE says of periods: its own, those its keys name.
---@param def table the table's definition, just recorded
---@param s table the statement
function M.check_table(def, s)
  local before = false
  for _, per in ipairs(s.periods or {}) do
    if not per.system then -- (sysversion.lua)
      M.check(def, per, before)
      before = true
    end
  end
  for _, ix in ipairs(def.indexes) do
    if ix.period_name then
      M.of_key(def, ix.period_name)
    end
  end
  for _, fk in ipairs(def.fkeys or {}) do
    M.check_key(def, fk)
  end
end

---The period of that name a key may have: an application's.
---@param def table
---@param name string
---@return table
function M.of_key(def, name)
  local per = def.periods and def.periods[name:lower()]
  if not per then
    E.raise("ERROR", "no such period: %s", name)
  elseif per.system then
    E.raise("ERROR", "the period SYSTEM_TIME cannot be in a key")
  end
  return per
end

---Check that a foreign key's PERIOD is its table's.
---@param def table
---@param fk table one of def.fkeys, or the parser's
function M.check_key(def, fk)
  if fk.period then
    M.of_key(def, fk.period)
  end
end

---Whether two rows' periods have a time in common.
---@param per table a period of the table's definition
---@param a table
---@param b table
---@return boolean
function M.overlap(per, a, b)
  return TESTS.overlaps(a[per.from], a[per.to], b[per.from], b[per.to])
end

---Two rows of a list whose periods overlap, or nil; the list is put in the order of their starts.
---@param per table
---@param rows table[]
---@return table?, table?
function M.clash(per, rows)
  local from = per.from
  table.sort(rows, function(a, b)
    return compare(a[from], b[from]) < 0
  end)
  for i = 2, #rows do
    if M.overlap(per, rows[i - 1], rows[i]) then
      return rows[i - 1], rows[i]
    end
  end
  return nil
end

---Whether the periods of rows (per's) have all of the time from s to e between them.
---@param per table
---@param rows table[]
---@param s any
---@param e any
---@return boolean
function M.covered(per, rows, s, e)
  table.sort(rows, function(a, b)
    return compare(a[per.from], b[per.from]) < 0
  end)
  for _, r in ipairs(rows) do
    if compare(r[per.from], s) <= 0 and compare(r[per.to], s) > 0 then
      s = r[per.to]
      if compare(s, e) >= 0 then
        return true
      end
    end
  end
  return false
end

return M
