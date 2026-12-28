-- Flagging by the catalog (the standard's F813; 9075-1 8.5, "Catalog Lookup"): with flagging on,
-- an expression whose types the standard's Syntax Rules do not let together, which flatql runs all
-- the same, gives a warning: "non-standard SQL: character varying = integer". flagging.lua has
-- those that the text alone shows (F812).
--
-- The types are overload.lua's type_of's, of declared columns, literals and what is made of them.
-- One not known (a parameter marker, NULL, a column without a type) is never flagged, nor are JSON,
-- XML, row types and user-defined types, whose rules flatql applies itself (distinct.lua). Only
-- the nodes of a statement as it was written are looked at (flagging.lua write), not what the
-- planner makes, nor the query of a view it reads: a definition is looked at when it is made
-- (definitions).
local T = require("flatql.types")
local distinct = require("flatql.distinct")
local flagging = require("flatql.flagging")
local overload = require("flatql.overload")

local NULL = T.NULL
local lower = string.lower
local M = {}

-- The kinds of types: values of one are comparable, and assignable, among themselves (9075-2 4.2.2,
-- 4.3.2, 4.4.2, 4.5.2, 4.6.2, 4.6.3).
local KIND = {
  DATE = "date",
  BOOLEAN = "boolean",
  ["INTERVAL YEAR"] = "year",
  ["INTERVAL DAY"] = "day",
  INTERVAL = "interval", -- (of either)
}
for kind, names in pairs({
  number = "SMALLINT INTEGER BIGINT DECIMAL REAL DOUBLE DECFLOAT",
  string = "CHAR VARCHAR CLOB TEXT",
  binary = "BINARY VARBINARY BLOB",
  time = "TIME TIMETZ",
  timestamp = "TIMESTAMP TIMESTAMPTZ",
}) do
  for name in names:gmatch("%S+") do
    KIND[name] = kind
  end
end
local INTERVAL = { year = true, day = true, interval = true }
local DATETIME = { date = true, time = true, timestamp = true }
local APPROXIMATE = { REAL = true, DOUBLE = true, DECFLOAT = true }

-- The kind of a type, "array" of a collection's; nil when nothing is said of it.
local function kind_of(t)
  return t and (KIND[t] or overload.element_type(t) and "array") or nil
end

-- Whether values of two types are not comparable; false when that is not known.
local function apart(a, b)
  local x, y = kind_of(a), kind_of(b)
  if not x or not y then
    return false
  elseif x == "array" and y == "array" then
    local of, one = overload.element_type(a)
    local other, two = overload.element_type(b)
    return one ~= two or apart(of, other)
  elseif INTERVAL[x] and INTERVAL[y] then
    return x ~= y and x ~= "interval" and y ~= "interval"
  end
  return x ~= y
end

local function name(t)
  return t and overload.name(t) or "unknown"
end

local function warn(cx, text, ...)
  flagging.warn(cx.session, text:format(...))
end

-- The types of a comparison's operand: a row's elements, a subquery's columns.
local function elements(e, cx)
  if e.array then -- (ARRAY(SELECT ...), MULTISET(SELECT ...): one value)
    return { overload.type_of(e, cx) }, 1
  end
  return distinct.elements(e, cx)
end

local function compare(op, left, right, cx)
  local a, n = elements(left, cx)
  local b, m = elements(right, cx)
  for i = 1, n == m and n or 0 do
    if apart(a[i], b[i]) then
      warn(cx, "%s %s %s", name(a[i]), op, name(b[i]))
    end
  end
end

-- One type for the values of several (9075-2 9.5).
local function matched(what, types, n, cx)
  local t
  for k = 1, n do
    if apart(t, types[k]) then
      warn(cx, "%s of types %s and %s", what, name(t), name(types[k]))
      return
    end
    t = kind_of(t) and t or types[k]
  end
end

local function condition(e, cx, what)
  local t = overload.type_of(e, cx)
  local kind = kind_of(t)
  if kind and kind ~= "boolean" then
    warn(cx, "%s of type %s", what, name(t))
  end
end

-- Whether an operator takes operands of two kinds, known or not (9075-2 6.27, 6.29, 6.31, 6.33).
local function takes(op, x, y)
  if op == "||" then
    local one, other = x or y, y or x
    return not one or one == other and (one == "string" or one == "binary" or one == "array")
  end
  local function other_than(k)
    return k and k ~= "number" and not INTERVAL[k] and not DATETIME[k]
  end
  if other_than(x) or other_than(y) then
    return false
  elseif not x or not y or x == "number" and y == "number" then
    return true
  elseif op == "*" then
    return x == "number" and INTERVAL[y] or y == "number" and INTERVAL[x]
  elseif op == "/" then
    return INTERVAL[x] and y == "number"
  elseif INTERVAL[x] and INTERVAL[y] then
    return x == y or x == "interval" or y == "interval"
  end
  return DATETIME[x] and INTERVAL[y] or op == "+" and INTERVAL[x] and DATETIME[y]
end

local COMPARISON = {
  ["="] = true,
  ["=="] = true,
  ["<>"] = true,
  ["!="] = true,
  ["<"] = true,
  ["<="] = true,
  [">"] = true,
  [">="] = true,
}
local OPERATOR = { ["+"] = true, ["-"] = true, ["*"] = true, ["/"] = true, ["||"] = true }

-- The arguments of the standard's functions: s, a character string; b, that or a binary one; n, a
-- number; i, that or an interval; d, a datetime or an interval; t, a boolean; -, any; the last
-- letter is of those after it too. By the names the parser gives them (position: instr).
local ARGUMENTS = {}
local LETTER = {
  s = { string = true },
  b = { string = true, binary = true },
  n = { number = true },
  i = { number = true, year = true, day = true, interval = true },
  d = { date = true, time = true, timestamp = true, year = true, day = true, interval = true },
  t = { boolean = true },
}
for letters, names in pairs({
  s = "upper lower char_length character_length",
  ["s-"] = "normalize",
  ss = "listagg",
  ["ss-"] = "like_regex occurrences_regex position_regex substring_regex translate_regex",
  sns = "lpad rpad",
  b = "octet_length position instr trim ltrim rtrim btrim",
  bn = "substring substr",
  sss = "similar_substring",
  bbn = "overlay",
  n = [[mod ln exp power sqrt floor ceil ceiling width_bucket log log10 sin cos tan asin acos atan
    sinh cosh tanh ntile percentile_cont stddev_pop stddev_samp var_pop var_samp covar_pop covar_samp
    corr regr_slope regr_intercept regr_count regr_r2 regr_avgx regr_avgy regr_sxx regr_syy
    regr_sxy]],
  i = "abs sum avg",
  ["-d"] = "extract",
  ["-n"] = "nth_value",
  ["-n-"] = "lead lag",
  t = "every any some",
}) do
  for f in names:gmatch("%S+") do
    ARGUMENTS[f] = letters
  end
end
local SHOWN = { instr = "position", substr = "substring", similar_substring = "substring" }
-- Those whose arguments have one type (9075-2 9.5): all, or the first of them (n).
local SAME = {
  coalesce = math.huge,
  greatest = math.huge,
  least = math.huge,
  position = 2,
  instr = 2,
  trim = 2,
  ltrim = 2,
  rtrim = 2,
  btrim = 2,
  overlay = 2,
}

-- What a value of each kind is cast to (9075-2 6.13 SR 6); an interval to and from an exact number.
local CASTS = {
  number = { number = true, string = true, year = true, day = true, interval = true },
  string = {
    number = true,
    string = true,
    date = true,
    time = true,
    timestamp = true,
    year = true,
    day = true,
    interval = true,
    boolean = true,
  },
  date = { string = true, date = true, timestamp = true },
  time = { string = true, time = true, timestamp = true },
  timestamp = { string = true, date = true, time = true, timestamp = true },
  year = { number = true, string = true, year = true, interval = true },
  day = { number = true, string = true, day = true, interval = true },
  interval = { number = true, string = true, year = true, day = true, interval = true },
  boolean = { string = true, boolean = true },
  binary = { binary = true },
  array = { array = true },
}

local function castable(from, to)
  local x, y = kind_of(from), kind_of(to)
  if not x or not y then
    return true
  elseif x == "array" and y == "array" then
    return castable((overload.element_type(from)), (overload.element_type(to)))
  elseif INTERVAL[x] and APPROXIMATE[to] or INTERVAL[y] and APPROXIMATE[from] then
    return false
  end
  return CASTS[x][y] == true
end

local CHECK = {}

CHECK["binary"] = function(e, cx)
  local op = e.op
  if e.deref then
    return
  elseif op == "AND" or op == "OR" then
    condition(e.left, cx, "an operand of " .. op)
    condition(e.right, cx, "an operand of " .. op)
  elseif COMPARISON[op] then
    compare(op, e.left, e.right, cx)
  elseif OPERATOR[op] then
    local a, b = overload.type_of(e.left, cx), overload.type_of(e.right, cx)
    if op == "||" then
      a, b = overload.collection(cx.session, a), overload.collection(cx.session, b)
    end
    if not overload.distinct(a) and not overload.distinct(b) then
      local x, y = kind_of(a), kind_of(b)
      -- (One of a type nothing is said of: only what no operand of the operator is.)
      if not takes(op, x, y) then
        warn(cx, "%s %s %s", name(a), op, name(b))
      end
    end
  end
end

CHECK["unary"] = function(e, cx)
  local op = e.op:upper()
  if op == "NOT" then
    condition(e.expr, cx, "an operand of NOT")
  elseif op == "-" or op == "+" then
    local t = overload.type_of(e.expr, cx)
    local kind = kind_of(t)
    if kind and kind ~= "number" and not INTERVAL[kind] then
      warn(cx, "%s %s", op, name(t))
    end
  end
end

CHECK["is"] = function(e, cx)
  if not (e.right.kind == "literal" and e.right.value == NULL) then
    compare(e.distinct_from and "IS DISTINCT FROM" or "IS", e.left, e.right, cx)
  end
end

CHECK["between"] = function(e, cx)
  compare("BETWEEN", e.expr, e.low, cx)
  compare("BETWEEN", e.expr, e.high, cx)
end

CHECK["inlist"] = function(e, cx)
  for _, x in ipairs(e.list or {}) do
    compare("IN", e.expr, x, cx)
  end
  if e.select or e.table then
    compare("IN", e.expr, e.select or e, cx)
  end
end

CHECK["quantified"] = function(e, cx)
  compare(e.op, e.left, e.select, cx)
end

CHECK["like"] = function(e, cx)
  local a, b = overload.type_of(e.expr, cx), overload.type_of(e.pattern, cx)
  local x, y = kind_of(a), kind_of(b)
  if x and not LETTER.b[x] or y and not LETTER.b[y] or apart(a, b) then
    warn(cx, "%s %s %s", name(a), (e.op or "like"):upper(), name(b))
  end
end

CHECK["array"] = function(e, cx)
  local types, n = {}, #e.list
  for i, x in ipairs(e.list) do
    types[i] = overload.type_of(x, cx)
  end
  matched(e.multiset and "MULTISET" or "ARRAY", types, n, cx)
end

CHECK["case"] = function(e, cx)
  local types, n = {}, #e.whens
  for i, w in ipairs(e.whens) do
    if e.base then
      compare("=", e.base, w.when, cx)
    else
      condition(w.when, cx, "WHEN")
    end
    types[i] = overload.type_of(w["then"], cx)
  end
  if e["else"] then
    n = n + 1
    types[n] = overload.type_of(e["else"], cx)
  end
  matched("CASE", types, n, cx)
end

CHECK["cast"] = function(e, cx)
  if e.within or e.made or e.assign then
    return
  end
  local from = overload.type_of(e.expr, cx)
  local to = overload.designator(cx.session, e.type, nil, nil, e.home or cx.home)
  if not castable(from, to) then
    warn(cx, "CAST of %s to %s", name(from), name(to))
  end
end

-- A call of a routine of the database's: its arguments are assigned to its parameters.
local function routine_call(e, r, cx)
  local routine = require("flatql.routine")
  local params = routine.definition(r.row, r.schema).params
  local sig, at = overload.signature(cx.session, r, params), overload.places(params, e) or {}
  for k, a in ipairs(e.args or {}) do
    local i = at[k] or 0
    local t = params[i] and params[i].mode ~= "out" and overload.type_of(a, cx) or nil
    if apart(t, sig[i]) and not (t == "DATE" and kind_of(sig[i]) == "timestamp") then -- (F054)
      warn(cx, "%s for a parameter of type %s", name(t), name(sig[i]))
    end
  end
end

CHECK["call"] = function(e, cx)
  if e.accessor or e.multiset or overload.noted_cast(e) then
    return
  end
  if e.filter then
    condition(e.filter, cx, "FILTER")
  end
  local r = overload.noted(e)
  if r then
    if r.row[3] ~= "method" then
      routine_call(e, r, cx)
    end
    return
  end
  local f = e.std == "similar_substring" and e.std or lower(e.name)
  if not (flagging.STANDARD[f] or e.syntax or e.std) then
    return -- (flagged itself, or an extension's)
  end
  local args, types = e.args or {}, {}
  local letters = ARGUMENTS[f]
  local same = SAME[f] or 0
  if not letters and same == 0 and f ~= "nullif" then
    return
  end
  for k, a in ipairs(args) do
    types[k] = overload.type_of(a, cx)
  end
  for k = 1, letters and #args or 0 do
    ---@cast letters string
    local allowed = LETTER[letters:sub(math.min(k, #letters), math.min(k, #letters))]
    local kind = kind_of(types[k])
    if allowed and kind and not allowed[kind] then
      warn(cx, "%s() of %s", SHOWN[f] or f, name(types[k]))
      return
    end
  end
  if f == "nullif" and args[2] then
    compare("=", args[1], args[2], cx)
  elseif same > 0 then
    matched((SHOWN[f] or f) .. "()", types, math.min(same, #args), cx)
  end
end

---An expression just compiled, with flagging on.
---@param e table
---@param cx table
function M.check(e, cx)
  local fn = CHECK[e.kind]
  if fn and flagging.written(cx.session, e) then
    fn(e, cx)
  end
end

---A condition, compiled already.
---@param e table|false|nil
---@param cx table
---@param what string WHERE...
function M.condition(e, cx, what)
  if e and flagging.written(cx.session, e) then
    condition(e, cx, what)
  end
end

---A value of type t stored in a column (9075-2 9.2).
---@param session table
---@param col table
---@param t string? its designator
---@param node table? what it is written as: the expression, or the query
function M.store(session, col, t, node)
  if not t or not col.type or not flagging.written(session, node) then
    return
  end
  local want = distinct.of_column(session, col)
  if apart(t, want) then
    warn({ session = session }, "%s for a column of type %s", name(t), name(want))
  end
end

---A value of type t that a routine gives for its result or a parameter of a type.
---@param session table
---@param type string the declared one
---@param home string? the session's name of its database
---@param t string?
---@param node table the routine, as written
function M.result(session, type, home, t, node)
  if flagging.written(session, node) then
    local want = overload.designator(session, type, nil, nil, home)
    if apart(t, want) then
      warn({ session = session }, "%s for a result of type %s", name(t), name(want))
    end
  end
end

-- Definitions -----------------------------------------------------------------------------

---The texts of the definitions there are (callers.lua each_text), before a schema statement: how
---many of each kind and text.
---@param session table
---@return table
function M.defined(session)
  local rows, count = {}, {}
  require("flatql.callers").each_text(session, function(x)
    local key = x.kind .. "\0" .. x.text
    rows[x.row], count[key] = true, (count[key] or 0) + 1
  end)
  return { rows = rows, count = count }
end

---What a schema statement has defined since then (defined) is planned, for its warnings: a view's
---query, a routine's or a trigger's body, a generated column, a default, a condition. One that does
---not plan yet gives none.
---@param session table
---@param before table
function M.definitions(session, before)
  local callers = require("flatql.callers")
  local new, count = {}, {}
  callers.each_text(session, function(x)
    local key = x.kind .. "\0" .. x.text
    count[key] = (count[key] or 0) + 1
    if not before.rows[x.row] then
      new[#new + 1] = { x = x, key = key }
    end
  end)
  for _, n in ipairs(new) do
    if count[n.key] > (before.count[n.key] or 0) then -- (else a row made anew: ALTER TABLE)
      callers.plan(session, n.x, function(tree)
        local nodes = {}
        callers.each_node(tree, function(node)
          nodes[node] = true
        end)
        flagging.write(session, nodes)
      end)
    end
  end
end

---The columns of a query's parts (UNION..., VALUES), the types of one place at a time.
---@param session table
---@param what string
---@param types table
---@param n integer
---@param node table the query
function M.matched(session, what, types, n, node)
  if flagging.written(session, node) then
    matched(what, types, n, { session = session })
  end
end

return M
