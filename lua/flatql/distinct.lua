-- Distinct types (the standard's S011; 9075-2 4.7, 11.51, 11.59): CREATE TYPE usd AS
-- decimal(10, 2) makes a type with its source type's values and none of its operators. Its
-- values are compared, ordered and grouped among themselves; CAST, or the two functions the
-- type comes with, usd(5) and decimal(price), go from one type to the other; storing a value
-- converts it. Anything else is an error: 42883 for an operator or a function.
--
-- A type is a row of flatql.types, and to the rest of flatql a domain without constraints
-- (Catalog:domain: distinct): columns store the source type's values. What an expression is
-- of is known by overload.lua's type_of, and M.check looks at each one as it is compiled;
-- without a distinct type in the databases nothing is looked at (M.any).
local E = require("flatql.error")
local T = require("flatql.types")
local overload = require("flatql.overload")

local NULL = T.NULL
local lower = string.lower
local M = {}

local function structured()
  return require("flatql.structured")
end

---Whether a database of the session has a distinct type, or a structured one.
---@param session table?
---@return boolean
function M.any(session)
  local dbs = session and session.dbs
  if not dbs then
    return false
  elseif dbs.catalog and dbs.catalog.rows.types[1] then
    return true
  end
  for _, a in ipairs(dbs.attached or {}) do
    if a.dbs.catalog and a.dbs.catalog.rows.types[1] then
      return true
    end
  end
  return false
end

-- The names of types 9075-2 9.9 calls otherwise than their first word.
local NAMES = {
  INT = "integer",
  INT2 = "smallint",
  INT4 = "integer",
  INT8 = "bigint",
  CHARACTER = "char",
  NCHAR = "char",
  TEXT = "clob",
  NCLOB = "clob",
  DEC = "decimal",
  BOOL = "boolean",
  FLOAT4 = "real",
  FLOAT8 = "double",
  TIMESTAMPTZ = "timestamp",
  TIMETZ = "time",
}

---The function that gives a distinct type's value as its source type, unless CREATE TYPE
---names it (9075-2 9.9).
---@param source string
---@return string
function M.source_name(source)
  local u =
    require("flatql.charset").split(source):upper():gsub("%s*%b()%s*", " "):gsub("^NATIONAL ", "")
  local first = u:match("^[%w_]+") or u
  local out = NAMES[first] or lower(first)
  if u:find("VARYING") then
    out = out == "binary" and "varbinary" or "varchar"
  elseif u:find("LARGE OBJECT") then
    out = out == "binary" and "blob" or "clob"
  end
  return out
end

-- The designator of a distinct type's source type.
local function source_of(session, dom)
  local t = overload.designator(session, dom.base)
  return t == "TEXT" and "CLOB" or t
end
M.source_of = source_of

local KIND = {
  CHAR = "text",
  VARCHAR = "text",
  CLOB = "text",
  TEXT = "text",
  BINARY = "binary",
  VARBINARY = "binary",
  BLOB = "binary",
  SMALLINT = "number",
  INTEGER = "number",
  BIGINT = "number",
  DECIMAL = "number",
  DECFLOAT = "number",
  REAL = "number",
  DOUBLE = "number",
  DATE = "date",
  TIMESTAMP = "date",
  TIMESTAMPTZ = "date",
}

-- Whether a value of type t makes one of a distinct type by CAST or its function: of the
-- source type's kind (the standard takes the types the source type's precedence allows).
local function makes(session, t, dom)
  local source = source_of(session, dom)
  if not t or t == dom.key or t == source then
    return true
  end
  local interval = t:find("^INTERVAL") and source and source:find("^INTERVAL")
  return interval ~= nil or KIND[t] ~= nil and KIND[t] == KIND[source]
end
M.makes = makes

-- Expressions ---------------------------------------------------------------------------

local function no_operator(op, a, b)
  local what = a and overload.name(a) .. " " or ""
  E.raise("ERROR", "operator does not exist: %s%s %s", what, op, overload.name(b))
end

-- Whether values of two types do not go together because of a distinct type in one: rows as their
-- fields, whose names do not count, arrays and multisets as their elements.
local function clash(a, b)
  if not a or not b or a == b or a == "ANY" or b == "ANY" or overload.supertype(a, b) then
    return false
  end
  local x, y = T.row_type(a), T.row_type(b)
  if x and y and x.n == y.n then
    for i = 1, x.n do
      if clash(x.types[i], y.types[i]) then
        return true
      end
    end
    return false
  end
  local of, kind = overload.element_type(a)
  local other, k = overload.element_type(b)
  if of and other and kind == k then
    return clash(of, other)
  end
  return overload.distinct_in(a) ~= nil or overload.distinct_in(b) ~= nil
end

local ORDERS = { ["<"] = true, ["<="] = true, [">"] = true, [">="] = true }

-- Two types that an operator compares: a distinct type only with itself, one whose ordering is
-- EQUALS ONLY by = and <>.
local function compared(op, a, b)
  if clash(a, b) then
    no_operator(op, a, b)
  end
  if (require("flatql.rowvalue").orderings or T.refs) and op ~= "||" then
    local ordering = require("flatql.ordering")
    if ORDERS[op] and (ordering.unordered(a) or ordering.unordered(b)) then
      no_operator(op, a or b, b or a)
    end
    ordering.note(a or b)
  end
end

-- One type for the values of several (9075-2 9.5): with a distinct type, only it.
local function matched(what, types, n)
  local t
  for k = 1, n do
    local u = types[k]
    if clash(t, u) then
      local a, b = overload.name(t), overload.name(u)
      E.raise("ERROR", "%s types %s and %s cannot be matched", what, a, b)
    end
    t = t and u and overload.supertype(t, u) or t or u
  end
end
M.matched = matched

-- The types of a comparison's operand: a row's elements, a subquery's columns.
local function elements(e, cx)
  local out = {}
  if e.kind == "vector" then
    for i, x in ipairs(e.list) do
      out[i] = overload.type_of(x, cx)
    end
    return out, #e.list
  end
  local cols = not e.array and overload.columns(e) -- (ARRAY(SELECT ...) is one value)
  if cols then
    for i, m in ipairs(cols) do
      out[i] = overload.of_column(cx.session, m)
    end
    return out, #cols
  end
  return { overload.type_of(e, cx) }, 1
end
M.elements = elements

local function compare_all(op, left, right, cx)
  local a, n = elements(left, cx)
  local b, m = elements(right, cx)
  if n ~= m then -- a row beside the fields of one
    local x, y = n == 1 and T.row_type(a[1]), m == 1 and T.row_type(b[1])
    a, b = x and x.types or a, y and y.types or b
    n = math.min(#a, #b)
  end
  for i = 1, n do
    compared(op, a[i], b[i])
  end
end

---An expression is no distinct type's value, whatever its source type.
---@param e table|false|nil
---@param cx table
---@param what string what the expression is
---@param wanted string what it must be
function M.refuse(e, cx, what, wanted)
  local t = e and M.any(cx.session) and overload.type_of(e, cx)
  if t and overload.distinct(t) then
    E.raise("ERROR", "%s must be %s, not type %s", what, wanted, overload.name(t))
  end
end

---A condition is no distinct type's value, though its source type is boolean.
---@param e table?
---@param cx table
---@param what string WHERE...
function M.condition(e, cx, what)
  if cx.session and cx.session.flagging then
    require("flatql.typeflag").condition(e, cx, what)
  end
  M.refuse(e, cx, "argument of " .. what, "type boolean")
end
local condition = M.condition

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

-- The built-in functions that take a distinct type's values: which arguments have one type,
-- the call's (true: all of them).
local TAKES = {
  count = {},
  grouping = {},
  typeof = {},
  min = true,
  max = true,
  coalesce = true,
  ifnull = true,
  nullif = true,
  greatest = true,
  least = true,
  any_value = true,
  array_agg = true,
  collect = true,
  first_value = true,
  last_value = true,
  nth_value = { true },
  percentile_disc = { true },
  lead = { true, false, true },
  lag = { true, false, true },
  value_of = true,
  iif = { false, true, true },
}
TAKES["if"] = TAKES.iif

-- Those that order their arguments.
local EXTREME = { min = true, max = true, greatest = true, least = true }

-- The functions of arrays and multisets take a distinct type over one as it is.
local COLLECTIONS = {
  cardinality = true,
  trim_array = true,
  array_max_cardinality = true,
  fusion = true,
  intersection = true,
}

-- Those that make XML of a value of a distinct type, as of one of its source type (9075-14 6.14).
local PUBLISHES =
  { xmlelement = true, xmlforest = true, xmlcast = true, xmlexists = true, xmlquery = true }

local CHECK = {}

CHECK["binary"] = function(e, cx)
  local op = e.op
  if e.deref then
    return
  end
  if op == "AND" or op == "OR" then
    condition(e.left, cx, op)
    condition(e.right, cx, op)
  elseif COMPARISON[op] then
    compare_all(op, e.left, e.right, cx)
  else
    local a, b = overload.type_of(e.left, cx), overload.type_of(e.right, cx)
    if op == "||" then
      a, b = overload.collection(cx.session, a), overload.collection(cx.session, b)
    end
    if overload.distinct(a) or overload.distinct(b) then
      no_operator(op, a or "unknown", b)
    elseif op == "||" then
      compared(op, a, b)
    end
  end
end

CHECK["array"] = function(e, cx)
  local types, n = {}, #e.list
  for i, x in ipairs(e.list) do
    types[i] = overload.type_of(x, cx)
  end
  matched(e.multiset and "MULTISET" or "ARRAY", types, n)
end

-- An operator of multisets: the element types are compared or combined.
local MULTISET_OP = {
  member = "MEMBER OF",
  submultiset = "SUBMULTISET OF",
  union = "MULTISET UNION",
  intersect = "MULTISET INTERSECT",
  except = "MULTISET EXCEPT",
}
CHECK["multiset"] = function(e, cx)
  local op = MULTISET_OP[e.op]
  if op then
    local session = cx.session
    local a, b = overload.type_of(e.args[1], cx), overload.type_of(e.args[2], cx)
    b = overload.collection(session, b)
    if e.op == "member" then
      local of = overload.element_type(b)
      if clash(a, of) then
        no_operator(op, a, b)
      end
    else
      compared(op, overload.collection(session, a), b)
    end
  end
end

CHECK["unary"] = function(e, cx)
  if e.op:upper() == "NOT" then
    condition(e.expr, cx, "NOT")
  else
    local t = overload.type_of(e.expr, cx)
    if overload.distinct(t) then
      no_operator(e.op, nil, t)
    end
  end
end

CHECK["is"] = function(e, cx)
  if not (e.right.kind == "literal" and e.right.value == NULL) then
    compare_all("=", e.left, e.right, cx)
  end
end

CHECK["between"] = function(e, cx)
  compare_all(">=", e.expr, e.low, cx)
  compare_all("<=", e.expr, e.high, cx)
end

CHECK["inlist"] = function(e, cx)
  for _, x in ipairs(e.list or {}) do
    compare_all("=", e.expr, x, cx)
  end
  if e.select or e.table then
    compare_all("=", e.expr, e.select or e, cx)
  end
end

CHECK["quantified"] = function(e, cx)
  compare_all(e.op, e.left, e.select, cx)
end

CHECK["like"] = function(e, cx)
  local a, b = overload.type_of(e.expr, cx), overload.type_of(e.pattern, cx)
  if overload.distinct(a) or overload.distinct(b) then
    no_operator((e.op or "like"):upper(), a or "unknown", b)
  end
end

CHECK["collate"] = function(e, cx)
  local t = overload.type_of(e.expr, cx)
  if overload.distinct(t) then
    E.raise("ERROR", "collations are not supported by type %s", overload.name(t))
  end
end

CHECK["case"] = function(e, cx)
  local types, n = {}, #e.whens
  for i, w in ipairs(e.whens) do
    if e.base then
      compare_all("=", e.base, w.when, cx)
    else
      condition(w.when, cx, "CASE/WHEN")
    end
    types[i] = overload.type_of(w["then"], cx)
  end
  if e["else"] then
    n = n + 1
    types[n] = overload.type_of(e["else"], cx)
  end
  matched("CASE", types, n)
end

-- Whether a value of type from is cast to the type to: a distinct type's by a cast of it
-- (usercast.lua: its own from and to its source type, or a user's), whose key is given; arrays
-- and multisets as their elements are (9075-2 6.13 SR 6).
local function castable(session, from, to, assign)
  local a, b = overload.element_type(from), overload.element_type(to)
  if a and b then
    return castable(session, a, b, assign)
  end
  if T.row_type(from) and T.row_type(to) and overload.distinct_in(to) then
    local cast = require("flatql.usercast").planned(session, from, to, assign)
    if cast == nil then -- (its fields stay as they are, or are cast as any other value)
      return T.row_type(from).n == T.row_type(to).n
    end
    return cast
  end
  if overload.distinct(to) or overload.distinct(from) then
    if not from or not to or from == to then
      return from == nil or from == to
    elseif overload.is_under(from, to) then
      return true
    end
    local cast = require("flatql.usercast").pick(session, from, to, assign)
    return cast and cast.key
  end
  return from == nil or not (overload.distinct_in(from) or overload.distinct_in(to)) or not a
end

CHECK["cast"] = function(e, cx)
  if e.within or e.made then
    return -- (a domain's to its base type; typedview.lua's, which converts nothing)
  end
  local session = cx.session
  local from = overload.type_of(e.expr, cx)
  local to = overload.designator(session, e.type, nil, nil, e.home or cx.home)
  local by = castable(session, from, to, e.assign)
  if not by then
    E.raise("ERROR", "cannot cast type %s to %s", overload.name(from), e.type)
  elseif by ~= true then
    require("flatql.usercast").note(e, by --[[@as table]])
  end
end

CHECK["call"] = function(e, cx)
  if e.accessor or e.multiset or overload.noted(e) or overload.noted_cast(e) then
    return -- (a routine's arguments: routine.lua choose; a type's function: convert; ELEMENT)
  end
  if e.filter then
    condition(e.filter, cx, "FILTER")
  end
  local args = e.args or {}
  local types, any = {}, false
  for k, a in ipairs(args) do
    if e.std == "tablesample" and k > 3 then
      break -- (the row's columns, of any type)
    end
    types[k] = overload.type_of(a, cx)
    if COLLECTIONS[lower(e.name)] then
      types[k] = overload.collection(cx.session, types[k])
    end
    any = any or overload.distinct_in(types[k]) ~= nil
  end
  if not any then
    return
  end
  local name = lower(e.name)
  ---@type table|boolean|nil
  local takes = (not e.std or name == "value_of") and TAKES[name]
  local same, n = {}, 0
  for k = 1, #args do
    local fits = takes == true or type(takes) == "table" and takes[k]
    if name == "iif" or name == "if" then
      fits = k % 2 == 0 or k == #args
    end
    if fits then
      n = n + 1
      same[n] = types[k]
    elseif
      overload.distinct(types[k])
      and not (PUBLISHES[e.std] and not (T.row_type(types[k]) or {}).object)
      and not (type(takes) == "table" and next(takes) == nil)
    then
      local shown = overload.shown(types, #args)
      E.raise("ERROR", "function %s%s does not exist", e.name, shown)
    end
  end
  matched(name:upper(), same, n)
  if require("flatql.rowvalue").orderings or T.refs then
    local ordering = require("flatql.ordering")
    for k = 1, EXTREME[name] and n or 0 do
      ordering.check(same[k], name .. "()")
    end
    for k = 1, (EXTREME[name] or name == "nullif") and n or 0 do
      ordering.note(same[k])
    end
  end
end

---An expression just compiled takes no distinct type's value where it may not.
---@param e table
---@param cx table
function M.check(e, cx)
  local fn = CHECK[e.kind]
  if fn then
    fn(e, cx)
  end
end

-- The distinct types with a function of a name: fn(dom, home) for each along the path a
-- call's names are looked up in, until it gives a value.
local function each_type(session, home, schema, fn)
  local dbs, sqlpath = session.dbs, require("flatql.sqlpath")
  local path = schema and { dbs:database(schema) or schema }
    or home and sqlpath.of(dbs, home)
    or sqlpath.current(session)
  for _, at in ipairs(path) do
    local ok, d, sc = pcall(dbs.unit_of, dbs, at)
    for _, row in ipairs(ok and d.catalog and d.catalog.rows.types or {}) do
      local x = row[1] == sc and fn(d.catalog:domain(sc, tostring(row[2])), at)
      if not x and row[1] == sc and type(row[6]) == "string" then
        x = fn(d.catalog:domain(sc, T.make_ref_type(tostring(row[2]))), at)
      end
      if x then
        return x
      end
    end
  end
  return nil
end

---The distinct type whose function a call names, by its name along the path; nil without one.
---@param session table
---@param e table
---@param home string?
---@return table?
function M.called(session, e, home)
  local name, args = lower(e.name), e.args
  if e.star or e.std or e.over or e.arg_names or e.distinct or not args or #args ~= 1 then
    return nil
  end
  return each_type(session, home, e.schema, function(t)
    return t.to_distinct == name and t
  end)
end

---A call of a distinct type's function (9075-2 11.51 GR): its conversion compiled, or nil
---when it is none.
---@param e table
---@param cx table
---@param compile function the planner's
---@return table?
function M.convert(e, cx, compile)
  local session, name = cx.session, lower(e.name)
  local arg = e.args and e.args[1]
  if e.star or e.std or e.over or e.arg_names or not arg or e.args[2] or e.distinct then
    return nil
  end
  local home = e.home or cx.home
  local dom = M.called(session, e, home)
  local back = false
  for _, u in ipairs(M.units(session)) do
    for _, row in ipairs(u.catalog.rows.types) do
      back = back or u.catalog:domain(row[1], tostring(row[2])).to_source == name
      if type(row[6]) == "string" then
        local ref = u.catalog:domain(row[1], T.make_ref_type(tostring(row[2])))
        back = back or ref.to_source == name
      end
    end
  end
  if not dom and not back then
    return nil
  end
  local x = compile(arg, cx)
  local t = overload.type_of(arg, cx)
  local from = overload.distinct(t)
  local node = { kind = "cast", expr = { kind = "compiled", x = x }, within = true }
  if from and from.to_source == name then
    node.type = from.base
    overload.note_cast(e, source_of(session, from))
  elseif dom and (from == nil and makes(session, t, dom)) then
    node.type = dom.base
    overload.note_cast(e, overload.key(dom))
    if dom.source then -- (an XML type of a schema: its values are valid by it)
      local r, finish = compile(node, cx), require("flatql.domain").caster(session, dom.source)
      return setmetatable({
        f = function(row)
          return finish(r.f(row))
        end,
        const = false,
      }, { __index = r })
    end
  elseif dom and not require("flatql.routine").find(session, e.name, home, e.schema) then
    E.raise("ERROR", "function %s%s does not exist", e.name, overload.shown({ t }, 1))
  else
    return nil
  end
  return compile(node, cx)
end

---Every unit of the session's databases that has a catalog.
---@param session table
---@return table[]
function M.units(session)
  local dbs = session.dbs
  local out = { dbs.catalog and dbs or nil }
  for _, a in ipairs(dbs.attached or {}) do
    out[#out + 1] = a.dbs ~= dbs and a.dbs.catalog and a.dbs or nil
  end
  return out
end

-- Storing -------------------------------------------------------------------------------

-- Values have no type of their own (a usd is a decimal), so that every place that stores one
-- calls assign when it is planned: a column's value in any statement, its DEFAULT, a generated
-- column's expression, what goes to a routine's parameter or result (pass; a CAST with assign).
-- spec/distinct_store_spec.lua has them all.

---The type of a table's column.
---@param session table
---@param col table
---@return string?
function M.of_column(session, col)
  local dom = col.domain
  return dom and dom.key and overload.key(dom)
    or overload.designator(session, dom and dom.base or col.type)
end

-- What a value of type t is converted by for the column name (of type), whose values are want's.
function M.into(session, name, type, want, t, node)
  local usercast = require("flatql.usercast")
  local cast, depth = usercast.stored(session, t, want)
  if cast then
    if node then
      usercast.note(node, cast)
    end
    return cast.row and usercast.converter(session, cast, depth) or nil
  elseif cast == nil then
    return nil
  end
  E.raise(
    "ERROR",
    'column "%s" is of type %s but expression is of type %s',
    name,
    type,
    overload.name(t)
  )
end

local into = M.into

---A value of type t stored in a column: a distinct type's in one of its own or of its source
---type; any other in any (9075-2 9.2, 4.7.5); else by a cast AS ASSIGNMENT (4.11). What that
---one makes of the value is given, nil when it is stored as it is.
---@param session table
---@param col table
---@param t string? its designator
---@param node table? the value's expression, which the cast is noted by (usercast.lua)
---@return (fun(v: any): any)?
function M.assign(session, col, t, node)
  if not t or not col.type or col.self_ref and col.generated then
    return nil
  end
  return into(session, col.name, col.type, M.of_column(session, col), t, node)
end

---What SET x[i] = v stores of a v (assign), its type an element's.
---@param e table the parser's assign_element
---@param cx table
---@return (fun(v: any): any)?
function M.element(e, cx)
  local session = cx.session
  local array, t = overload.type_of(e.of, cx), overload.type_of(e.expr, cx)
  if not t then
    return nil
  end
  local want = overload.element_type(overload.collection(session, array))
  return into(session, e.of.name, overload.name(array), want, t, e.expr)
end

---What SET a.x = v stores of a v (assign), its type the field's.
---@param e table the parser's assign_field
---@param node table v
---@param want string? the field's
---@param cx table
---@return (fun(v: any): any)?
function M.field(e, node, want, cx)
  local t = overload.type_of(node, cx)
  if not t then
    return nil
  end
  return into(cx.session, e.of.name, overload.name(overload.type_of(e.of, cx)), want, t, node)
end

---A value converted by what assign gave.
---@param conv (fun(v: any): any)?
---@param v any
---@return any
function M.put(conv, v)
  if conv then
    return conv(v) -- (which may be false)
  end
  return v
end

---A view's column as assign takes it: of the type of its query's.
---@param session table
---@param col table
---@return table
function M.column(session, col)
  local t = col.meta and overload.of_column(session, col.meta)
  if not overload.distinct_in(t) then
    return col
  end
  return { name = col.name, type = overload.name(t), domain = { key = t, distinct = true } }
end

---Values of a query's columns that go to a routine's parameter or result: assign.
---@param session table
---@param p table { name, type }
---@param home string? the session's name of the routine's database
---@param m table? the query's column (its plan's last)
---@param node table?
---@return (fun(v: any): any)?
function M.pass(session, p, home, m, node)
  if m and M.any(session) then
    local dom = require("flatql.domain").of_cast(session, p.type, home)
    local col = { name = p.name or "", type = p.type, domain = dom }
    return M.assign(session, col, overload.of_column(session, m), node)
  end
  return nil
end

---The columns of two tables a foreign key compares are of one type.
---@param a table the child's column
---@param b table the parent's
---@return boolean
function M.comparable(a, b)
  local x = a.domain and a.domain.key
  local y = b.domain and b.domain.key
  if x and y and a.domain.ref and b.domain.ref then
    return overload.supertype(overload.key(a.domain), overload.key(b.domain)) ~= nil
  end
  return (x or nil) == (y or nil)
end

---The session's name of a type's database.
---@param session table
---@param dom table
---@return string
function M.home(session, dom)
  while dom.element do
    dom = dom.element
  end
  for _, u in ipairs(M.units(session)) do
    local found = u.catalog:domain(dom.schema, dom.name)
    if found and found.key == dom.key then
      return session.dbs:name_of(u, dom.schema)
    end
  end
  return dom.schema
end

---The declared type of a column made for values of a type: a distinct type's name, as the
---column's database finds it; nil when it is another type.
---@param session table
---@param t string? its designator
---@param schema string the column's database
---@return string?
function M.declared(session, t, schema)
  local of, kind = overload.element_type(t)
  if of then
    local name = overload.distinct_in(of) and M.declared(session, of, schema)
    return name and name .. " " .. kind or nil
  end
  local dom = overload.distinct(t)
  local d, sc = session.dbs:unit_of(schema)
  if dom and d.catalog then
    for _, name in ipairs({ dom.name, dom.schema .. "." .. dom.name }) do
      local found = d.catalog:domain(sc, name)
      if found and found.key == dom.key then
        return name
      end
    end
  end
  return dom and dom.base or nil
end

-- CREATE TYPE and DROP TYPE -------------------------------------------------------------

local function writable(session, schema)
  if session.dbs.readonly or session.dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
end
M.writable = writable

---Whether a function of a name and one parameter's type is a distinct type's of the database.
---@param session table
---@param schema string
---@param name string
---@param types string[] the parameters' designators
---@return boolean
function M.taken(session, schema, name, types)
  if #types ~= 1 then
    return false
  end
  local x = each_type(session, nil, schema, function(dom)
    return dom.to_distinct == lower(name) and types[1] == source_of(session, dom)
      or dom.to_source == lower(name) and types[1] == dom.key
  end)
  return x ~= nil
end

---CREATE TYPE [db.]t AS type [FINAL] [CAST (...) WITH f]... (9075-2 11.51); AS (attributes): a
---structured one (structured.lua).
---@param session table
---@param s table
---@return integer
function M.create(session, s)
  local dbs, domain = session.dbs, require("flatql.domain")
  local schema = s.schema and dbs:need_database(s.schema) or dbs.current
  dbs:holds(schema, "type")
  local d, sc = dbs:unit_of(schema)
  if not d.catalog then
    E.raise("ERROR", "cannot create a type in database %s", schema)
  end
  writable(session, schema)
  if domain.taken(session, schema, d, sc, s.name, true) then
    E.raise("ERROR", 'type "%s" already exists', s.name)
  elseif s.attributes then
    structured().create(session, s, schema, d, sc)
    return 0
  end
  local routine, xml = require("flatql.routine"), require("flatql.xmlschema")
  local usercharset = require("flatql.usercharset")
  s = setmetatable({ type = usercharset.declared(session, s.type, schema) }, { __index = s })
  if T.row_type(s.type) then
    E.raise("ERROR", "the source type of a distinct type is no row type (%s)", s.type)
  elseif
    not xml.type_of(s.type)
    and not usercharset.in_type(s.type)
    and (domain.of_cast(session, s.type, schema) or s.type:find(".", 1, true))
  then
    E.raise("ERROR", "the source type of a distinct type is a built-in one, not %s", s.type)
  elseif not overload.designator(session, s.type) then
    E.raise("ERROR", 'type "%s" does not exist', s.type)
  end
  domain.declared(session, s.type, schema)
  local row = { sc, s.name, s.type, s.to_distinct or NULL, s.to_source or NULL, NULL }
  for k = 6, #require("flatql.catalog").SYSTEM.types do
    row[k] = NULL
  end
  session.journal:push(d.catalog:insert_rows({ { "types", row } }))
  local dom = assert(d.catalog:domain(sc, s.name))
  if dom.to_distinct == dom.to_source and s.to_source then
    E.raise("ERROR", "function %s already exists", s.to_source)
  end
  for _, name in ipairs({ s.to_distinct or s.name, s.to_source }) do
    if routine.reserved(session, name) then
      E.raise("ERROR", "%s is a built-in function", name)
    end
  end
  M.check_functions(session, schema, dom)
  return 0
end

---What a distinct type's two functions are called is no routine's of its database, nor another
---type's.
---@param session table
---@param schema string
---@param dom table
function M.check_functions(session, schema, dom)
  local routine = require("flatql.routine")
  for _, f in ipairs({
    { dom.to_distinct, source_of(session, dom) },
    { dom.to_source, overload.key(dom) },
  }) do
    local other = each_type(session, nil, schema, function(t)
      return t ~= dom and t.to_distinct == f[1] and source_of(session, t) == f[2]
    end)
    if other or routine.has(session, schema, f[1], { f[2] }) then
      E.raise("ERROR", "function %s already exists", f[1] .. overload.shown({ f[2] }, 1))
    end
  end
end

---What names a type, or calls the function that makes its values (domain.lua uses), and its
---casts by functions.
---@param session table
---@param x table { d, sc, row }
---@return table[]
function M.uses(session, x)
  local dom = x.d.catalog:domain(x.sc, tostring(x.row[2]))
  local out = require("flatql.domain").uses(session, x, function(node, home)
    if node.kind ~= "call" or type(node.name) ~= "string" then
      return false
    end
    local t = M.called(session, node, node.home or home)
      or structured().called(session, node, node.home or home)
    return t ~= nil and t.key == dom.key
  end, dom.to_distinct)
  for _, c in ipairs(require("flatql.usercast").of_type(session, dom)) do
    out[#out + 1] = c
  end
  return out
end
local uses = M.uses

-- A type by its name: in its database, or along the path; nil without one.
local function find(session, schema, name)
  local dbs = session.dbs
  local path = schema and { dbs:need_database(schema) } or session.path or { "temp", dbs.current }
  for _, at in ipairs(path) do
    local ok, d, sc = pcall(dbs.unit_of, dbs, at)
    for _, row in ipairs(ok and d.catalog and d.catalog.rows.types or {}) do
      if row[1] == sc and lower(tostring(row[2])) == lower(name) then
        return { schema = at, d = d, sc = sc, row = row }
      end
    end
  end
  return nil
end

M.find = find

---DROP TYPE [IF EXISTS] [db.]t, ... [RESTRICT | CASCADE] (9075-2 11.59): what names the type
---or calls its function keeps it, or goes with it.
---@param session table
---@param s table
---@param run fun(s: table)
---@return integer
function M.drop(session, s, run)
  local declare = require("flatql.declare")
  for _, n in ipairs(s.names) do
    local x = find(session, n.schema, n.name)
    if not x then
      if not s.if_exists then
        E.raise("ERROR", 'type "%s" does not exist', n.name)
      end
      declare.notify(session, "notice", 'type "%s" does not exist, skipping', n.name)
    else
      writable(session, x.schema)
      local deps = uses(session, x)
      if #deps > 0 and not s.cascade then
        E.raise("ERROR", "cannot drop type %s because other objects depend on it", x.row[2])
      elseif #deps > 0 then
        local what = #deps == 1 and deps[1].label or #deps .. " other objects"
        declare.notify(session, "notice", "drop cascades to %s", what)
        -- (An ordering that goes with its function leaves the type another row.)
        local name = tostring(x.row[2])
        require("flatql.callers").drop(session, function()
          x.row = x.d.catalog:domain_row(x.sc, name)
          return uses(session, x)[1]
        end, run)
      end
      require("flatql.domain").refuse_values(session, x)
      local dom = x.d.catalog:domain(x.sc, tostring(x.row[2]))
      local cast_of = require("flatql.usercast").rows_of(session, dom)
      session.journal:push(x.d.catalog:edit({ "types", "casts" }, function(_, r)
        if r == x.row or cast_of(r) then
          return false
        end
        return nil
      end))
    end
  end
  return 0
end

return M
