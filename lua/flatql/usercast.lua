-- User-defined casts (the standard's S211; 9075-2 4.11, 6.13, 11.63, 11.64): CREATE CAST (usd
-- AS integer) WITH FUNCTION usd_int (usd) lets a function convert the values of one type to
-- another, one of the two a distinct type (distinct.lua), where CAST is written and, AS
-- ASSIGNMENT, where a value is stored (stored; distinct.lua assign).
--
-- A cast is a row of flatql.casts in its types' database, known by the designators of its types
-- (overload.lua). A distinct type comes with two, to and from its source type (11.51), which
-- have no row until DROP CAST: then one without a function. Of several casts to a type, the one
-- converts whose source type is the first in the type precedence list of the value's (6.13 SR
-- 11). Which ones a node converted by is noted (note): what depends on a cast is found by planning
-- the objects' texts.
local E = require("flatql.error")
local T = require("flatql.types")
local overload = require("flatql.overload")

local NULL = T.NULL
local lower = string.lower
local M = {}

-- The columns of flatql.casts.
local C = { schema = 1, source = 2, target = 3, routine = 4, assignment = 5 }

local function same(t)
  return t == "TEXT" and "CLOB" or t
end

---What a cast is known by.
---@param from string
---@param to string
---@return string
function M.key(from, to)
  return same(from) .. "\0" .. same(to)
end

local ENDS = setmetatable({}, { __mode = "k" }) -- the designators of a row's two types

-- The casts with a row, of every database: fn(cast) with { d, row, from, to }.
local function each(session, fn)
  for _, d in ipairs(require("flatql.distinct").units(session)) do
    for _, row in ipairs(d.catalog.rows.casts) do
      local ends = ENDS[row]
      if not ends then
        ends = {}
        for k, at in ipairs({ C.source, C.target }) do
          ends[k] = same(overload.designator(session, tostring(row[at]), d, row[C.schema]))
        end
        ENDS[row] = ends
      end
      if ends[1] and ends[2] then
        fn({ d = d, row = row, from = ends[1], to = ends[2] })
      end
    end
  end
end

-- Whether a row says that a distinct type's own cast is dropped; one with an assignment and no
-- function is the type's own, made again.
local function gone(row)
  return row[C.routine] == NULL and row[C.assignment] == NULL
end

---The cast that converts a value of type from to another type, one of them distinct: { key, row
---(nil: a distinct type's own), d }; nil when there is none.
---@param session table
---@param from string
---@param to string
---@param assign boolean? the value is stored
---@return table?
function M.pick(session, from, to, assign)
  local distinct = require("flatql.distinct")
  from, to = same(from), same(to)
  local dom, other = overload.distinct(to), overload.distinct(from)
  local best, rank, own = nil, math.huge, {}
  each(session, function(x)
    own[M.key(x.from, x.to)] = x
    if x.row[C.routine] ~= NULL and x.to == to and (not assign or x.row[C.assignment] == true) then
      local p = overload.precedence(from, x.from)
      if p and p < rank then
        best, rank = { key = M.key(x.from, to), row = x.row, d = x.d }, p
      end
    end
  end)
  local source, p
  if dom and dom.ref or other and other.ref then
    -- A user-defined representation's two (11.51 GR 3 d), not AS ASSIGNMENT; no other's.
    local ref = dom and dom.ref and dom or other --[[@as table]]
    local t = dom and dom.ref and from or to
    if ref.rep.using and not assign and not (dom and other) then
      source = dom and same(distinct.source_of(session, dom)) or from
      p = dom and distinct.makes(session, t, ref) and 1000 or nil
      p = p or t == same(distinct.source_of(session, ref)) and 1 or nil
    end
  elseif dom and dom.structured and not other then
    source = same(distinct.source_of(session, dom))
    p = require("flatql.structured").makes(session, from, dom) and 1000 or nil
  elseif other and other.structured and not dom then
    source = from
    p = require("flatql.structured").gives(to, assign) and 1000 or nil
  elseif dom and not other then
    source = same(distinct.source_of(session, dom))
    p = overload.precedence(from, source)
    p = p or (assign or distinct.makes(session, from, dom)) and 1000 or nil
  elseif other and not dom then
    source = from
    p = to == same(distinct.source_of(session, other)) and 1 or nil
  end
  if p and p < rank then
    local key = M.key(source, to)
    local x = own[key]
    if not x or not gone(x.row) and not (assign and x.row[C.assignment] == false) then
      local row = x and x.row[C.routine] ~= NULL and x.row or nil -- (one made in its place)
      return { key = key, row = row, d = row and x.d }
    end
  end
  return best
end

-- Compiling -----------------------------------------------------------------------------

local USED = setmetatable({}, { __mode = "k" }) -- the keys of the casts a node converts by

---@param node table
---@param cast string|table a cast's key, or planned's
function M.note(node, cast)
  USED[node] = USED[node] or {}
  if type(cast) == "table" and cast.fields then
    for _, f in pairs(cast.fields) do
      M.note(node, f.cast)
    end
  else
    USED[node][type(cast) == "table" and cast.key or cast] = true
  end
end

local function specific(d, sc, name)
  local routine = require("flatql.routine")
  for _, row in ipairs(d.catalog.rows.routines) do
    if row[1] == sc and lower(routine.specific(row)) == lower(tostring(name)) then
      return row
    end
  end
  return nil
end

-- The cast function of a cast as a function of a value; NULL is not given to it (6.13 GR 2).
local function calls(cx, cast, compile)
  local session, sc = cx.session, cast.row[C.schema]
  local row = specific(cast.d, sc, cast.row[C.routine])
  if not row then
    E.raise("ERROR", "function %s does not exist", tostring(cast.row[C.routine]))
  end
  ---@cast row table
  local held ---@type any
  local x = {
    f = function()
      return held
    end,
  }
  local e = { kind = "call", name = row[2], args = { { kind = "compiled", x = x } } }
  local r = { schema = session.dbs:name_of(cast.d, sc), d = cast.d, sc = sc, row = row }
  local f = require("flatql.routine").call(e, cx, r, compile).f
  return function(v)
    if v == NULL then
      return NULL
    end
    held = v
    return f(nil)
  end
end

-- A function of the elements of an array or a multiset, for the whole (6.13 GR 5).
local function mapped(fn)
  return function(v)
    if not T.is_collection(v) then
      return v
    end
    local out = {}
    for i = 1, v.n do
      out[i] = fn(v[i])
    end
    return require("flatql.array").new(out, v.n, nil, getmetatable(v))
  end
end

-- The casts of a row's fields, each to the one in its place (6.13 SR 5): { fields = { [i] = { cast,
-- depth } }, row (one has a function) }; as M.planned.
local function of_fields(session, a, b, assign, mine)
  if a.n ~= b.n then
    return not mine and nil
  end
  local out
  for i = 1, a.n do
    local from = a.types[i] ~= "ANY" and a.types[i] or nil
    local cast, depth = nil, 0
    if from then
      cast, depth = M.planned(session, from, b.types[i], assign)
    end
    if cast == false then
      return false
    elseif cast then
      out = out or { fields = {} }
      out.fields[i], out.row = { cast = cast, depth = depth }, out.row or cast.row
    end
  end
  return out
end

---The cast that converts a value of type t to the type want, and in how many collections one inside
---the other its values are; nil when the value stays as it is, false when it cannot be converted.
---@param session table
---@param t string
---@param want string?
---@param assign boolean? the value is stored
---@return table|false|nil cast
---@return integer depth
function M.planned(session, t, want, assign)
  local mine, depth = overload.distinct_in(t), 0
  local from, to = t, want
  while from ~= to and to do
    local a, kind = overload.element_type(from)
    local b, other = overload.element_type(to)
    if not a or not b then
      break
    elseif kind ~= other and mine then
      return false, depth
    end
    from, to, depth = a, b, depth + 1
  end
  local x, y = T.row_type(from), T.row_type(to)
  if from == to or overload.is_under(from, to) then
    return nil, depth
  elseif x and y then
    return of_fields(session, x, y, assign, mine), depth
  elseif not to or not (overload.distinct(from) or overload.distinct(to)) then
    if mine then
      return false, depth
    end
    return nil, depth -- no distinct type's
  end
  return M.pick(session, from, to, assign) or false, depth
end

---planned for a value that is stored.
---@param session table
---@param t string
---@param want string?
---@return table|false|nil cast
---@return integer depth
function M.stored(session, t, want)
  return M.planned(session, t, want, true)
end

-- What a cast of planned's makes of a value, its functions called in cx.
local function made(cx, cast, depth, compile)
  local fn
  if cast.fields then
    local fns = {}
    for i, f in pairs(cast.fields) do
      fns[i] = f.cast.row and made(cx, f.cast, f.depth, compile) or nil
    end
    function fn(v)
      if not T.is_row(v) then
        return v
      end
      local out = {}
      for i = 1, v.n do
        out[i] = v[i]
        if fns[i] then
          out[i] = fns[i](v[i])
        end
      end
      return require("flatql.rowvalue").new(out, v.ty)
    end
  else
    fn = calls(cx, cast, compile)
  end
  for _ = 1, depth do
    fn = mapped(fn)
  end
  return fn
end

---What a cast makes of a value that is stored.
---@param session table
---@param cast table pick's, with a function
---@param depth integer stored's
---@return fun(v: any): any
function M.converter(session, cast, depth)
  local planner = require("flatql.planner")
  local cx = planner.context(session, nil, function()
    return NULL
  end)
  return made(cx, cast, depth, planner.compile)
end

---CAST(x AS t) by a cast function, compiled; nil when none is its.
---@param e table
---@param cx table
---@param compile function the planner's
---@return table?
function M.compile(e, cx, compile)
  local session = cx.session
  local to = overload.designator(session, e.type, nil, nil, e.home or cx.home)
  local last = to
  while overload.element_type(last) do
    last = overload.element_type(last)
  end
  local any, fields = false, T.row_type(last)
  each(session, function(x)
    any = any or x.row[C.routine] ~= NULL and (fields ~= nil or x.to == same(last))
  end)
  if not any then
    return nil
  end
  if e.expr.kind == "array" or e.expr.kind == "vector" then
    e.expr.assigned = true
  end
  local x = compile(e.expr, cx)
  local from = overload.type_of(e.expr, cx)
  if not from or not to then
    return nil
  end
  local cast, depth = M.planned(session, from, to, e.assign)
  if not cast or not cast.row then
    return nil
  end
  local g, fn = x.f, made(cx, cast, depth, compile)
  local node = { kind = "cast", type = e.type, home = e.home, assign = e.assign, within = true }
  node.expr = {
    kind = "compiled",
    x = {
      f = function(row)
        return fn(g(row))
      end,
    },
  }
  return compile(node, cx)
end

---Whether a database of the session has a row of a cast.
---@param session table?
---@return boolean
function M.any(session)
  local distinct = require("flatql.distinct")
  if not session or not distinct.any(session) then
    return false
  end
  for _, d in ipairs(distinct.units(session)) do
    if d.catalog.rows.casts[1] then
      return true
    end
  end
  return false
end

-- What depends on casts -----------------------------------------------------------------

-- fn(x, keys, planned, tree) for each object: how often it converts by each cast.
local function each_object(session, fn)
  local callers = require("flatql.callers")
  callers.each_object(session, "", function(x, tree, planned)
    local keys = {}
    callers.each_node(tree, function(node)
      for key in pairs(USED[node] or {}) do
        keys[key] = (keys[key] or 0) + 1
      end
    end)
    fn(x, keys, planned, tree)
  end, true)
end

-- Whether a text that does not plan may use a cast to a type: it has a CAST to it.
local function may_use(session, x, tree, to)
  local home, found = x.schema ~= "temp" and x.schema or nil, false
  require("flatql.callers").each_node(tree, function(node)
    if not found and node.kind == "cast" and type(node.type) == "string" then
      local t = overload.designator(session, node.type, nil, nil, node.home or home)
      while overload.element_type(t) do
        t = overload.element_type(t)
      end
      found = same(t) == to
    end
  end)
  return found
end

-- The objects that convert by a cast, for callers.drop.
local function users(session, from, to)
  local key, out = M.key(from, to), {}
  each_object(session, function(x, keys, planned, tree)
    if keys[key] or not planned and may_use(session, x, tree, same(to)) then
      out[#out + 1] = x
    end
  end)
  return out
end

-- How often each object converts by each cast: { [row] = { [label] = keys } }.
local function conversions(session)
  local out = {}
  each_object(session, function(x, keys)
    if next(keys) then
      out[x.row] = out[x.row] or {}
      out[x.row][x.label] = keys
    end
  end)
  return out
end

-- The label of an object that converts by another cast than before, or nil.
local function changed(before, after)
  for row, labels in pairs(before) do
    for label, keys in pairs(labels) do
      local now = (after[row] or {})[label] or {}
      for key, n in pairs(keys) do
        if (now[key] or 0) < n then
          return label
        end
      end
    end
  end
  return nil
end

local function object(session, x)
  local drop = { kind = "drop_cast", source = x.row[C.source], target = x.row[C.target] }
  return {
    unit = x.d,
    row = x.row,
    schema = session.dbs:name_of(x.d, x.row[C.schema]),
    label = ("cast from %s to %s"):format(overload.name(x.from), overload.name(x.to)),
    drop = drop,
  }
end

---The casts from or to a distinct type that have a function of their own, for callers.drop.
---@param session table
---@param dom table
---@return table[]
function M.of_type(session, dom)
  local key, out = overload.key(dom), {}
  each(session, function(x)
    if (x.from == key or x.to == key) and x.row[C.routine] ~= NULL then
      out[#out + 1] = object(session, x)
    end
  end)
  return out
end

---The casts a routine is the function of, for callers.drop.
---@param session table
---@param row table of flatql.routines
---@return table[]
function M.of_routine(session, row)
  local out = {}
  each(session, function(x)
    local name = x.row[C.routine]
    if name ~= NULL and specific(x.d, x.row[C.schema], name) == row then
      out[#out + 1] = object(session, x)
    end
  end)
  return out
end

---Whether a routine is the function of a cast, and whether of one AS ASSIGNMENT.
---@param session table
---@param row table of flatql.routines
---@return boolean
---@return boolean
function M.function_of(session, row)
  local is, stored = false, false
  for _, x in ipairs(M.of_routine(session, row)) do
    is, stored = true, stored or x.row[C.assignment] == true
  end
  return is, stored
end

---A test of the rows of flatql.casts that are of a distinct type, for its DROP TYPE.
---@param session table
---@param dom table
---@return fun(row: table): boolean
function M.rows_of(session, dom)
  local key, rows = overload.key(dom), {}
  each(session, function(x)
    rows[x.row] = x.from == key or x.to == key
  end)
  return function(row)
    return rows[row] == true
  end
end

-- CREATE CAST and DROP CAST --------------------------------------------------------------

-- A type of a cast: its designator, its distinct type.
local function type_named(session, text, home)
  local domain = require("flatql.domain")
  if T.collection_type(text) then
    E.raise("ERROR", "a cast is not of an array or a multiset, as %s: of its elements", text)
  end
  domain.known(session, text)
  local dom = domain.of_cast(session, text, home)
  if dom and not dom.key then
    E.raise("ERROR", "a cast is not of a domain, as %s", text)
  end
  local t = same(overload.designator(session, text, nil, nil, home))
  if not t then
    E.raise("ERROR", 'type "%s" does not exist', text)
  end
  return t, overload.distinct(t)
end

-- The unit of a distinct type and its database there.
local function place(session, dom)
  for _, d in ipairs(require("flatql.distinct").units(session)) do
    local found = d.catalog:domain(dom.schema, dom.name)
    if found and found.key == dom.key then
      return d, dom.schema
    end
  end
  error("a distinct type of no database")
end

-- Whether a body reads a table or writes one, itself or by a function it calls.
local function reads(session, s, home, seen)
  local callers, routine = require("flatql.callers"), require("flatql.routine")
  local ctes, found = {}, false
  local WRITES = { insert = true, update = true, delete = true, merge = true }
  callers.each_node(s.body, function(node)
    for _, c in ipairs(type(node.ctes) == "table" and node.ctes.list or {}) do
      ctes[lower(tostring(c.name))] = true
    end
  end)
  callers.each_node(s.body, function(node)
    found = found or WRITES[node.kind] == true
    for _, item in ipairs(type(node.from) == "table" and node.from or {}) do
      local table_name = type(item.name) == "string" and not item.args and item.name
      local cte = table_name and not item.schema and ctes[lower(table_name)]
      found = found or table_name and not cte or false
    end
    for _, r in ipairs(found and {} or callers.called(session, node, home)) do
      if not seen[r.row] then
        seen[r.row] = true
        local access = tostring(r.row[8])
        found = found
          or access == "READS SQL DATA"
          or access == "MODIFIES SQL DATA"
          or reads(session, routine.definition(r.row, r.schema), r.schema, seen)
      end
    end
  end)
  return found
end

---Whether the body of a routine reads a table or writes one, itself or by a function it calls.
---@param session table
---@param r table routine.lua's { schema, row }
---@return boolean
function M.reads(session, r)
  local s = require("flatql.routine").definition(r.row, r.schema)
  return reads(session, s, r.schema, { [r.row] = true })
end

-- What a cast function must be (11.63 SR 10).
local function check_function(session, r, from, to)
  local routine = require("flatql.routine")
  local s, name = routine.definition(r.row, r.schema), r.row[2]
  local types = overload.signature(session, r, s.params)
  if #types ~= 1 or types[1] ~= from then
    local shown = overload.name(from)
    E.raise("ERROR", "cast function %s must have one parameter, of type %s", name, shown)
  end
  if s.returns_table or same(overload.designator(session, s.returns, r.d, r.sc)) ~= to then
    E.raise("ERROR", "cast function %s must return type %s", name, overload.name(to))
  elseif r.row[6] ~= true then
    E.raise("ERROR", "cast function %s must be DETERMINISTIC", name)
  end
  local access = tostring(r.row[8])
  if access == "READS SQL DATA" or access == "MODIFIES SQL DATA" then
    E.raise("ERROR", "cast function %s must not be declared %s", name, access)
  elseif reads(session, s, r.schema, { [r.row] = true }) then
    E.raise("ERROR", "cast function %s must not read or write tables", name)
  end
end

---After CREATE OR REPLACE FUNCTION: a cast's function is still one.
---@param session table
---@param r table routine.find's
function M.replaced(session, r)
  each(session, function(x)
    local name = x.row[C.routine]
    if name ~= NULL and specific(x.d, x.row[C.schema], name) == r.row then
      check_function(session, r, x.from, x.to)
    end
  end)
end

-- Which of a distinct type's own two functions a designator x names for a cast between it and
-- its source type (from, to), if any.
local function own_function(session, x, from, to, dom, other)
  local distinct = require("flatql.distinct")
  local d = dom or other
  if dom and other or same(distinct.source_of(session, d)) ~= (dom and from or to) then
    return false
  end
  local name = dom and d.to_distinct or d.to_source
  local t = x.types and #x.types == 1 and same(overload.designator(session, x.types[1]))
  return not x.specific and lower(x.name) == name and (not x.types or t == from)
end

---CREATE CAST (source AS target) WITH FUNCTION f [(type)] [AS ASSIGNMENT] (9075-2 11.63).
---@param session table
---@param s table
---@return integer
function M.create(session, s)
  local distinct, dbs = require("flatql.distinct"), session.dbs
  local from, other = type_named(session, s.source)
  local to, dom = type_named(session, s.target)
  if not dom and not other then
    local a, b = overload.name(from), overload.name(to)
    E.raise("ERROR", "a cast is from or to a distinct type, not from %s to %s", a, b)
  elseif from == to then
    E.raise("ERROR", "source data type and target data type are the same")
  end
  local d, sc = place(session, dom or other)
  local schema = dbs:name_of(d, sc)
  if dom and other then
    local d2, sc2 = place(session, other)
    if d2 ~= d or sc2 ~= sc then
      E.raise("ERROR", "a cast is between types of one database")
    end
  end
  distinct.writable(session, schema)
  local source_type = same(distinct.source_of(session, dom or other))
  local ref = (dom or other).ref and (dom or other) -- (own: with REF USING only)
  local is_own = not (dom and other)
    and not (ref and not ref.rep.using)
    and source_type == (dom and from or to)
  local old
  each(session, function(x)
    old = x.from == from and x.to == to and x.row or old
  end)
  if old and not gone(old) or not old and is_own then
    local a, b = overload.name(from), overload.name(to)
    E.raise("ERROR", "cast from type %s to type %s already exists", a, b)
  end
  local f = s.routine
  local at = f.schema and dbs:need_database(f.schema) or schema
  local x = { schema = at, name = f.name, types = f.types, specific = f.specific }
  x.of, x.method_kind = f.of, f.method_kind
  local kind = f.method_kind and "method" or "function"
  local found, shown = require("flatql.routine").designated(session, x, kind)
  local name = NULL ---@type any
  if found then
    if found.d ~= d or found.sc ~= sc then
      E.raise("ERROR", "a cast is with a function of its types' database")
    end
    check_function(session, found, from, to)
    name = require("flatql.routine").specific(found.row)
  elseif not (is_own and own_function(session, x, from, to, dom, other)) then
    local of = kind == "method" and "method %s does not exist" or "function %s does not exist"
    E.raise("ERROR", of, shown)
  end
  local row = {
    sc,
    other and other.name or s.source,
    dom and dom.name or s.target,
    name,
    s.assignment == true,
  }
  local before = conversions(session)
  if old then
    session.journal:push(d.catalog:edit({ "casts" }, function(_, r)
      return r == old and row or nil
    end))
  else
    session.journal:push(d.catalog:insert_rows({ { "casts", row } }))
  end
  -- An object converts by the cast it was made with.
  local label = next(before) and changed(before, conversions(session))
  if label then
    E.raise(
      "ERROR",
      "cannot create cast from type %s to type %s because other objects depend on "
        .. "the one it goes before: %s",
      overload.name(from),
      overload.name(to),
      label
    )
  end
  return 0
end

---DROP CAST [IF EXISTS] (source AS target) [RESTRICT | CASCADE] (9075-2 11.64).
---@param session table
---@param s table
---@param run fun(s: table)
---@return integer
function M.drop(session, s, run)
  local distinct, declare = require("flatql.distinct"), require("flatql.declare")
  local home = s.schema
  local ok, from, other = pcall(type_named, session, s.source, home)
  if not ok and not s.if_exists then
    error(from, 0)
  end
  local ok2, to, dom = pcall(type_named, session, s.target, home)
  if not ok2 and not s.if_exists then
    error(to, 0)
  end
  local row, d, is_own
  if ok and ok2 then
    each(session, function(x)
      if x.from == from and x.to == to then
        row, d = x.row, x.d
      end
    end)
    local one = dom or other
    if one and not (dom and other) and not (one.ref and not one.rep.using) then
      is_own = same(distinct.source_of(session, one)) == (dom and from or to)
    end
  end
  local a = ok and overload.name(from) or s.source
  local b = ok2 and overload.name(to) or s.target
  if row and gone(row) or not row and not is_own then
    if not s.if_exists then
      E.raise("ERROR", "cast from type %s to type %s does not exist", a, b)
    end
    declare.notify(session, "notice", "cast from type %s to type %s does not exist, skipping", a, b)
    return 0
  end
  local unit, sc = place(session, dom or other)
  d = d or unit
  distinct.writable(session, session.dbs:name_of(d, sc))
  local deps = users(session, from, to)
  if #deps > 0 and not s.cascade then
    local text = "cannot drop cast from type %s to type %s because other objects depend on it"
    E.raise("ERROR", text, a, b)
  elseif #deps > 0 then
    local what = #deps == 1 and deps[1].label or #deps .. " other objects"
    declare.notify(session, "notice", "drop cascades to %s", what)
    require("flatql.callers").drop(session, function()
      return users(session, from, to)[1]
    end, run)
  end
  -- A distinct type's own is recorded as dropped.
  local left = is_own and { sc, s.source, s.target, NULL, NULL } or nil
  if left then
    left[2], left[3] = other and other.name or s.source, dom and dom.name or s.target
  end
  if row then
    session.journal:push(d.catalog:edit({ "casts" }, function(_, r)
      if r == row then
        return left or false
      end
      return nil
    end))
  else
    session.journal:push(d.catalog:insert_rows({ { "casts", left } }))
  end
  return 0
end

return M
