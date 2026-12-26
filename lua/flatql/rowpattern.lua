-- Row pattern recognition (the standard's R010; SQL:2016): t MATCH_RECOGNIZE (...), which
-- parsepattern.lua reads and the planner's FROM asks for. SQLite and PostgreSQL have none. The
-- rules are those of ISO/IEC TR 19075-5:2016 as far as it is public, and of Oracle's and Trino's
-- manuals.
--
-- The rows of the input are sorted by PARTITION BY and ORDER BY. In each partition a match is
-- looked for from the first row on: the pattern's variables are given to consecutive rows, each
-- row meeting its variable's DEFINE condition, and of all ways the pattern's preferred one is
-- taken. After a match AFTER MATCH SKIP says where the next may start.
--
-- The expressions of DEFINE and MEASURES are the planner's, compiled in a context with match
-- (new_match), which the planner asks for columns, aggregates and the calls that are only here.
-- They read the state of the matcher, st:
--
--   rows, lo, hi   the partition's rows; a match reads those from lo to hi
--   from, last     the match's first row and the last one it has so far
--   upto           the row the expression is computed at: what is after it is not seen, but by
--                  FINAL
--   map            row -> the number of its variable
--   places         variable (or union) -> its rows in order
--   stamps         row -> a number of the time it was given to its variable
--   at             in the argument of a navigation or an aggregate: the row it is computed for
--   hidden         row -> whether it is in {- -}: not in the result
--   number         MATCH_NUMBER()
local M = {}

local E = require("flatql.error")
local distinct = require("flatql.distinct")
local T = require("flatql.types")
local realm = require("flatql.realm")
local overload = require("flatql.overload")
local sort = require("flatql.sort")

local NULL = T.NULL
local lower = require("flatql.catalog").lower

local ALL = 0 -- the variable of all rows of a match: a column without a variable's name

-- How many steps a pattern's program may have: {n,m} and PERMUTE are written out in it.
local MAX_STEPS = 100000

local NAVIGATION = { prev = true, next = true, first = true, last = true }
local CALLS = { classifier = true, match_number = true }

-- The matcher -----------------------------------------------------------------------------

-- The program of a pattern: steps { op, x, y } run from the first. "var" x gives the row to the
-- variable x (y: within {- -}), "split" goes on at x, and at y when that fails, "jump" goes to
-- x; "enter" and "again" are around the body of a loop that may match no row: such a round is
-- its last.
local function program(pattern, vars)
  local steps, registers = {}, 0
  local excluded = false
  local function add(op, x, y)
    if #steps >= MAX_STEPS then
      E.raise("TOOBIG", "the row pattern is too large")
    end
    steps[#steps + 1] = { op, x, y }
    return steps[#steps]
  end
  local function here()
    return #steps + 1
  end
  local function may_be_empty(e)
    local k = e.kind
    if k == "var" then
      return false
    elseif k == "repeat" then
      return e.min == 0 or may_be_empty(e.of)
    elseif k == "exclude" then
      return may_be_empty(e.of)
    elseif not e.list then
      return true
    end
    for _, x in ipairs(e.list) do
      if may_be_empty(x) ~= (k ~= "alt") then
        return k == "alt"
      end
    end
    return k ~= "alt"
  end
  local put
  -- One of n ways, the first preferred.
  local function choice(n, way)
    local ends = {}
    for i = 1, n - 1 do
      local s = add("split")
      s[2] = here()
      way(i)
      ends[i] = add("jump")
      s[3] = here()
    end
    way(n)
    for _, s in ipairs(ends) do
      s[2] = here()
    end
  end
  -- The rest of a permutation, the elements in their order preferred.
  local function permute(list)
    if #list == 1 then
      return put(list[1])
    end
    choice(#list, function(i)
      local rest = {}
      for k, x in ipairs(list) do
        if k ~= i then
          rest[#rest + 1] = x
        end
      end
      put(list[i])
      permute(rest)
    end)
  end
  -- What to try first at a split: the body, or for a reluctant quantifier what follows.
  local function ways(s, body, after, reluctant)
    s[2], s[3] = reluctant and after or body, reluctant and body or after
  end
  function put(e)
    local k = e.kind
    if k == "var" then
      add("var", vars[lower(e.name)], excluded)
    elseif k == "exclude" then
      local within = excluded
      excluded = true
      put(e.of)
      excluded = within
    elseif k == "start" or k == "finish" then
      add(k)
    elseif k == "seq" then
      for _, x in ipairs(e.list) do
        put(x)
      end
    elseif k == "alt" then
      choice(#e.list, function(i)
        put(e.list[i])
      end)
    elseif k == "permute" then
      permute(e.list)
    elseif k == "repeat" then
      for _ = 1, e.min do
        put(e.of)
      end
      if e.max then
        local splits = {}
        for i = e.min + 1, e.max do
          splits[#splits + 1] = { add("split"), here() }
          put(e.of)
          if i == e.max then
            break
          end
        end
        for _, s in ipairs(splits) do
          ways(s[1], s[2], here(), e.reluctant)
        end
      else
        local empty = may_be_empty(e.of)
        local at, s = here(), add("split")
        local body, register = here(), nil
        if empty then
          registers = registers + 1
          register = registers
          add("enter", register)
        end
        put(e.of)
        if empty then
          add("again", register, at)
        else
          add("jump", at)
        end
        ways(s, body, here(), e.reluctant)
      end
    end
  end
  put(pattern)
  add("match")
  return steps, registers > 0
end

-- The state of a matcher of n variables. unions: variable -> the unions it is in.
local function new_state(n, unions)
  local st = { map = {}, hidden = {}, places = {}, stamps = {}, number = 0, stamp = 0 }
  for v = 1, n do
    st.places[v] = {}
  end
  st.lists = {}
  for v = 1, n do
    st.lists[v] = { v }
    for _, u in ipairs(unions[v] or {}) do
      table.insert(st.lists[v], u)
    end
  end

  -- Row p is v's.
  function st.give(p, v)
    st.map[p], st.last, st.upto = v, p, p
    st.stamp = st.stamp + 1
    st.stamps[p] = st.stamp
    for _, u in ipairs(st.lists[v]) do
      local list = st.places[u]
      list[#list + 1] = p
    end
  end

  -- The rows from p on are nobody's.
  function st.take(p)
    local map, places, lists = st.map, st.places, st.lists
    for q = st.last, p, -1 do
      for _, u in ipairs(lists[map[q]]) do
        local list = places[u]
        list[#list] = nil
      end
      map[q] = nil
    end
    if p <= st.last then
      st.last, st.upto = p - 1, p - 1
    end
  end

  -- How many of v's rows are not after row p.
  function st.count(v, p)
    if v == ALL then
      return p - st.from + 1
    end
    local list = st.places[v]
    local lo, hi = 0, #list
    if hi == 0 or list[hi] <= p then
      return hi
    end
    while lo < hi do -- the first lo of them are, the one after hi is not
      local mid = math.floor((lo + hi + 1) / 2)
      if list[mid] <= p then
        lo = mid
      else
        hi = mid - 1
      end
    end
    return lo
  end

  -- The kth of v's rows.
  function st.place(v, k)
    if v == ALL then
      return st.from + k - 1
    end
    return st.places[v][k]
  end
  return st
end

-- A match from row p on, the preferred one: whether there is one; its rows are st.from .. st.last.
-- conditions: variable -> its DEFINE condition's function. failed: the places (step and row) that
-- cannot lead to a match, kept from one attempt to the next, when no condition depends on the
-- rows before.
local function attempt(st, steps, conditions, p, failed)
  if st.from then
    st.take(st.from)
  end
  st.from, st.last, st.upto = p, p - 1, p - 1
  local size, rows, hi = #steps, st.rows, st.hi
  local later, at_row, n = {}, {}, 0 -- the choices left: a step, or -register, and a row
  local registers = {}
  local pc = 1
  while true do
    local s = steps[pc]
    local op = s[1]
    local ok = true
    if op == "var" then
      local v = s[2]
      ok = p <= hi
      if ok then
        st.give(p, v)
        st.hidden[p] = s[3]
        local f = conditions[v]
        ok = not f or T.truth(f(rows[p])) == true
      end
      p, pc = p + 1, pc + 1
    elseif op == "split" then
      if failed then
        local key = p * size + pc
        ok = not failed[key]
        failed[key] = true
      end
      if ok then
        n = n + 1
        later[n], at_row[n] = s[3], p
        pc = s[2]
      end
    elseif op == "jump" then
      pc = s[2]
    elseif op == "start" then
      ok, pc = p == st.lo, pc + 1
    elseif op == "finish" then
      ok, pc = p == hi + 1, pc + 1
    elseif op == "enter" then
      n = n + 1
      later[n], at_row[n] = -s[2], registers[s[2]] or 0 -- (put back when what follows fails)
      registers[s[2]], pc = p, pc + 1
    elseif op == "again" then
      pc = registers[s[2]] == p and pc + 1 or s[3]
    else
      return true
    end
    if not ok then
      while n > 0 and later[n] < 0 do
        registers[-later[n]] = at_row[n]
        n = n - 1
      end
      if n == 0 then
        st.take(st.from)
        return false
      end
      pc, p, n = later[n], at_row[n], n - 1
      st.take(p)
    end
  end
end

-- Expressions -----------------------------------------------------------------------------

-- The offset of a navigation, a constant: a function giving it.
local function offset_of(e, name, cx, planner)
  if not planner.is_constant(e) then
    E.raise("ERROR", "the offset of %s() must be a constant", name)
  end
  local f = planner.compile(e, cx.match.outer).f
  return function()
    local v = f({})
    if v == NULL or type(v) ~= "number" or v < 0 or v % 1 ~= 0 then
      E.raise("ERROR", "the offset of %s() must be a non-negative integer", name)
    end
    return v
  end
end

-- x with another function.
local function with(x, f)
  return {
    f = f,
    aff = x.aff,
    t = x.t,
    coll = x.coll,
    explicit = x.explicit,
    xtype = x.xtype,
    name = x.name,
    type = x.type,
    meta = x.meta,
    distinct = x.distinct,
    column = x.column,
  }
end

-- The row up to which a call sees the match: RUNNING, the default, or FINAL.
local function seen_to(m, call)
  local st = m.st
  if not (call.tok and call.tok.semantics == "final") then
    return function()
      return st.upto
    end
  elseif m.defining then
    E.raise("ERROR", "FINAL is not allowed in DEFINE")
  end
  return function()
    return st.last
  end
end

-- What the arguments of a navigation or an aggregate read: rows of one variable (group.var).
local function reads(m, v)
  local g = m.group
  if g.var and g.var ~= v then
    E.raise("ERROR", "%s reads rows of more than one row pattern variable", g.what)
  end
  g.var = v
end

-- fn() with m.group the group of what: its result, and the variable the group read.
local function grouped(m, what, fn)
  if m.group then
    E.raise("ERROR", "%s cannot be within %s", what, m.group.what)
  end
  m.group = { what = what }
  local ok, r = pcall(fn)
  local v = m.group.var
  m.group = nil
  if not ok then
    error(r, 0)
  end
  return r, v
end

-- A condition that reads rows of v other than the current one depends on how the rows before were
-- given away.
local function note(m, v)
  local d = m.defining
  if d and v ~= ALL and v ~= d then
    local own = false
    for _, u in ipairs(m.unions[d] or {}) do
      own = own or u == v
    end
    if not own then
      m.depends = true
    end
  end
end

---The context's column e, x.c of the variable x or c of any row, or nil (planner.lua
---find_column): in an argument of a navigation or an aggregate its value in the row asked for,
---elsewhere in the variable's last row.
local function column(e, cx)
  local m, st = cx.match, cx.match.st
  local v = ALL
  if e.schema then
    return nil
  elseif e.table then
    v = m.vars[lower(e.table)]
    if not v then
      if m.input and lower(m.input) == lower(e.table) then
        E.raise(
          "ERROR",
          'a column in MATCH_RECOGNIZE is qualified by a row pattern variable, not by "%s"',
          e.table
        )
      end
      return nil
    end
  end
  local x = m.lookup(
    { kind = "column", name = e.name, tok = e.tok, quoted = e.quoted, member_of = e.member_of },
    cx
  )
  if not x then
    return nil
  elseif m.group then
    reads(m, v)
    return with(x, x.f)
  end
  note(m, v)
  local xf = x.f
  return with(x, function()
    local k = st.count(v, st.upto)
    if k == 0 then
      return NULL
    end
    return xf(st.rows[st.place(v, k)])
  end)
end

-- CLASSIFIER([x]): the name of the variable that x's last row, or the row asked for, was given to.
local function classifier(e, cx, planner)
  local m, st = cx.match, cx.match.st
  local v, a = ALL, e.args[1]
  if a then
    local named = a.kind == "column" and not a.table and m.vars[lower(a.name)] or nil
    if not named or #e.args > 1 then
      E.raise("ERROR", "%s() takes a row pattern variable", e.name)
    end
    v = named --[[@as integer]]
  end
  local f
  if m.group then
    reads(m, v)
    m.depends = m.depends or m.defining ~= nil
    f = function()
      return m.names[st.map[st.at]] or NULL
    end
  else
    note(m, v)
    f = function()
      local k = st.count(v, st.upto)
      return k > 0 and m.names[st.map[st.place(v, k)]] or NULL
    end
  end
  return { f = f, aff = "text", coll = planner.text_collation }
end

-- PREV, NEXT, FIRST and LAST: x in the row they lead to, NULL without one.
local function navigation(e, cx, name, planner)
  local m, st = cx.match, cx.match.st
  local what = name:upper() .. "()"
  local n = #e.args
  if e.star or n < 1 or n > 2 then
    E.raise("ERROR", "wrong number of arguments to function %s", what)
  end
  -- The logical part, FIRST or LAST of a variable's rows; then the physical one, from there.
  local physical = (name == "prev" or name == "next") and name
  local logical, of = physical and "last" or name, e
  local inner = e.args[1]
  if physical and inner.kind == "call" and not inner.schema then
    local l = lower(inner.name)
    if l == "first" or l == "last" then
      logical, of = l, inner
      if inner.star or #inner.args < 1 or #inner.args > 2 then
        E.raise("ERROR", "wrong number of arguments to function %s()", l:upper())
      end
    end
  end
  for _, c in ipairs({ e, of }) do
    if c.distinct or c.filter or c.order_by or c.arg_names or c.over then
      E.raise("ERROR", "%s takes a value and an offset only", what)
    end
  end
  local x, v = grouped(m, what, function()
    return planner.compile(of.args[1], cx)
  end)
  if not v then
    E.raise("ERROR", "the argument of %s must have a column or CLASSIFIER()", what)
  end
  if logical == "first" or of ~= e and of.args[2] or not physical and n == 2 then
    m.depends = m.depends or m.defining ~= nil
  end
  note(m, v)
  m.looks_back = m.looks_back or physical == "prev"
  local jump = physical and e.args[2] and offset_of(e.args[2], what:sub(1, -3), cx, planner)
  local nth = (of ~= e or not physical) and of.args[2]
  nth = nth and offset_of(nth, logical:upper(), cx, planner)
  local sign = physical == "prev" and -1 or 1
  local xf, upto = x.f, seen_to(m, of)
  return with(x, function()
    local k = st.count(v, upto())
    local skip = nth and nth() or 0
    k = logical == "first" and (skip < k and skip + 1 or 0) or k - skip
    if k < 1 then
      return NULL
    end
    local p = st.place(v, k)
    if physical then
      p = p + sign * (jump and jump() or 1)
      if p < st.lo or p > st.hi then
        return NULL
      end
    end
    local saved = st.at
    st.at = p
    local r = xf(st.rows[p])
    st.at = saved
    return r
  end)
end

-- An aggregate over the rows of a variable up to the row it is computed at. Its state is kept and
-- goes on where the rows it has seen are still the variable's first ones.
local function aggregate(e, cx, d, n, planner)
  local m, st = cx.match, cx.match.st
  local fname = lower(e.name)
  if e.distinct and n ~= 1 and not (n == 2 and fname == "listagg") then
    E.raise("ERROR", "DISTINCT aggregates must have exactly one argument")
  end
  local args, fs, filter, order = {}, {}, nil, {}
  local _, v = grouped(m, e.name .. "()", function()
    local of = e.star and e.tok and e.tok.star_of
    if of then
      local w = m.vars[lower(of.value)]
      if not w then
        E.raise("ERROR", "no such row pattern variable: %s", of.value)
      end
      reads(m, w)
    end
    for i = 1, n do
      args[i] = planner.compile(e.args[i], cx)
      fs[i] = args[i].f
    end
    filter = e.filter and planner.compile(e.filter, cx).f
    for i, o in ipairs(e.order_by or {}) do
      local x = planner.compile(o.expr, cx)
      planner.groupable(o.expr, x, cx, "ORDER BY")
      order[i] = { f = x.f, cmp = planner.cmpfn(x.coll), desc = o.desc == true }
      order[i].nulls_first = not o.desc
      if o.nulls then
        order[i].nulls_first = o.nulls == "first"
      end
    end
  end)
  v = v or ALL
  m.depends = m.depends or m.defining ~= nil
  local least = fname == "min" or fname == "max"
  if least then
    planner.array_order(cx, args[1] or {})
  end
  if args[1] and (least or e.distinct) then
    planner.groupable(e.args[1], args[1], cx, e.distinct and "DISTINCT" or e.name .. "()")
  elseif fname == "percentile_disc" then
    planner.groupable(e.args[1], args[1], cx, "ORDER BY")
  end
  local coll = args[1] and args[1].coll
  local ctx = { types = T, name = e.name, collate = planner.cmpfn(coll), opts = e.opts }
  planner.collecting(d, e, ctx, cx, args)
  local state, seen, stamp -- of the first seen rows; stamp: when the last of them was put
  local buf, upto = {}, seen_to(m, e)
  -- DISTINCT: the values stepped; ORDER BY: the rows' arguments and keys, stepped in that order
  -- when the value is asked for, and the value.
  local keyfns = coll and { coll.key } or nil
  local values, waiting, value
  local sorted, compare = #order > 0, planner.order_compare(order)
  local function by_order(a, b)
    return compare(a.keys, b.keys)
  end
  -- A row counted, unless FILTER or DISTINCT leaves it out.
  local function step(row)
    for a = 1, n do
      buf[a] = fs[a](row)
    end
    if filter and not T.truth(filter(row)) then
      return
    elseif values then
      local key = T.tuple_key(buf, 1, keyfns)
      if values[key] then
        return
      end
      values[key] = true
    end
    if not waiting then
      state = realm.step(d, ctx, state, buf, n)
      return
    end
    local one = { args = {}, keys = {} }
    for a = 1, n do
      one.args[a] = buf[a]
    end
    for i, o in ipairs(order) do
      one.keys[i] = o.f(row)
    end
    waiting[#waiting + 1] = one
  end
  local function f()
    local k = st.count(v, upto())
    local same = state ~= nil and d.trusted and seen <= k
    if same and seen > 0 then -- (the last row given as it was: those before it too)
      same = st.stamps[st.place(v, seen)] == stamp
    end
    if not same then
      state, seen = realm.init(d, ctx), 0
      values, waiting, value = e.distinct and {} or nil, sorted and {} or nil, nil
    end
    local more = k > seen
    local saved = st.at
    for i = seen + 1, k do
      local p = st.place(v, i)
      st.at = p
      step(st.rows[p])
    end
    st.at = saved
    seen, stamp = k, k > 0 and st.stamps[st.place(v, k)]
    if waiting then
      if more or value == nil then
        local rows = {}
        for i, one in ipairs(waiting) do
          rows[i] = one
        end
        sort.sort(rows, by_order)
        local s = realm.init(d, ctx)
        for _, one in ipairs(rows) do
          s = realm.step(d, ctx, s, one.args, n)
        end
        value = realm.final(d, ctx, s)
      end
      return value
    end
    return realm.final(d, ctx, state)
  end
  local x = planner.explicit_coll({ f = f, aff = d.affinity }, args)
  local xt = (n == 1 and least or fname == "percentile_disc") and args[1].xtype
  if xt then
    x.xtype, x.aff = xt, args[1].aff
    x.coll = x.explicit and x.coll or xt.coll
  end
  return x
end

---What a call in a context with match is, if it is one only MATCH_RECOGNIZE has; else nil.
local function call(e, cx, name, planner)
  local semantics = e.tok and e.tok.semantics
  if semantics and not (name == "first" or name == "last") then
    local ok, kind = pcall(cx.realm.find_function, cx.realm, e.name, e.star and 0 or #e.args)
    if not ok or kind ~= "aggregate" then
      E.raise("ERROR", "%s is for aggregates, FIRST and LAST only", semantics:upper())
    end
  end
  if e.schema or e.std or e.accessor then
    return nil
  elseif NAVIGATION[name] then
    return navigation(e, cx, name, planner)
  elseif not CALLS[name] then
    return nil
  elseif e.star or e.distinct or e.filter or e.over or e.order_by then
    E.raise("ERROR", "wrong number of arguments to function %s()", e.name)
  elseif name == "classifier" then
    return classifier(e, cx, planner)
  elseif #e.args > 0 then
    E.raise("ERROR", "wrong number of arguments to function %s()", e.name)
  end
  local st = cx.match.st
  if cx.match.window then
    E.raise("ERROR", "MATCH_NUMBER() is not allowed in a window")
  end
  return {
    f = function()
      return st.number
    end,
    aff = "integer",
  }
end

---The type of such a call (overload.lua of_call), or nil when it is none.
---@param e table
---@param cx table
---@return string?
function M.type_of(e, cx)
  local name = lower(e.name)
  if e.schema then
    return nil
  elseif NAVIGATION[name] then
    return overload.type_of(e.args[1], cx)
  elseif CALLS[name] then
    return name == "classifier" and "VARCHAR" or "BIGINT"
  end
  return nil
end

-- The variables of a clause: numbers of the pattern's, then of the unions; m the context's match.
local function new_match(spec)
  local vars, names, unions = {}, {}, {}
  local function find(e)
    if e.kind == "var" and not vars[lower(e.name)] then
      names[#names + 1] = e.name
      vars[lower(e.name)] = #names
    end
    for _, x in ipairs(e.list or { e.of }) do
      find(x)
    end
  end
  find(spec.pattern)
  local n = #names
  local primary = {}
  for k, v in pairs(vars) do
    primary[k] = v
  end
  for i, u in ipairs(spec.subset) do
    local key = lower(u.name)
    if vars[key] then
      E.raise("ERROR", "row pattern variable %s is defined more than once", u.name)
    end
    vars[key] = n + i
    for _, name in ipairs(u.vars) do
      local v = primary[lower(name)]
      if not v then
        E.raise("ERROR", "SUBSET names %s, which is no variable of PATTERN", name)
      end
      unions[v] = unions[v] or {}
      for _, other in ipairs(unions[v]) do
        if other == n + i then
          E.raise("ERROR", "SUBSET %s names %s more than once", u.name, name)
        end
      end
      table.insert(unions[v], n + i)
    end
  end
  local st = new_state(n + #spec.subset, unions)
  return { vars = vars, primary = primary, names = names, unions = unions, st = st }
end

-- Where the next match may start after one of the rows st.from .. st.last.
local function next_start(st, skip, v)
  local from, last = st.from, st.last
  if last < from or skip.to == "next" then
    return from + 1
  elseif skip.to == "past" then
    return last + 1
  end
  local list = st.places[v]
  local p = list[skip.to == "first" and 1 or #list]
  if not p then
    E.raise("ERROR", "AFTER MATCH SKIP TO %s: no row of the match is %s", skip.var, skip.var)
  elseif p == from then
    E.raise("ERROR", "AFTER MATCH SKIP TO %s: it is the first row of the match", skip.var)
  end
  return p
end

-- The match of a clause, the context of its expressions, over the columns of scopes that lookup
-- finds, and the conditions of its variables, by number.
local function matcher(cx, spec, scopes, lookup, planner)
  local session = cx.session
  local outer = planner.context(session, nil, cx.param)
  local root = cx
  while root.outer do
    root = root.outer
  end
  outer.routine = root.routine

  local m = new_match(spec)
  m.input, m.outer, m.lookup, m.window = spec.input, outer, lookup, spec.window
  local mcx = planner.context(session, nil, cx.param)
  mcx.scopes, mcx.match, mcx.clause = scopes, m, "match"
  function m.column(e, c)
    return column(e, c)
  end
  function m.call(e, c, name)
    return call(e, c, name, planner)
  end
  function m.aggregate(e, c, d, n)
    return aggregate(e, c, d, n, planner)
  end

  local conditions = {}
  for _, d in ipairs(spec.define) do
    local v = m.primary[lower(d.name)]
    if not v then
      E.raise("ERROR", "DEFINE names %s, which is no variable of PATTERN", d.name)
    elseif conditions[v] then
      E.raise("ERROR", "row pattern variable %s is defined more than once", d.name)
    end
    m.defining = v
    conditions[v] = planner.compile(d.expr, mcx).f
    m.defining = nil
    distinct.condition(d.expr, mcx, "DEFINE")
  end
  return m, mcx, conditions
end

-- The variable of AFTER MATCH SKIP TO.
local function skip_target(m, spec)
  if spec.skip.var then
    local target = m.vars[lower(spec.skip.var)]
    if not target then
      E.raise("ERROR", "no such row pattern variable: %s", spec.skip.var)
    end
    return target
  end
  return nil
end

---The plan of t MATCH_RECOGNIZE (...).
---@param cx table the query's it is in
---@param spec table parsepattern.lua's
---@param scope table the input's: { def, base?, from }
---@param get fun(): table[] the input's rows
---@param planner table what the planner gives (planner.lua match_planner)
---@return table plan { names, cols, last, run, origin }
function M.plan(cx, spec, scope, get, planner)
  local session = cx.session
  scope.realm, scope.index, scope.offset = session.realm, 1, 0
  local names, cols, origin, taken = {}, {}, {}, {}
  local function output(name, x, ast, xcx, tok)
    local key = lower(name)
    if tok and taken[key] then
      E.raise("ERROR", "duplicate column name in MATCH_RECOGNIZE: %s", name)
    end
    taken[key] = true
    local i = #names + 1
    names[i], cols[i] = name, planner.column_meta(x)
    cols[i].ast, cols[i].cx, cols[i].of = ast, xcx, x.meta
    return i
  end

  -- PARTITION BY and ORDER BY: columns of the input, by its name too.
  local pcx = planner.context(session, nil, cx.param)
  pcx.scopes[1] = scope
  scope.alias = spec.input
  local function input_column(e, what)
    local x = planner.lookup_name(e, pcx)
    if not x then
      E.raise("ERROR", "no such column: %s", e.table and e.table .. "." .. e.name or e.name)
    end
    if what then
      planner.groupable(e, x, pcx, what)
    end
    return x
  end
  local pfs, pterms, ofs, oterms = {}, {}, {}, {}
  -- Of the input's row: the columns before the measures, and those after them.
  local before, after, given = {}, {}, {}
  for i, e in ipairs(spec.partition or {}) do
    local x = input_column(e, "PARTITION BY")
    pfs[i], pterms[i] = x.f, { cmp = planner.cmpfn(x.coll), nulls_first = true }
    origin[output(x.name, x, e, pcx, true)] = { scope, x.cid }
    before[i], given[x.cid] = x.f, true
  end
  for i, o in ipairs(spec.order or {}) do
    local x = input_column(o.expr, "ORDER BY")
    local desc = o.desc == true
    local nulls_first = not desc
    if o.nulls then
      nulls_first = o.nulls == "first"
    end
    ofs[i] = x.f
    oterms[i] = { cmp = planner.cmpfn(x.coll), desc = desc, nulls_first = nulls_first }
    if spec.all and not given[x.cid] then
      origin[output(x.name, x, o.expr, pcx, true)] = { scope, x.cid }
      before[#before + 1], given[x.cid] = x.f, true
    end
  end

  local m, mcx, conditions = matcher(cx, spec, { scope }, planner.lookup_name, planner)
  local measures = {}
  for i, x in ipairs(spec.measures) do
    local c = planner.compile(x.expr, mcx)
    measures[i] = c.f
    output(x.name, c, x.expr, mcx, true)
  end
  for cid, col in ipairs(spec.all and scope.def.columns or {}) do
    if not given[cid] then
      local e = { kind = "column", name = col.name }
      local x = input_column(e, nil)
      origin[output(x.name, x, e, pcx, true)] = { scope, cid }
      after[#after + 1] = x.f
    end
  end
  if #names == 0 then
    E.raise("ERROR", "MATCH_RECOGNIZE without PARTITION BY and MEASURES has no columns")
  end
  local target = skip_target(m, spec)
  if mcx.correlated or m.outer.correlated then
    cx.correlated = true
  end

  local steps, loops = program(spec.pattern, m.vars)
  local st = m.st
  local nb, nm = #before, #measures

  -- A row of the result: the input's row and the measures, NULL when it is of no match.
  local function put(out, row, matched)
    local r = {}
    for i = 1, nb do
      r[i] = before[i](row)
    end
    for i = 1, nm do
      if matched then
        r[nb + i] = measures[i](row)
      else
        r[nb + i] = NULL
      end
    end
    for i, f in ipairs(after) do
      r[nb + nm + i] = f(row)
    end
    out[#out + 1] = r
  end

  local function partition(out)
    local failed = not m.depends and not loops and {} or nil
    local p, rows = 1, st.rows
    local covered = 0 -- the last row of the matches so far
    st.number = 1
    while p <= st.hi do
      if attempt(st, steps, conditions, p, failed) then
        local last = st.last
        if not spec.all or last < p then
          if spec.all ~= "omit" then
            put(out, rows[p], true)
          end
        else
          for q = p, last do
            if not st.hidden[q] then
              st.upto = q
              put(out, rows[q], true)
            end
          end
        end
        covered = math.max(covered, last)
        p = next_start(st, spec.skip, target)
        st.number = st.number + 1
        failed = failed and {}
      else
        if spec.all == "unmatched" and p > covered then
          put(out, rows[p], false)
        end
        p = p + 1
      end
    end
  end

  local pcmp, ocmp = planner.order_compare(pterms), planner.order_compare(oterms)
  local function run()
    local list = {}
    for i, row in ipairs(get()) do
      local pv, ov = {}, {}
      for k, f in ipairs(pfs) do
        pv[k] = f(row)
      end
      for k, f in ipairs(ofs) do
        ov[k] = f(row)
      end
      list[i] = { row = row, pv = pv, ov = ov }
    end
    if #pfs + #ofs > 0 then
      sort.sort(list, function(a, b)
        local c = pcmp(a.pv, b.pv)
        return c ~= 0 and c or ocmp(a.ov, b.ov)
      end)
    end
    local out = {}
    local i = 1
    while i <= #list do
      local rows, from = {}, i
      repeat
        rows[#rows + 1] = list[i].row
        i = i + 1
      until i > #list or pcmp(list[i].pv, list[from].pv) ~= 0
      if st.from then
        st.take(st.from)
      end
      st.rows, st.lo, st.hi, st.from = rows, 1, #rows, nil
      partition(out)
    end
    return out
  end

  return {
    names = names,
    cols = cols,
    last = cols,
    run = run,
    origin = origin,
    correlated = cx.correlated,
  }
end

-- What a window's pattern may not have.
local function check_window(e)
  if e.kind == "start" or e.kind == "finish" then
    E.raise(
      "ERROR",
      "%s is not allowed in the PATTERN of a window",
      e.kind == "start" and "^" or "$"
    )
  elseif e.kind == "empty" then
    E.raise("ERROR", "() is not allowed in the PATTERN of a window")
  end
  for _, x in ipairs(e.list or { e.of }) do
    check_window(x)
  end
end

---The row pattern of a window (R020; window.lua): the measures by name (in lower case), { index, x,
---ast, cx }, and reduce(rows, finish, whole), which looks for a match from each of the partition's
---rows on, within its frame: up to the row finish(j), whole when that is always the last one.
---It gives the first and the last row of the match by row (the last before the first without one)
---and the measures' values, nil without a match.
---@param cx table the query's
---@param spec table
---@param frame table the window's
---@param lookup fun(e: table, cx: table): table? a column of the query
---@param planner table
---@return table
function M.window(cx, spec, frame, lookup, planner)
  if frame.type ~= "rows" or frame.start.kind ~= "current" then
    E.raise("ERROR", "the frame of a window with PATTERN must be ROWS BETWEEN CURRENT ROW AND ...")
  elseif frame.exclude and frame.exclude ~= "no others" then
    E.raise("ERROR", "the frame of a window with PATTERN takes no EXCLUDE")
  end
  check_window(spec.pattern)
  local m, mcx, conditions = matcher(cx, spec, cx.scopes, lookup, planner)
  local measures, fs = {}, {}
  for i, x in ipairs(spec.measures) do
    local key = lower(x.name)
    if measures[key] then
      E.raise("ERROR", "duplicate measure in a window: %s", x.name)
    end
    local c = planner.compile(x.expr, mcx)
    measures[key], fs[i] = { index = i, x = c, ast = x.expr, cx = mcx }, c.f
  end
  local target = skip_target(m, spec)
  if mcx.correlated or m.outer.correlated then
    cx.correlated = true
  end
  local steps, loops = program(spec.pattern, m.vars)
  local st = m.st
  -- What failed from one row fails from the next too, unless its frame decides it.
  local lasting = not m.depends and not loops
  local shared = lasting and not m.looks_back

  local function reduce(rows, finish, whole)
    if st.from then
      st.take(st.from)
    end
    st.rows, st.from = rows, nil
    local first, last, values = {}, {}, {}
    local failed = shared and whole and {} or nil
    local free = 1 -- the row the next match may start at
    for j = 1, #rows do
      first[j], last[j] = j, j - 1
      if j >= free then
        st.lo, st.hi = j, finish(j)
        local known = failed or lasting and {} or nil
        local p = j
        local found = attempt(st, steps, conditions, p, known)
        while not found and spec.seek and p < st.hi do
          p = p + 1
          found = attempt(st, steps, conditions, p, known)
        end
        if found then
          first[j], last[j] = st.from, st.last
          local v = {}
          for i, f in ipairs(fs) do
            v[i] = f(rows[p])
          end
          values[j] = v
          free = spec.skip.to == "next" and j + 1 or next_start(st, spec.skip, target)
          failed = failed and {}
        end
      end
    end
    return first, last, values
  end
  return { measures = measures, reduce = reduce }
end

-- A measure x whose value f gives.
M.with = with

return M
