-- Cursors (the standard's E121; PostgreSQL's direct SQL, portalcmds.c and pquery.c):
-- DECLARE computes a query's rows, FETCH and MOVE go through them, CLOSE ends the cursor,
-- and UPDATE / DELETE ... WHERE CURRENT OF write the table row the cursor is on. The
-- standard's OPEN (E121-04) computes the rows again, when it runs; a cursor closed keeps its
-- declaration, for another OPEN, until a DECLARE of its name.
--
-- A SCROLL cursor FOR UPDATE (F831, F832) shows what was written through it: a row updated is
-- computed again from its table row, one deleted leaves the rows, and the cursor is before
-- the next one (c.between).
--
-- Result sets (T471): the cursors WITH RETURN a procedure leaves open are its CALL's, kept with
-- the caller (the session, or the body with the CALL) by procedure, until it is called again;
-- ALLOCATE's cursor has the first one, and CLOSE gives it the next.
--
-- A procedure's body (routine.lua) has cursors of its own, session.body_cursors: { list, up =
-- those of the CALL around it }, which end with it; a name it does not declare is one around
-- it (PostgreSQL's portals are seen everywhere).
--
-- A SENSITIVE cursor (T231) of one table shows every change: when something was written since
-- its rows were computed, they are computed again before it is used, and it finds its place
-- by the table row it was on (refresh).
--
-- The rows of others are computed when they are declared (insensitive cursors: what is
-- written after does not change them). The position follows PostgreSQL's portal: before the first
-- row (at_start), on row cur, or after the last (at_end), with pos the count PostgreSQL
-- keeps, so that FETCH, MOVE and a NO SCROLL cursor's refusals are PostgreSQL's.
--
-- A cursor reading one table (no join, grouping, DISTINCT, window function or set
-- operator) keeps, for each of its rows, the table's row object it came from (the planner's
-- s.cursor): WHERE CURRENT OF compares the rows of the statement's table with that one. A
-- row deleted since is in the table no longer, and the statement changes nothing.
--
-- One FOR UPDATE of a join (T111) that is one-to-one with one table alone (viewjoin.lua) is of
-- that table's rows, found by the key its query shows.
--
-- A dynamic cursor (9075-2 20.14, 20.15) is of a prepared statement (dynamic.lua): DECLARE ... FOR
-- its name and ALLOCATE ... FOR its extended name open nothing, OPEN binds the values of USING
-- and computes the rows, with the properties of the cursor and over them those of the PREPARE's
-- ATTRIBUTES. An extended name ('c', GLOBAL 'c') is kept apart from the identifiers (extended).
--
-- A cursor ends with the transaction it was declared in (DECLARE outside one is refused),
-- unless WITH HOLD: then a COMMIT keeps it (no more WHERE CURRENT OF), a ROLLBACK ends it.
-- ROLLBACK TO a savepoint ends the cursors declared after it.

local E = require("flatql.error")

local M = {}

local ALL = math.huge

-- The cursors, by name, of the body running, else of the session.
local function cursors(session)
  local body = session.body_cursors
  if body then
    return body.list
  end
  local cs = session.cursors or {}
  session.cursors = cs
  return cs
end

-- The cursors, or the result sets, of the session and of the bodies running: each a table by
-- name.
local function everywhere(session, what)
  local all, body = { session[what] }, session.body_cursors
  while body do
    all[#all + 1] = what == "cursors" and body.list or body.results
    body = body.up
  end
  return ipairs(all)
end

-- The key of an extended name, and what messages call one.
local function extended(scope, name)
  return "\1" .. scope .. "\1" .. name
end

local function shown(name)
  return name:match("^\1%a+\1(.*)$") or name
end

-- The name of a statement's cursor, as cursors() has it.
local function name_of(session, x, param)
  if not x.ext then
    return x.name
  end
  local v = require("flatql.dynamic").eval(session, x.ext.value, param)
  local name = require("flatql.dynamic").identifier(v)
  if not name then
    E.raise("ERROR", 'invalid cursor name "%s"', tostring(v))
  end
  return extended(x.ext.scope or "local", name)
end

-- The cursors a name is declared in: the body's, or the session's for a GLOBAL one.
local function declared_in(session, name)
  if session.body_cursors and name:find("^\1global\1") then
    session.cursors = session.cursors or {}
    return session.cursors
  end
  return cursors(session)
end

-- Whether a cursor of a name is opened in a transaction: a CALL is one for its own.
local function in_transaction(session, name)
  return session.journal.depth > 0 or session.body_cursors ~= nil and not name:find("^\1global\1")
end

-- The open cursor of a name: of the body running, or else around it.
local function get(session, name)
  local body = session.body_cursors
  while body and not body.list[name] do
    body = body.up
  end
  local list = body and body.list or session.cursors
  local c = list and list[name]
  if not c or not c.rows then
    E.raise("ERROR", 'cursor "%s" does not exist', shown(name))
  end
  return c
end

---The plan of an open cursor's query.
---@param session table
---@param name string
---@return table
function M.result(session, name)
  return get(session, name).plan
end

-- A cursor closes; its declaration stays.
local function close(c)
  c.rows, c.base, c.held = nil, nil, nil
end

-- FOR UPDATE OF's columns, by name; nil: all (PostgreSQL's OF names the table).
local function updatable(of, base)
  local def, set = base.def, {}
  for _, x in ipairs(of) do
    local n = x:lower()
    if def.by_name[n] then
      set[n] = true
    elseif n == def.name:lower() or n == base.alias then
      return nil
    else
      E.raise("ERROR", "no such column: %s", x)
    end
  end
  return set
end

-- Its query, planned and run.
local function compute(session, c)
  local dbs = session.dbs
  local current = dbs.current
  dbs.current = c.current -- the database its names were written in
  local ok, plan, rows = pcall(function()
    local plan = require("flatql.planner").select(session, c.select, c.param)
    if c.for_update and not c.sensitive and not plan.cursor then
      local joined, refused = require("flatql.viewjoin").cursor(session, c.select, plan)
      if joined then
        plan.cursor = joined
        return plan, joined.note(plan.run())
      elseif refused then
        E.raise("ERROR", "FOR UPDATE needs a join one-to-one with one table alone, and its key")
      end
    end
    if (c.for_update or c.sensitive) and not plan.cursor then
      E.raise(
        "ERROR",
        "%s without grouping, DISTINCT, window functions or set operators",
        c.for_update and "FOR UPDATE needs a query of one table"
          or "SENSITIVE needs a query of one table"
      )
    end
    return plan, plan.run()
  end)
  dbs.current = current
  if not ok then
    error(plan, 0)
  end
  c.seen = dbs.changes
  return plan, rows
end

-- Its rows are computed, and it is before the first.
local function open(session, c)
  local in_tx = in_transaction(session, c.name)
  local plan, rows = compute(session, c)
  if c.of then
    c.columns = updatable(c.of, plan.cursor)
  end
  c.names, c.rows, c.base, c.plan = plan.names, rows, plan.cursor, plan
  c.changed, c.between, c.last = nil, nil, plan.last
  session.cursors_opened = (session.cursors_opened or 0) + 1
  c.opening = session.cursors_opened -- the order of result sets
  c.cur = 0 -- the row read last (0: before the first, #rows + 1: after the last)
  c.at_start, c.at_end, c.pos = true, false, 0
  c.fetched, c.opened = nil, nil
  c.held = not in_tx or nil -- committed already (autocommit)
  c.savepoints = #session.savepoints
end

-- The parameters of a DECLARE as they are now, for an OPEN later: a statement's param.
local function kept_params(sel, param)
  local vals, seen = {}, {}
  local function walk(node)
    if seen[node] then
      return
    end
    seen[node] = true
    if node.kind == "param" then
      vals[node.index] = param(node)
      return
    end
    for _, v in pairs(node) do
      if type(v) == "table" and getmetatable(v) == nil then
        walk(v)
      end
    end
  end
  walk(sel)
  return function(e)
    return vals[e.index]
  end
end

-- The properties of a cursor from a DECLARE's or ALLOCATE's (x), and what its query says.
local function configure(c, x, q)
  if q.for_update and x.insensitive then
    E.raise("ERROR", "DECLARE INSENSITIVE CURSOR ... FOR UPDATE is not valid")
  elseif q.for_update and x.hold then
    E.raise("ERROR", "DECLARE CURSOR WITH HOLD ... FOR UPDATE is not supported")
  end
  -- Without SCROLL or NO SCROLL, PostgreSQL scrolls a plan that can go backward, and
  -- not one with FOR UPDATE: here every query can.
  c.no_scroll = x.scroll == false or (x.scroll == nil and q.for_update) or nil
  c.hold, c.sensitive, c.with_return, c.scroll = x.hold, x.sensitive, x.with_return, x.scroll
  c.for_update, c.of, c.read_only = q.for_update, q.for_update_of, q.read_only
end

local function for_cursor(q)
  local sel = {}
  for k, v in pairs(q) do
    sel[k] = v
  end
  sel.cursor = true
  return sel
end

---DECLARE name ... CURSOR FOR query: declared, and opened (PostgreSQL's); FOR a prepared
---statement's name: declared.
---@param session table
---@param s table the declare_cursor statement
---@param param fun(e: table): flatql.Value
---@return table result (no rows)
function M.declare(session, s, param)
  local cs = cursors(session)
  if cs[s.name] and cs[s.name].rows then
    E.raise("ERROR", 'cursor "%s" already exists', s.name)
  end
  if s.statement then
    local key = require("flatql.dynamic").key(session, s.statement, param)
    cs[s.name] = { name = s.name, statement = key, declared = s, savepoints = 0 }
    return {}
  end
  local in_tx = session.journal.depth > 0 or session.body_cursors ~= nil
  if not s.hold and not in_tx then
    E.raise("ERROR", "DECLARE CURSOR can only be used in transaction blocks")
  end
  local sel = for_cursor(s.select)
  local c = {
    name = s.name,
    select = sel,
    param = kept_params(sel, param),
    current = session.dbs.current,
  }
  configure(c, s, s)
  open(session, c)
  cs[s.name] = c
  return {}
end

---ALLOCATE an extended name ... CURSOR FOR a prepared statement: declared (20.15).
---@param session table
---@param s table the allocate_cursor statement
---@param param fun(e: table): flatql.Value
---@return table result
function M.allocate_dynamic(session, s, param)
  local name = name_of(session, s, param)
  local cs = declared_in(session, name)
  if cs[name] then
    E.raise("ERROR", 'invalid cursor name "%s": there is a cursor of this name', shown(name))
  end
  local dynamic = require("flatql.dynamic")
  local key = dynamic.key(session, s.statement, param)
  local p = dynamic.query(session, key)
  cs[name] = { name = name, statement = key, declared = s, savepoints = 0, prepared = p }
  return {}
end

-- A dynamic cursor's query, properties and values, as they are for this OPEN (4.33, 20.17).
local function bind(session, c, s, param)
  local dynamic = require("flatql.dynamic")
  local p = dynamic.query(session, c.statement)
  local x = {}
  for _, from in ipairs({ c.declared, p.attributes }) do
    for _, k in ipairs({ "scroll", "hold", "with_return" }) do
      if from[k] ~= nil then
        x[k] = from[k]
      end
    end
    if from.sensitive or from.insensitive or from.asensitive then
      x.sensitive, x.insensitive = from.sensitive, from.insensitive
    end
  end
  configure(c, x, p.stmt)
  c.prepared = p
  c.select, c.current = for_cursor(p.stmt), session.dbs.current
  c.param = dynamic.bound(session, p, dynamic.given(session, p, s, param))
end

---A prepared statement cannot go, nor be prepared again, while a cursor of it is open (20.8
---GR 2).
---@param session table
---@param p table? dynamic.lua's; nil for every statement
function M.unused(session, p)
  for _, list in everywhere(session, "cursors") do
    for name, c in pairs(list) do
      if c.rows and c.statement and (not p or c.prepared == p) then
        E.raise("ERROR", 'cursor "%s" is open: its prepared statement stays', shown(name))
      end
    end
  end
end

---A prepared statement goes: so do the cursors allocated for it (20.8 GR 3).
---@param session table
---@param key string dynamic.lua's
---@param p table the statement
---@return table<string, boolean> names of the cursors of it
function M.forget(session, key, p)
  local names, own = {}, cursors(session)
  for _, list in everywhere(session, "cursors") do
    for name, c in pairs(list) do
      if c.prepared == p or not c.prepared and list == own and c.statement == key then
        names[name] = true
        if name:find("^\1") then
          list[name] = nil
        end
      end
    end
  end
  return names
end

---The cursor a prepared text's WHERE CURRENT OF means, into its name (20.24), and the table of a
---statement written without one (20.23, 20.25).
---@param session table
---@param s table an UPDATE or a DELETE
function M.positioned(session, s)
  local e, cs = s.where, cursors(session)
  if e.prepared then
    local own = e.scope ~= "global" and cs[e.name] and e.name
    local other = extended(e.scope or "local", e.name)
    if own and cs[other] then
      E.raise("ERROR", 'ambiguous cursor name "%s"', e.name)
    end
    e.name, e.prepared = cs[other] and other or own or e.scope and other or e.name, nil
  end
  if not s.table then
    local c = get(session, e.name)
    if not c.base then
      E.raise("ERROR", 'cursor "%s" is not a simply updatable scan of a table', shown(e.name))
    end
    s.schema, s.table = c.base.schema, c.base.def.name
  end
end

---OPEN name: the declared cursor's rows are those of now. One DECLARE opened is opened again
---while nothing has been fetched from it.
---@param session table
---@param s table the open_cursor statement
---@param param fun(e: table): flatql.Value
---@return table result
function M.open(session, s, param)
  local name = name_of(session, s, param)
  local c = declared_in(session, name)[name]
  if not c then
    E.raise("ERROR", 'cursor "%s" does not exist', shown(name))
  elseif c.origin then
    E.raise("ERROR", 'cursor "%s" has the result sets of a procedure: it is not opened', s.name)
  elseif c.rows and (c.opened or c.fetched) then
    E.raise("ERROR", 'cursor "%s" is already open', shown(name))
  elseif c.statement then
    bind(session, c, s, param)
  elseif s.using or s.using_descriptor then
    E.raise("ERROR", "using clause does not match dynamic parameter specifications: none is there")
  end
  if not c.hold and not in_transaction(session, name) then
    E.raise("ERROR", "OPEN can only be used in transaction blocks")
  end
  open(session, c)
  c.opened = true
  return {}
end

local function forward_only(c)
  if c.no_scroll then
    E.raise("ERROR", "cursor can only scan forward")
  end
end

-- The table row a result row is of, as it is now (executor update_row).
local function base_row(session, c, row)
  local moved = session.cursor_moved
  local target, family = c.base.bases[row], c.base.family
  local at = family and family.of[target]
  if at then -- (the row is a table's of the family: subtable.lua)
    local was = at.m.st.was
    local now = was and was[at.row] or at.row
    while moved and moved[now] do
      now = moved[now]
    end
    return now == at.row and target or family.shown(at.m, now)
  end
  local was = c.base.store.was -- (its rows before it was read again, to be written)
  target = was and was[target] or target
  while moved and moved[target] do
    target = moved[target]
  end
  return target
end

-- The rows of a sensitive cursor, if something was written: it is on the row it was on, or
-- when that is gone before the next one that is left.
local function refresh(session, c)
  if not c.sensitive or c.held or c.seen == session.dbs.changes then
    return
  end
  if c.at_start and c.at_end then
    c.at_start, c.at_end = c.cur == 0, c.cur > 0
  end
  local old, first = {}, c.between and c.cur + 1 or c.cur
  if not c.at_start and not c.at_end then
    for k = first, #c.rows do
      old[#old + 1] = base_row(session, c, c.rows[k])
    end
  end
  local plan, rows = compute(session, c)
  c.names, c.rows, c.base, c.plan = plan.names, rows, plan.cursor, plan
  if c.at_start then
    return
  elseif not c.at_end then
    local place = {}
    for k, row in ipairs(rows) do
      place[plan.cursor.bases[row]] = k
    end
    for k, target in ipairs(old) do
      local at = place[target]
      if at then
        local gone = k > 1 or c.between
        c.between = gone and at > 1 or nil
        c.at_start = gone and at == 1 or false
        c.cur = gone and at - 1 or at
        c.pos = c.cur
        return
      end
    end
  end
  c.cur, c.pos, c.at_end, c.between = #rows + 1, #rows, true, nil
end

-- pquery.c PortalRunSelect: count rows (ALL: all) one way, the rows into out when given;
-- the number read.
local function run(c, forward, count, out)
  local rows = c.rows
  local n = 0
  if #rows == 0 and count > 0 then
    c.cur = forward and 1 or 0 -- at both ends; the one it is at when rows come (refresh)
  end
  if forward then
    if c.at_end or count <= 0 then
      return 0
    end
    c.between = nil
    while n < count and c.cur < #rows do
      c.cur = c.cur + 1
      n = n + 1
      if out then
        out[#out + 1] = rows[c.cur]
      end
    end
    if n < count then
      c.cur = #rows + 1
    end
    if n > 0 then
      c.at_start = false
    end
    if count == ALL or n < count then
      c.at_end = true
    end
    c.pos = c.pos + n
    return n
  end
  forward_only(c)
  if c.at_start or count <= 0 then
    return 0
  end
  if c.between then -- the row before it is the next one back
    c.cur, c.pos, c.between = c.cur + 1, c.pos + 1, nil
  end
  while n < count and c.cur > 1 do
    c.cur = c.cur - 1
    n = n + 1
    if out then
      out[#out + 1] = rows[c.cur]
    end
  end
  if n < count then
    c.cur = 0
  end
  if n > 0 and c.at_end then
    c.at_end = false
    c.pos = c.pos + 1
  end
  if count == ALL or n < count then
    c.at_start = true
    c.pos = 0
  else
    c.pos = c.pos - n
  end
  return n
end

-- pquery.c DoPortalRewind
local function rewind(c)
  if c.at_start and not c.at_end then
    return
  end
  forward_only(c)
  c.cur, c.at_start, c.at_end, c.pos, c.between = 0, true, false, 0, nil
end

-- pquery.c DoPortalRunFetch: out nil for MOVE.
local function fetch(c, dir, count, out)
  if dir == "forward" then
    if count < 0 then
      dir, count = "backward", -count
    end
  elseif dir == "backward" then
    if count < 0 then
      dir, count = "forward", -count
    end
  elseif dir == "absolute" then
    c.between = nil -- as on the row before it, to count from
    if count > 0 then
      if count - 1 <= c.pos / 2 then
        rewind(c)
        if count > 1 then
          run(c, true, count - 1)
        end
      else
        local pos = c.pos
        if c.at_end then
          pos = pos + 1 -- need one extra fetch if off end
        end
        if count <= pos then
          run(c, false, pos - count + 1)
        elseif count > pos + 1 then
          run(c, true, count - pos - 1)
        end
      end
      return run(c, true, 1, out)
    elseif count < 0 then
      run(c, true, ALL)
      if count < -1 then
        run(c, false, -count - 1)
      end
      return run(c, false, 1, out)
    end
    rewind(c)
    return run(c, true, 0, out)
  else -- relative
    if count > 0 then
      if count > 1 then
        run(c, true, count - 1)
      end
      return run(c, true, 1, out)
    elseif count < 0 then
      if count < -1 then
        run(c, false, -count - 1)
      end
      return run(c, false, 1, out)
    end
    dir = "forward"
  end
  local forward = dir == "forward"
  if count == 0 then
    local on_row = not c.at_start and not c.at_end and not c.between
    if not out then
      return on_row and 1 or 0
    elseif on_row then
      -- the current row again: back one, then forward one
      run(c, false, 1)
      count, forward = 1, true
    end
  end
  if not forward and count == ALL and not out then
    local n = c.pos
    if n > 0 and not c.at_end then
      n = n - 1
    end
    rewind(c)
    return n
  end
  return run(c, forward, count, out)
end

-- Rows of a cursor, those updated through it as they are now.
local function as_now(session, c, rows)
  for i, row in ipairs(c.changed and rows or {}) do
    if c.changed[row] then
      rows[i] = c.base.values(base_row(session, c, row), row)
    end
  end
end

---FETCH (rows, as a query's) and MOVE (none).
---@param session table
---@param s table the fetch statement
---@param param fun(e: table): flatql.Value
---@return table result
function M.fetch(session, s, param)
  local c = get(session, name_of(session, s, param))
  c.fetched = true
  refresh(session, c)
  if s.move then
    fetch(c, s.dir, s.count, nil)
    return {}
  end
  local out = {}
  fetch(c, s.dir, s.count, out)
  as_now(session, c, out)
  -- (a dynamic cursor's rows leave SQL by the groups its statement was prepared with)
  local groups = nil
  if c.prepared then
    groups = c.prepared.transforms or false
  end
  return { names = c.names, rows = out, last = c.last, transforms = groups, source = c.source }
end

---A cursor for a component procedure of a polymorphic table function (sqlptf.lua), named PTF name:
---over rows that are there, to FETCH the next of.
---@param session table
---@param name string
---@param names string[]
---@param last table[] as a plan's
---@param rows table[]
---@param source any what a descriptor area of the same columns has too (descriptor.lua into)
---@return string key among a body's cursors
---@return table cursor
function M.over(session, name, names, last, rows, source)
  local c = { name = extended("ptf", name), names = names, last = last, rows = rows }
  c.source, c.no_scroll, c.savepoints = source, true, #session.savepoints
  c.cur, c.pos, c.at_start, c.at_end = 0, 0, true, false
  return c.name, c
end

-- A received cursor has the next result set of its sequence.
local function receive(c)
  local set = table.remove(c.sequence, 1)
  c.names, c.rows, c.no_scroll, c.plan = set.names, set.rows, set.no_scroll, set.plan
  c.cur, c.pos, c.at_start, c.at_end, c.between =
    set.cur, set.pos, set.at_start, set.at_end, set.between
  c.hold, c.held, c.savepoints, c.last = set.hold, set.held, set.savepoints, set.last
end

-- The result sets of the procedures called by the body running, else by the session.
local function results(session)
  local owner = session.body_cursors or session
  owner.results = owner.results or {}
  return owner.results
end

---A CALL begins: the result sets of the caller's last one of this procedure go, and the
---cursors that received them.
---@param session table
---@param key string the procedure's
function M.called(session, key)
  results(session)[key] = nil
  for name, c in pairs(cursors(session)) do
    if c.origin == key then
      cursors(session)[name] = nil
    end
  end
end

---A CALL's body ended: its cursors WITH RETURN still open, in the order they were opened.
---@param session table with the body's cursors
---@param max integer how many the procedure returns
---@return table[] sets
---@return boolean more there were more
function M.returned(session, max)
  local open_ones, sets = {}, {}
  for _, c in pairs(session.body_cursors.list) do
    if c.with_return and c.rows then
      open_ones[#open_ones + 1] = c
    end
  end
  table.sort(open_ones, function(a, b)
    return a.opening < b.opening
  end)
  for i = 1, math.min(max, #open_ones) do
    local c = open_ones[i]
    refresh(session, c)
    local set = { names = c.names, rows = {}, hold = c.hold, last = c.last, plan = c.plan }
    if c.scroll then -- all its rows, and its place
      set.cur, set.pos, set.between = c.cur, c.pos, c.between
      set.at_start, set.at_end = c.at_start, c.at_end
    else -- the rows after it
      set.no_scroll = true
      set.cur, set.pos, set.at_start, set.at_end = 0, 0, true, false
    end
    for k = c.scroll and 1 or c.cur + 1, #c.rows do
      set.rows[#set.rows + 1] = c.rows[k]
    end
    as_now(session, c, set.rows)
    sets[i] = set
  end
  return sets, #open_ones > max
end

---Its result sets are the caller's (session has the caller's cursors again).
---@param session table
---@param key string
---@param sets table[]
function M.returning(session, key, sets)
  for _, set in ipairs(sets) do
    set.held = session.journal.depth == 0 and not session.body_cursors or nil
    set.savepoints = #session.savepoints
  end
  results(session)[key] = sets
end

---ALLOCATE name CURSOR FOR PROCEDURE p.
---@param session table
---@param s table the allocate_cursor statement
---@param key string the procedure's
---@return table result
function M.allocate(session, s, key)
  local cs = cursors(session)
  if cs[s.name] and cs[s.name].rows then
    E.raise("ERROR", 'cursor "%s" already exists', s.name)
  end
  local sequence = results(session)[key]
  if not sequence then
    E.raise("ERROR", "no result sets of procedure %s: it has not been called here", s.procedure)
  elseif #sequence == 0 then
    E.raise("ERROR", "no additional result sets returned by procedure %s", s.procedure)
  end
  local c = { name = s.name, origin = key, sequence = sequence, read_only = true }
  receive(c)
  cs[s.name] = c
  return {}
end

---The result set a received cursor is on, for DESCRIBE CURSOR (20.9 SR 3, GR 2).
---@param session table
---@param name string
---@return table c its names, last and plan
function M.structure(session, name)
  local c = cursors(session)[name]
  if not c then
    E.raise("ERROR", 'cursor "%s" does not exist', name)
  elseif not c.origin then
    E.raise("ERROR", 'cursor "%s" is not a received cursor: ALLOCATE one FOR PROCEDURE', name)
  elseif not c.rows then
    E.raise("ERROR", 'cursor "%s" is not open', name)
  end
  return c
end

---Whether a statement of a procedure's body is about a cursor of a prepared statement.
---@param session table
---@param s table
---@return boolean
function M.is_dynamic(session, s)
  local x = s.where and s.where.kind == "current_of" and s.where or s
  local about = s.kind == "open_cursor" or s.kind == "fetch" or s.kind == "close_cursor"
  if x == s and (not about or s.all) then
    return false
  end
  local name = name_of(session, x, function()
    return require("flatql.types").NULL
  end)
  for _, list in everywhere(session, "cursors") do
    if list[name] and list[name].statement then
      return true
    end
  end
  return false
end

---CLOSE name | ALL.
---@param session table
---@param s table the close_cursor statement
---@param param fun(e: table): flatql.Value
---@return table result
function M.close(session, s, param)
  if not s.all then
    local c = get(session, name_of(session, s, param))
    close(c)
    if c.origin and #c.sequence > 0 then
      receive(c)
    end
  else
    for _, c in pairs(cursors(session)) do
      close(c)
    end
  end
  return {}
end

---WHERE CURRENT OF name, compiled over the statement's table (cx.scopes[1]): true for the
---row the cursor is on.
---@param cx table the planner's context
---@param e table { kind = "current_of", name | ext }
---@return table compiled
function M.current_of(cx, e)
  local key = name_of(cx.session, e, cx.param)
  local c, name = get(cx.session, key), shown(key)
  refresh(cx.session, c)
  local sc = cx.scopes[1]
  local tname = sc and sc.def.name or "?"
  if c.held then
    E.raise("ERROR", 'cursor "%s" is held from a previous transaction', name)
  elseif c.read_only then
    E.raise("ERROR", 'cursor "%s" is declared FOR READ ONLY', name)
  end
  local b = c.base
  if
    not b
    or not sc
    or b.schema ~= sc.schema
    or b.def.name:lower() ~= tname:lower()
    or b.family ~= sc.def.family -- (ONLY of one of them: 14.6 SR 6, 14.13 SR 6)
  then
    E.raise("ERROR", 'cursor "%s" is not a simply updatable scan of table "%s"', name, tname)
  elseif c.at_start or c.at_end or c.between then
    E.raise("ERROR", 'cursor "%s" is not positioned on a row', name)
  end
  local target = base_row(cx.session, c, c.rows[c.cur])
  return {
    f = function(row)
      return row == target
    end,
  }
end

-- The current row leaves the rows (a positioned DELETE), until that is undone: the cursor is
-- before the next one, or after the last.
local function leave(session, c)
  local rows, cur = c.rows, c.cur
  local row = table.remove(rows, cur)
  c.cur, c.pos = cur - 1, cur - 1
  if cur > #rows then
    c.cur, c.pos = #rows + 1, #rows
  end
  c.at_start, c.at_end = c.cur == 0, c.cur > #rows
  c.between = c.cur > 0 and not c.at_end or nil
  session.journal:push(function()
    if c.rows ~= rows then
      return -- closed, or opened again
    end
    table.insert(rows, cur, row)
    if c.at_end or c.cur >= cur then
      c.cur, c.pos = c.cur + 1, c.pos + 1
    end
  end)
end

---UPDATE and DELETE ... WHERE CURRENT OF: run by go, and seen by a cursor that shows it.
---@param session table
---@param s table the statement
---@param param fun(e: table): flatql.Value
---@param go fun(): table
---@return table result
function M.write(session, s, param, go)
  local c = get(session, name_of(session, s.where, param))
  if c.columns and s.kind == "update" then
    for _, x in ipairs(s.set) do
      if not c.columns[x.column:lower()] then
        E.raise("ERROR", 'cursor "%s" is not FOR UPDATE OF column "%s"', shown(c.name), x.column)
      end
    end
  end
  local row = c.rows[c.cur]
  local res = go()
  if c.for_update and not c.no_scroll and not c.sensitive and res.changes > 0 then
    if s.kind == "delete" then
      leave(session, c)
    else
      c.changed = c.changed or {}
      c.changed[row] = true
    end
  end
  return res
end

---A row of a table was updated (executor update_row): a cursor on the old one is on the
---new one, until the change is undone: then one on the new one is on the old one.
---@param session table
---@param old table
---@param new table
function M.moved(session, old, new)
  local m = session.cursor_moved
  if not m then
    m = setmetatable({}, { __mode = "k" })
    session.cursor_moved = m
  end
  m[old] = new
  session.journal:push(function()
    m[old], m[new] = nil, old
  end)
end

---The transaction ended: committed (kept) or rolled back. Its cursors end, but WITH HOLD
---ones on a commit.
---@param session table
---@param kept boolean
function M.ended(session, kept)
  for _, sets in pairs(session.results or {}) do
    for i = #sets, 1, -1 do
      local set = sets[i]
      set.savepoints = 0
      set.held = set.held or set.hold and kept or nil
      if not set.held then
        table.remove(sets, i)
      end
    end
  end
  local cs = session.cursors
  if not cs then
    return
  end
  for _, c in pairs(cs) do
    if c.held or not c.rows then
      c.savepoints = 0
    elseif c.hold and kept then
      c.held, c.base, c.savepoints = true, nil, 0
    else
      close(c)
    end
  end
end

---Savepoints were released (session.savepoints without them): the cursors declared since
---are those of the savepoint around them.
---@param session table
function M.released(session)
  local n = #session.savepoints
  for _, list in everywhere(session, "cursors") do
    for _, c in pairs(list) do
      c.savepoints = math.min(c.savepoints, n)
    end
  end
  for _, list in everywhere(session, "results") do
    for _, sets in pairs(list) do
      for _, set in ipairs(sets) do
        set.savepoints = math.min(set.savepoints, n)
      end
    end
  end
end

---ROLLBACK TO the savepoint at index i of session.savepoints (it stays): the cursors
---declared after it end.
---@param session table
---@param i integer
function M.rolled_back_to(session, i)
  for _, list in everywhere(session, "results") do
    for key, sets in pairs(list) do
      if sets[1] and not sets[1].held and sets[1].savepoints >= i then
        list[key] = nil
      end
    end
  end
  for _, list in everywhere(session, "cursors") do
    for _, c in pairs(list) do
      c.seen = nil
      if c.rows and not c.held and c.savepoints >= i then
        close(c)
      end
    end
  end
end

return M
