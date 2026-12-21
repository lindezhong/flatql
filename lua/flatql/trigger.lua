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

-- A trigger's program on a table (def) found by schema: { key, name, timing, event,
-- columns (lower-cased names, UPDATE OF's) or nil, when, body, def, has_new, has_old,
-- has_ignore }. db: the database the trigger is in as the session names it, or nil for a
-- TEMP one.
local function program(row, def, db)
  local s = parse(row)
  local body, when = s.body, s.when
  if db then
    body, when = copy(body), when and copy(when)
    for _, st in ipairs(body) do
      planner.fix_schema(st, db)
    end
    if when then
      planner.fix_schema(when, db)
    end
  end
  local cols
  if s.columns then
    cols = {}
    for _, c in ipairs(s.columns) do
      cols[lower(c)] = true
    end
  end
  return {
    key = row[1] .. "\0" .. lower(row[2]),
    name = row[2],
    timing = s.timing,
    event = s.event,
    columns = cols,
    when = when,
    body = body,
    def = def,
    has_new = s.event ~= "delete",
    has_old = s.event ~= "insert",
    has_ignore = has_ignore(s),
    variants = {},
  }
end

-- The programs of a table (schema: the name it is found by), TEMP ones first, each
-- database's latest first (SQLite puts a new trigger at the head of the table's list).
local function collect(session, schema, def)
  local dbs = session.dbs
  local lname = lower(def.name)
  local out = {}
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
          out[#out + 1] = program(row, tdef, db)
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
      when = tr.when and copy(tr.when),
      body = copy(tr.body),
    })
    tr.checked = true
  end
end

---The triggers of a table for an event, split by timing: before, after, instead (a view's;
---each nil when none). For UPDATE, cids: the columns the statement sets (UPDATE OF fires
---for those).
---@param session table
---@param list table[]? M.of's
---@param event string
---@param def table
---@param cids integer[]?
---@return table[]?, table[]?, table[]?
function M.select(session, list, event, def, cids)
  if not list then
    return nil, nil, nil
  end
  local before, after, instead
  for _, tr in ipairs(list) do
    local fires = tr.event == event
    if fires and tr.columns and cids then
      fires = false
      for _, cid in ipairs(cids) do
        if tr.columns[lower(def.columns[cid].name)] then
          fires = true
          break
        end
      end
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
  if tr.when_x and tr.when_gen == gen then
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

---Fire the triggers of a list for a row: new (INSERT, UPDATE), old (UPDATE, DELETE).
---unset: a BEFORE INSERT's row without its INTEGER PRIMARY KEY yet. alg: the firing
---statement's conflict algorithm. Whether one raised IGNORE.
---@param session table
---@param list table[]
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
  -- A program sees every row deleted so far gone (databases.mark_dead); its own DELETEs
  -- settle when each of its statements ends.
  local pending = session.pending
  if pending then
    databases.settle_all(session, pending)
    session.pending = nil
  end
  for _, tr in ipairs(list) do
    local key = tr.key
    if not (active[key] and not session.recursive_triggers) then
      local depth = session.trig_depth or 0
      if depth >= M.MAX_DEPTH then
        E.raise("ERROR", "triggers nested too deep") -- vdbe.c:7831
      end
      local trigger, frame, runs, ctes =
        session.trigger, session.trig_frame, session.runs, session.ctes
      -- (nor a procedure's parameters: routine.lua)
      local scope = session.routine_body
      session.routine_body = nil
      -- changes() and last_insert_rowid() as the firing found them, once it ends (vdbe.c
      -- OP_Program, sqlite3VdbeFrameRestore).
      local nch, last = session.n_changes, session.last_rowid
      session.trigger, session.trig_frame = tr, { new = new, old = old, unset = unset }
      session.ctes, session.trig_depth = nil, depth + 1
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
      session.routine_body = scope
      session.trig_depth = depth
      session.n_changes, session.last_rowid = nch, last
      if not ok then
        session.pending = pending
        if err == M.IGNORE then
          return true
        end
        error(err, 0)
      end
    end
  end
  session.pending = pending
  return false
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
  session.moved = nil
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
