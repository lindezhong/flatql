-- Triggers (trigger.c): the programs of CREATE TRIGGER, found for a table and an event and
-- fired for each row a statement writes. A trigger is a row of flatql.tables (type
-- trigger, sql its CREATE TRIGGER text); its program is that text parsed, its statements'
-- tables put in its database (a TEMP trigger's found as any statement's).
--
-- Firing runs the WHEN clause, then each statement, with session.trigger the program (the
-- planner reads NEW and OLD from session.trig_frame) and session.runs a run of its own (a
-- subquery is computed once per statement of the program). A trigger fires within another
-- up to MAX_DEPTH deep ("triggers nested too deep"); without PRAGMA recursive_triggers one
-- already firing does not fire again (vdbe.c OP_Program's p5). M.run resets what a failed
-- statement leaves of this state (M.reset).
--
-- Two forms (the parser's s.std): SQLite's, a BEGIN ... END body, and the standard's, a
-- statement or BEGIN ATOMIC ... END. The standard's fire after SQLite's, the first made
-- first, within themselves too; an AFTER one's rows are kept in the statement's frame
-- (session.trig_rows, M.statement) and it fires for each when the statement has written all.
-- One FOR EACH STATEMENT fires once: BEFORE from M.begin, AFTER with the frame's others. Its
-- transition tables (REFERENCING NEW TABLE) are the frame's rows, found as CTEs are.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local databases = require("flatql.databases")
local planner = require("flatql.planner")

local lower = string.lower

M.MAX_DEPTH = 1000 -- SQLITE_MAX_TRIGGER_DEPTH (sqliteLimit.h:268)

-- What RAISE(IGNORE) raises: the statement that fired the trigger leaves the row.
M.IGNORE = setmetatable({}, {
  __tostring = function()
    return "RAISE(IGNORE)"
  end,
})

-- The parsed CREATE TRIGGER of a row (its text does not change; a new text is a new row).
local parsed = setmetatable({}, { __mode = "k" })

local function parse(row)
  local s = parsed[row]
  if not s then
    s = require("flatql.parser").parse(tostring(row[6]))[1]
    parsed[row] = s
  end
  return s
end
M.parse = parse

-- Whether a tree has RAISE(IGNORE) (then the trigger runs under pcall).
local function has_ignore(node)
  if node.kind == "raise" and node.action == "ignore" then
    return true
  end
  for _, v in pairs(node) do
    if type(v) == "table" and getmetatable(v) == nil and has_ignore(v) then
      return true
    end
  end
  return false
end

-- A deep copy of a tree (a program's statements are fixed to a database: the parsed text
-- stays as it is).
local function copy(node)
  local out = {}
  for k, v in pairs(node) do
    if type(v) == "table" and getmetatable(v) == nil then
      out[k] = copy(v)
    else
      out[k] = v
    end
  end
  return out
end

---What a trigger's statements call its rows: NEW's name and OLD's, lower-cased (REFERENCING's).
---@param s table { refs }
---@return string new, string old
function M.row_names(s)
  local names = { new = "new", old = "old" }
  for _, r in ipairs(s.refs or {}) do
    if not r.table then
      names[r.which] = lower(r.name)
    end
  end
  return names.new, names.old
end

---The names of a trigger's transition tables, lower-cased: they hide its database's tables
---(planner.fix_schema's ctes). Nil when it has none.
---@param s table { refs }
---@return table<string, true>?
function M.transition_names(s)
  local out
  for _, r in ipairs(s.refs or {}) do
    if r.table then
      out = out or {}
      out[lower(r.name)] = true
    end
  end
  return out
end

---What session.ctes is for a trigger's WHEN and statements: its transition tables (rows of
---its table, def), or nil when it has none. events: the rows written, each { new, old }
---(none: it is only planned).
---@param s table { refs }
---@param def table
---@param events table[]?
---@return table?
function M.transitions(s, def, events)
  local list
  for _, r in ipairs(s.refs or {}) do
    if r.table then
      local rows = {}
      for k, e in ipairs(events or {}) do
        rows[k] = r.which == "new" and e[1] or e[2]
      end
      list = list or {}
      list[lower(r.name)] = { name = r.name, transition = def, rows = rows }
    end
  end
  return list and { list = list } or nil
end

---Refuse what the standard's form may not say (PostgreSQL's CreateTriggerFiringOn).
---@param s table the create_trigger statement
---@param def table its table's definition
function M.check_form(s, def)
  if s.timing == "instead" then
    if s.each ~= "row" then
      E.raise("ERROR", "INSTEAD OF triggers must be FOR EACH ROW")
    elseif s.when then
      E.raise("ERROR", "INSTEAD OF triggers cannot have WHEN conditions")
    elseif s.columns then
      E.raise("ERROR", "INSTEAD OF triggers cannot have column lists")
    end
  end
  local seen, names = {}, {}
  for _, r in ipairs(s.refs or {}) do
    local what = r.which:upper() .. (r.table and " TABLE" or " ROW")
    local name = lower(r.name)
    if r.table and s.timing ~= "after" then
      E.raise("ERROR", "transition table name can only be specified for an AFTER trigger")
    elseif r.table and def.foreign then
      E.raise("ERROR", "triggers on foreign tables cannot have transition tables")
    elseif not r.table and s.each == "statement" then
      E.raise("ERROR", "%s can only be specified for a FOR EACH ROW trigger", what)
    elseif s.event == "insert" and r.which == "old" then
      E.raise("ERROR", "%s can only be specified for a DELETE or UPDATE trigger", what)
    elseif s.event == "delete" and r.which == "new" then
      E.raise("ERROR", "%s can only be specified for an INSERT or UPDATE trigger", what)
    elseif seen[what] then
      E.raise("ERROR", "%s cannot be specified multiple times", what)
    elseif names[name] then
      E.raise("ERROR", "%s name and %s name cannot be the same", names[name], what)
    end
    seen[what], names[name] = true, what
  end
  local new_name, old_name = M.row_names(s)
  if s.event == "update" and s.each == "row" and new_name == old_name then
    E.raise("ERROR", "OLD ROW name and NEW ROW name cannot be the same") -- NEW AS old
  end
end

-- A trigger's program on a table (def) found by schema: { key, name, timing, event,
-- columns (lower-cased names, UPDATE OF's) or nil, when, body, def, has_new, has_old,
-- new_name, old_name, refs, has_ignore, std, place (the order the standard's fire in),
-- once (FOR EACH STATEMENT), tables (has transition tables) }.
-- db: the database the trigger is in as the session names it, or nil for a TEMP one.
local function program(row, def, db, place)
  local s = parse(row)
  local body, when = s.body, s.when
  local tables = M.transition_names(s)
  local once = s.std and s.each == "statement"
  if db then
    body, when = copy(body), when and copy(when)
    for _, st in ipairs(body) do
      planner.fix_schema(st, db, nil, tables)
    end
    if when then
      planner.fix_schema(when, db, nil, tables)
    end
  end
  local cols
  if s.columns then
    cols = {}
    for _, c in ipairs(s.columns) do
      cols[lower(c)] = true
    end
  end
  local new_name, old_name = M.row_names(s)
  return {
    std = s.std,
    refs = s.refs,
    place = place,
    once = once,
    tables = tables ~= nil,
    new_name = new_name,
    old_name = old_name,
    key = row[1] .. "\0" .. lower(row[2]),
    name = row[2],
    timing = s.timing,
    event = s.event,
    columns = cols,
    when = when,
    body = body,
    def = def,
    has_new = s.event ~= "delete" and not once,
    has_old = s.event ~= "insert" and not once,
    has_ignore = has_ignore(s),
    variants = {},
  }
end

---Whether a program of the standard's form fires before another: TEMP ones (their places
---are negative) first, then the first made.
---@param a table
---@param b table
---@return boolean
function M.earlier(a, b)
  return a.place < b.place
end

-- The programs of a table (schema: the name it is found by): SQLite's form, TEMP ones
-- first, each database's latest first (SQLite puts a new trigger at the head of the table's
-- list); then the standard's, TEMP ones first, in the order made.
local function collect(session, schema, def)
  local dbs = session.dbs
  local lname = lower(def.name)
  local out, std = {}, {}
  local tdef = def
  if def.view then
    tdef = planner.view_def(session, schema, def) -- NEW and OLD are rows of its query
  end
  local function scan(cat, sc, db, check)
    local rows = cat.rows.tables
    for k = #rows, 1, -1 do
      local row = rows[k]
      if row[1] == sc and row[3] == "trigger" then
        local s = parse(row)
        if check(s) then
          local list = s.std and std or out
          list[#list + 1] = program(row, tdef, db, db and k or k - #rows - 1)
        end
      end
    end
  end
  -- TEMP triggers on this table: its name as written, found as the trigger names it (a
  -- TEMP table's, or another database's).
  scan(dbs.catalog, "temp", nil, function(s)
    if lower(s.table) ~= lname then
      return false
    end
    local ok, sc = pcall(dbs.find, dbs, s.table_schema, s.table)
    return ok and sc == schema
  end)
  if schema ~= "temp" then
    local unit, sc = dbs:unit_of(schema)
    scan(unit.catalog, sc, schema, function(s)
      return lower(s.table) == lname
    end)
  end
  -- Those of its supertables fire for its rows too, as their rows (9075-2 15.7, 15.10, 15.13):
  -- above.
  local above
  for _, up in ipairs(def.under and require("flatql.inherit").above(def) or {}) do
    local list = M.of(session, schema, up.def) ---@type table?
    for _, tr in ipairs(list or {}) do
      if not (list and list.above and list.above[tr]) then -- (its own)
        above = above or {}
        above[tr] = up
        local to = tr.std and std or out
        to[#to + 1] = tr
      end
    end
  end
  table.sort(std, M.earlier)
  for _, tr in ipairs(std) do
    out[#out + 1] = tr
  end
  out.above = above
  return out[1] and out or false
end

---The triggers of a table, or nil when it has none: { program... } (cached for the
---session while no definition changes).
---@param session table
---@param schema string the name the table is found by
---@param def table
---@return table[]?
function M.of(session, schema, def)
  local gen = session.dbs:generation()
  local cache = session.trigger_cache
  if not cache or cache.gen ~= gen then
    cache = { gen = gen, by = {} }
    session.trigger_cache = cache
  end
  -- By definition: a definition is of one table of one database (a new one after a change).
  local list = cache.by[def]
  if list == nil then
    list = collect(session, schema, def)
    cache.by[def] = list
  end
  return list or nil
end

-- A trigger that fires planned once while its program is (M.of's cache: the catalog's
-- generation), before the statement writes a row: SQLite compiles the programs with the
-- statement, so their errors come first (no such column: new.x).
local function checked(session, tr)
  if not tr.checked then
    require("flatql.alter").check_trigger(session, tr.def, {
      event = tr.event,
      refs = tr.refs,
      std = tr.std,
      each = tr.once and "statement" or "row",
      when = tr.when and copy(tr.when),
      body = copy(tr.body),
    })
    tr.checked = true
  end
end

-- Whether a trigger fires for an event (cids: the columns an UPDATE sets, UPDATE OF's).
local function fires_for(tr, event, def, cids)
  if tr.event ~= event then
    return false
  elseif not (tr.columns and cids) then
    return true
  end
  for _, cid in ipairs(cids) do
    if tr.columns[lower(def.columns[cid].name)] then
      return true
    end
  end
  return false
end

---The triggers of a table a row fires for an event, split by timing: before, after, instead
---(a view's; each nil when none). For UPDATE, cids: the columns the statement sets (UPDATE
---OF fires for those). One FOR EACH STATEMENT is among AFTER's when it has transition
---tables: it takes the rows; M.begin fires them. rows: none of those (REPLACE's deletes).
---@param session table
---@param list table? M.of's
---@param event string
---@param def table
---@param cids integer[]?
---@param rows boolean?
---@return table[]?, table[]?, table[]?
function M.select(session, list, event, def, cids, rows)
  if not list then
    return nil, nil, nil
  end
  local before, after, instead
  for _, tr in ipairs(list) do
    local fires = fires_for(tr, event, def, cids)
    if fires and tr.once then
      checked(session, tr)
      fires = tr.tables and not rows
    end
    if fires and tr.timing == "before" then
      before = before or {}
      before[#before + 1] = tr
    elseif fires and tr.timing == "after" then
      after = after or {}
      after[#after + 1] = tr
    elseif fires then
      instead = instead or {}
      instead[#instead + 1] = tr
    end
  end
  for _, l in ipairs({ before or false, after or false, instead or false }) do
    for _, tr in ipairs(l or {}) do
      checked(session, tr)
    end
    if l then
      l.above = list.above
    end
  end
  return before, after, instead
end

-- The statements of a program under the firing statement's conflict algorithm, which
-- replaces theirs (trigger.c codeTriggerProgram: orconf, when the statement has one).
local function statements(tr, alg)
  if not alg then
    return tr.body
  end
  local v = tr.variants[alg]
  if not v then
    v = {}
    for i, st in ipairs(tr.body) do
      if st.kind == "select" or st.alg == alg then
        v[i] = st
      else
        local c = {}
        for k, x in pairs(st) do
          c[k] = x
        end
        c.alg = alg
        v[i] = c
      end
    end
    tr.variants[alg] = v
  end
  return v
end

-- A WHEN clause compiled (once while the definitions stay).
local function when_of(session, tr)
  local gen = session.dbs:generation()
  if tr.when_x and tr.when_gen == gen and not tr.tables then -- (a table's rows: this firing's)
    return tr.when_x
  end
  local cx = planner.context(session, nil, function()
    return T.NULL
  end)
  tr.when_x, tr.when_gen = planner.compile(tr.when, cx), gen
  return tr.when_x
end

-- The run of a program: its WHEN, then its statements (exec, the executor's).
local function body(session, tr, alg)
  if tr.when and T.truth(when_of(session, tr).f({})) ~= true then
    return
  end
  for _, st in ipairs(statements(tr, alg)) do
    session.runs = {} -- a run of its own (planner rows_of)
    M.exec(session, st)
  end
end

-- f(...) at a depth of triggers: every STACK_EVERY levels in a coroutine of its own, whose
-- stack is new (LuaJIT's Lua stack holds some 700 levels of a trigger inserting into its
-- own table; MAX_DEPTH is SQLite's 1000).
local STACK_EVERY = 64

local function finish(ok, ...)
  if not ok then
    error((...), 0)
  end
  return ...
end

local function at_depth(depth, f, ...)
  if depth % STACK_EVERY ~= STACK_EVERY - 1 then
    return f(...)
  end
  local co = coroutine.create(f)
  return finish(coroutine.resume(co, ...))
end

-- Run a program for a row, a level deeper (ctes: its transition tables, M.transitions).
-- Whether it raised IGNORE.
local function run(session, tr, new, old, alg, unset, tables)
  local depth = session.trig_depth or 0
  if depth >= M.MAX_DEPTH then
    E.raise("ERROR", "triggers nested too deep") -- vdbe.c:7831
  end
  local active = session.trig_active
  local key = tr.key
  local trigger, frame, runs, ctes, rows =
    session.trigger, session.trig_frame, session.runs, session.ctes, session.trig_rows
  -- (nor a procedure's parameters: routine.lua)
  local scope = session.routine_body
  session.routine_body = nil
  -- changes() and last_insert_rowid() as the firing found them, once it ends (vdbe.c
  -- OP_Program, sqlite3VdbeFrameRestore).
  local nch, last = session.n_changes, session.last_rowid
  session.trigger, session.trig_frame = tr, { new = new, old = old, unset = unset }
  session.ctes, session.trig_depth = tables, depth + 1
  active[key] = (active[key] or 0) + 1
  local ok, err = true, nil
  if tr.has_ignore then
    ok, err = at_depth(depth, pcall, body, session, tr, alg)
  else
    at_depth(depth, body, session, tr, alg)
  end
  local n = active[key] - 1
  active[key] = n > 0 and n or nil
  session.trigger, session.trig_frame, session.runs, session.ctes = trigger, frame, runs, ctes
  session.trig_rows, session.routine_body = rows, scope
  session.trig_depth = depth
  session.n_changes, session.last_rowid = nch, last
  if not ok and err ~= M.IGNORE then
    error(err, 0)
  end
  return not ok
end

-- The rows a trigger has in a frame, each { new, old }.
local function events_of(frame, tr)
  local events = frame[tr]
  if not events then
    events = {}
    frame[tr], frame[#frame + 1] = events, tr
  end
  return events
end

---Fire the triggers of a list for a row: new (INSERT, UPDATE), old (UPDATE, DELETE); an
---AFTER one of the standard's form when the statement ends (M.statement).
---unset: a BEFORE INSERT's row without its INTEGER PRIMARY KEY yet. alg: the firing
---statement's conflict algorithm (SQLite's triggers' statements take it). Whether one
---raised IGNORE.
---@param session table
---@param list table
---@param new table?
---@param old table?
---@param alg string?
---@param unset boolean?
---@return boolean
function M.fire(session, list, new, old, alg, unset)
  local active = session.trig_active
  if not active then
    active = {}
    session.trig_active = active
  end
  local pending, settled = session.pending, false
  local ignored = false
  local row, was = new, old
  for _, tr in ipairs(list) do
    if list.above then -- a supertable's trigger has the row as that table's
      local up = list.above[tr]
      new, old = row, was
      if up then
        new, old = row and up.read(row), was and up.read(was)
      end
    end
    if tr.std and tr.timing == "after" then
      local events = events_of(session.trig_rows, tr)
      events[#events + 1] = { new, old }
    elseif tr.std or session.recursive_triggers or not active[tr.key] then
      -- A program sees every row deleted so far gone (databases.mark_dead); its own DELETEs
      -- settle when each of its statements ends.
      if pending and not settled then
        databases.settle_all(session, pending)
        session.pending, settled = nil, true
      end
      if run(session, tr, new, old, not tr.std and alg or nil, unset) then
        ignored = true
        break
      end
    end
  end
  session.pending = pending
  return ignored
end

---An INSERT, UPDATE or DELETE of a table begins, before it writes a row: fire its BEFORE
---triggers FOR EACH STATEMENT, and have its AFTER ones fire when the statement ends; each
---once in a statement, whatever begins again (an upsert's clauses, a MERGE's, the foreign
---keys' actions). Whether one fired now (it may have changed the table's rows).
---@param session table
---@param list table[]? M.of's
---@param event string
---@param def table
---@param cids integer[]?
---@return boolean
function M.begin(session, list, event, def, cids)
  local fired = false
  local frame = session.trig_rows
  for _, tr in ipairs(list or {}) do
    if tr.once and not frame[tr] and fires_for(tr, event, def, cids) then
      checked(session, tr)
      if tr.timing == "after" then
        events_of(frame, tr)
      else
        frame[tr], fired = {}, true
        session.trig_active = session.trig_active or {}
        local pending = session.pending
        if pending then
          databases.settle_all(session, pending)
          session.pending = nil
        end
        run(session, tr)
        session.pending = pending
      end
    end
  end
  return fired
end

-- Fire the AFTER triggers of a statement's frame: each for all its rows, in the order they
-- wrote, before the next (the first made first: "the actions of new triggers run on a
-- database that reflects the activation of all old ones", Db2's reading of the standard).
local function fire_rows(session, frame)
  frame.finishing = true
  local list = {}
  for k, tr in ipairs(frame) do
    list[k] = tr
  end
  table.sort(list, M.earlier)
  local pending = session.pending
  if pending then
    databases.settle_all(session, pending)
    session.pending = nil
  end
  session.trig_active = session.trig_active or {}
  for _, tr in ipairs(list) do
    local events = frame[tr]
    local tables = M.transitions(tr, tr.def, events)
    if tr.once then
      run(session, tr, nil, nil, nil, nil, tables)
    else
      for _, e in ipairs(events) do
        run(session, tr, e[1], e[2], nil, nil, tables)
      end
    end
  end
  session.pending = pending
end

---Run a statement that writes rows, f(...), with a frame of its own, then the standard's
---AFTER triggers its rows fired (its foreign keys' actions' rows among them).
---@param session table
---@param f function
---@return table f's result
function M.statement(session, f, ...)
  local up = session.trig_rows
  local frame = { up = up }
  session.trig_rows = frame
  local res = f(...)
  if frame[1] then
    fire_rows(session, frame)
  end
  session.trig_rows = up
  return res
end

---A statement failed under FAIL, which keeps the rows it wrote: fire what they had still to
---(M.run; the innermost statement's first).
---@param session table
function M.finish_failed(session)
  local frame = session.trig_rows
  M.reset(session)
  while frame do
    if frame[1] and not frame.finishing then
      session.trig_rows = frame
      fire_rows(session, frame)
    end
    frame = frame.up
  end
  session.trig_rows = nil
end

---Run f(...) a level deeper, as a trigger's program runs (a foreign key's action: fkey.lua;
---it fires within itself whatever recursive_triggers says, fkey.c).
---@param session table
---@param f function
function M.nest(session, f, ...)
  local depth = session.trig_depth or 0
  if depth >= M.MAX_DEPTH then
    E.raise("ERROR", "triggers nested too deep") -- vdbe.c:7831
  end
  local trigger, frame, ctes = session.trigger, session.trig_frame, session.ctes
  local nch, last = session.n_changes, session.last_rowid -- as M.fire keeps them
  session.trigger, session.trig_frame, session.ctes = nil, nil, nil
  session.trig_depth = depth + 1
  at_depth(depth, f, ...)
  session.trigger, session.trig_frame, session.ctes = trigger, frame, ctes
  session.trig_depth = depth
  session.n_changes, session.last_rowid = nch, last
end

---Forget what a failed statement left of the firing state (M.run, before a statement).
---@param session table
function M.reset(session)
  if session.trig_depth then
    session.trig_depth, session.trig_active = nil, nil
    session.trigger, session.trig_frame = nil, nil
  end
  session.moved, session.trig_rows = nil, nil
end

---The row a row of the table now is: the one an UPDATE in a trigger made of it, or nil when
---a trigger deleted it (session.moved, kept while triggers fire).
---@param session table
---@param row table
---@return table?
function M.current(session, row)
  local moved = session.moved
  if not moved then
    return row
  end
  local r = row
  while true do
    local n = moved[r]
    if n == nil then
      return r
    elseif n == false then
      return nil
    end
    r = n
  end
end

---Note that a row became another (new) or was deleted (nil), while triggers fire.
---@param session table
---@param row table
---@param new table?
function M.moved(session, row, new)
  if session.trig_depth then
    local moved = session.moved
    if not moved then
      moved = {}
      session.moved = moved
    end
    moved[row] = new or false
  end
end

return M
