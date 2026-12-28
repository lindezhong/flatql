-- ALTER TABLE (alter.c, SQLite 3.54; design 7.5): the catalog's rows, the SQL that names
-- the table (views, CHECKs, index expressions and WHEREs) and the data file change in one
-- statement, undone together by the journal.
--
-- A rename edits SQL text as SQLite's renameColumnFunc / renameTableFunc do: each text is
-- planned while the planner reports, through session.renaming, the names it resolves to
-- the table (or column); those tokens are replaced in the text, from the end. Then every
-- text is planned again: one that fails fails the statement ("error in view v after
-- rename: ...").
local E = require("flatql.error")
local T = require("flatql.types")
local sysversion = require("flatql.sysversion")
local assertion = require("flatql.assertion")
local catalog = require("flatql.catalog")
local collation = require("flatql.collation")
local distinct = require("flatql.distinct")
local overload = require("flatql.overload")
local paramtype = require("flatql.paramtype")
local constraint = require("flatql.constraint")
local parser = require("flatql.parser")
local planner = require("flatql.planner")
local storage = require("flatql.storage")

local NULL = T.NULL
local lower = catalog.lower

local M = {}

local function null_param()
  return NULL
end

local function message(err)
  if E.is(err) then
    return err.message
  end
  return tostring(err)
end

local function copy(row)
  local r = {}
  for i = 1, #row do
    r[i] = row[i]
  end
  return r
end

-- The name the session knows a unit's database by (an attached one's).
local function db_name(session, d, sc)
  return session.dbs:name_of(d, sc)
end

-- The SQL texts a change to a table may break, or rename in: the views and triggers of its
-- database and temp's, its CHECKs and generated columns, other tables' CHECKs with a
-- subquery (of: that table), the expressions and WHEREs of its indexes; with routines, the
-- functions and procedures too (a DROP COLUMN finds these by callers.watch). Each { kind,
-- name, schema, t (system table), row, col, text }; a trigger's and a routine's db (the
-- session's name of its database, nil for TEMP), a CHECK's d (its unit).
local function texts_of(session, d, sc, tname, routines)
  local out = {}
  local lt = lower(tname)
  -- Views and triggers in the order they were made, the database's then temp's (SQLite
  -- rewrites sqlite_schema's rows in rowid order, then sqlite_temp_schema's: alter.c).
  local function objects(cat, schema)
    for _, row in ipairs(cat.rows.tables) do
      local ty = row[3]
      if row[1] == schema and (ty == "view" or ty == "trigger" or ty == "matview") then
        out[#out + 1] = {
          kind = ty == "matview" and "view" or ty, -- a materialized view's query is a view's
          name = row[2],
          schema = row[1],
          db = ty == "trigger" and schema ~= "temp" and db_name(session, d, schema) or nil,
          home = schema == "temp" and "temp" or db_name(session, d, schema), -- a view's
          t = "tables",
          d = d,
          row = row,
          col = 6,
          text = tostring(row[6]),
        }
      end
    end
    for _, row in ipairs(routines and cat.rows.routines or {}) do
      if row[1] == schema then
        out[#out + 1] = {
          kind = row[3],
          name = row[2],
          schema = schema,
          db = schema ~= "temp" and db_name(session, d, schema) or nil,
          t = "routines",
          row = row,
          col = 9,
          text = tostring(row[9]),
        }
      end
    end
  end
  objects(d.catalog, sc)
  if sc ~= "temp" then
    objects(session.dbs.catalog, "temp")
  end
  local function mine(row)
    return row[1] == sc and lower(row[2]) == lt
  end
  for _, row in ipairs(d.catalog.rows.columns) do
    if mine(row) and row[13] ~= nil and row[13] ~= NULL then
      out[#out + 1] =
        { kind = "generated", name = tname, t = "columns", row = row, col = 13, text = row[13] }
    end
  end
  for _, row in ipairs(d.catalog.rows.constraints) do
    if mine(row) and row[4] == "c" then
      out[#out + 1] = {
        kind = "check",
        name = tname,
        schema = sc,
        d = d,
        t = "constraints",
        row = row,
        col = 5,
        text = row[5],
      }
    end
  end
  for _, u in ipairs(sc == "temp" and { d } or { d, session.dbs }) do
    local at = u == d and sc or "temp"
    for _, row in ipairs(assertion.check_rows(u, at)) do
      if not (u == d and mine(row)) then
        out[#out + 1] = {
          kind = "check",
          name = row[2],
          schema = at,
          d = u,
          of = row[2],
          t = "constraints",
          row = row,
          col = 5,
          text = row[5],
        }
      end
    end
    for _, row in ipairs(assertion.check_rows(u, at, "domain_constraints")) do
      out[#out + 1] = {
        kind = "domain",
        name = row[2],
        schema = at,
        d = u,
        of = row[2],
        t = "domain_constraints",
        row = row,
        col = 5,
        text = row[5],
      }
    end
  end
  for _, row in ipairs(d.catalog.rows.assertions) do
    if row[1] == sc then
      out[#out + 1] = {
        kind = "assertion",
        name = row[2],
        schema = sc,
        d = d,
        of = row[2],
        t = "assertions",
        row = row,
        col = 3,
        text = row[3],
      }
    end
  end
  for _, row in ipairs(d.catalog.rows.indexes) do
    if mine(row) and row[9] ~= NULL then
      out[#out + 1] =
        { kind = "where", name = row[4], t = "indexes", row = row, col = 9, text = row[9] }
    end
  end
  for _, row in ipairs(d.catalog.rows.index_columns) do
    if mine(row) and row[9] ~= NULL then
      out[#out + 1] =
        { kind = "expr", name = row[3], t = "index_columns", row = row, col = 9, text = row[9] }
    end
  end
  return out
end

-- Every table of a tree (its tokens among them).
local function owned(node, set)
  set[node] = true
  for _, v in pairs(node) do
    if type(v) == "table" and getmetatable(v) == nil and not set[v] then
      owned(v, set)
    end
  end
  return set
end

-- A text's tree, where its tokens are in the text (an offset) and a view's column names.
local function parse_text(x)
  if x.kind == "trigger" or x.t == "routines" then
    return parser.parse(x.text)[1], 0
  elseif x.kind == "view" then
    -- (kept: a DROP plans it before and after; a view's tree is planned again and again)
    x.view = x.view and x.view.sql == x.text and x.view or { sql = x.text }
    local sel, names = planner.view_query(x.view, x.home)
    return sel, 0, names
  end
  return parser.parse("SELECT " .. x.text)[1].columns[1].expr, #"SELECT "
end

-- The statements of dynamic SQL and about cursors: they have expressions, and name no table.
local DYNAMIC = {}
for w in
  ([[prepare execute execute_immediate deallocate open_cursor fetch close_cursor allocate_cursor
  allocate_descriptor deallocate_descriptor get_descriptor set_descriptor describe
  copy_descriptor pipe_row]]):gmatch("%S+")
do
  DYNAMIC[w] = true
end

-- A trigger's statement planned as it would run (an UPDATE's or a DELETE's expressions as
-- a SELECT over its table and FROM), noting its table's and columns' names (renaming), and the
-- types of a prepared text's parameters (paramtype.lua). Gives a SELECT's plan, or a cursor's
-- query's, a RETURNING's.
local plan_step
function plan_step(session, st)
  local typed = distinct.any(session) or session.typing ~= nil or session.flagging
  if st.kind == "select" or st.kind == "insert" and st.select then
    st = require("flatql.delta").described(session, st, function(change)
      plan_step(session, change)
    end)
  end
  if st.kind == "select" then
    return planner.select(session, st, null_param)
  elseif st.ctes then -- (the standard's form: a WITH before a write)
    return planner.with_ctes(
      session,
      st.ctes,
      nil,
      plan_step,
      session,
      setmetatable({ ctes = false }, { __index = st })
    )
  elseif st.kind == "call" then
    local cx = planner.context(session, nil, null_param)
    for _, e in pairs(st.args) do
      planner.compile(e, cx)
    end
    return
  elseif st.kind == "condition" then
    planner.compile(st.expr, planner.context(session, nil, null_param))
    return
  elseif st.kind == "set_variable" or st.kind == "declare_variable" then
    local cx = planner.context(session, nil, null_param)
    for _, a in ipairs(require("flatql.routine").assignments(session.routine_body, st)) do
      planner.compile(a.expr, cx)
      if a.index then
        planner.compile(a.index, cx)
      end
    end
    return
  end
  if DYNAMIC[st.kind] or st.kind == "declare_cursor" and st.statement then
    local list = require("flatql.dynamic").expressions(st)
    return list[1] and planner.select(session, { kind = "select", columns = list }, null_param)
  end
  local of, query = st, nil -- what names the table; a cursor's plan
  if st.kind == "declare_cursor" then
    query = planner.select(session, st.select, null_param)
    of = st.for_update_of and (st.select.from or {})[1]
    if not of or not of.name then
      return query
    end
  end
  local tschema, tdef = session.dbs:find(of.schema, of.table or of.name)
  if tdef.view then
    tdef = planner.view_def(session, tschema, tdef) -- an INSTEAD OF trigger's target
  end
  local rn = session.renaming
  local function names(list, toks, set)
    for k, n in ipairs(list) do
      local cid = tdef.by_name[lower(n)]
      if not cid then
        if set then
          E.raise("ERROR", "no such column: %s", n)
        end
        E.raise("ERROR", "table %s has no column named %s", tdef.name, n)
      end
      if rn and toks[k] then
        rn.column({ tok = toks[k] }, { def = tdef }, cid)
      end
    end
  end
  local function set_names(set)
    local list, toks = {}, {}
    for k, a in ipairs(set or {}) do
      list[k], toks[k] = a.column, a.tok
    end
    names(list, toks, true)
  end
  if st.kind == "declare_cursor" then
    names(st.for_update_of, st.for_update_toks)
    return query
  end
  -- A value of a column (its name, or its place), as it is stored: the cast that converts it is
  -- noted by its expression (usercast.lua); one that cannot be fails when the statement runs.
  local places = {} -- an INSERT's without a list
  for cid, col in ipairs(typed and tdef.columns or {}) do
    places[#places + 1] = not col.generated and cid or nil
  end
  local function is_default(e)
    return e.kind == "default"
  end
  -- RETURNING's list, over the table's columns.
  local function returning()
    if st.returning then
      return planner.returning(session, st.returning, tdef, tschema, nil, null_param)
    end
  end
  local function stored(column, node, t)
    local cid = type(column) == "string" and tdef.by_name[lower(column)] or places[column]
    local col = tdef.columns[cid]
    if session.typing and col then
      paramtype.stored(session, node, col.type, planner.home_of(session, tdef))
    end
    if session.flagging and col then
      require("flatql.typeflag").store(session, col, t, node)
    end
    if typed and col then
      pcall(distinct.assign, session, distinct.column(session, col), t, node)
    end
  end
  local target = { name = st.table, schema = st.schema, alias = st.alias, ntok = st.ttok }
  if st.kind == "insert" then
    if rn then
      rn.table(target, nil, tdef)
      if not st.columns and rn.whole then
        rn.whole(tdef)
      end
    end
    names(st.columns or {}, st.column_toks or {})
    -- An INSERT without a list has a value for each column (plan_object's: a DROP COLUMN).
    local function count(n)
      local want = 0
      for _, col in ipairs(tdef.columns) do
        want = want + (col.generated and 0 or 1)
      end
      if session.counting and not st.columns and n ~= want then
        E.raise("ERROR", "table %s has %d columns but %d values were supplied", tdef.name, want, n)
      end
    end
    if st.select then
      local plan = planner.select(session, st.select, null_param)
      count(#plan.names)
      for i, m in ipairs(typed and plan.last or {}) do
        local node = session.typing and m.ast or st.select
        stored((st.columns or {})[i] or i, node, overload.of_column(session, m))
      end
    else
      local cx = planner.context(session, nil, null_param)
      for _, row in ipairs(st.rows or {}) do
        count(#row)
        for i, e in ipairs(row) do
          if not is_default(e) then
            planner.compile(e, cx)
            stored((st.columns or {})[i] or i, e, typed and overload.type_of(e, cx) or nil)
          end
        end
      end
    end
    -- An upsert's target, SET and WHERE, as the executor plans them (plan_upsert): the
    -- target's terms are the table's, the rest sees excluded too.
    local scope = { def = tdef, schema = tschema, alias = st.alias }
    for _, c in ipairs(st.upsert or {}) do
      local tcx = planner.context(session, scope, null_param)
      for _, t in ipairs(c.target or {}) do
        planner.compile(t.expr, tcx)
      end
      if c.target_where then
        planner.compile(c.target_where, tcx)
      end
      set_names(c.set)
      local cx = planner.context(session, scope, null_param)
      cx.scopes[2] = {
        def = tdef,
        schema = tschema,
        alias = "excluded",
        realm = session.realm,
        index = 2,
        offset = #tdef.columns,
        qualified_only = true,
      }
      cx.clause = "set"
      for _, a in ipairs(c.set or {}) do
        if not is_default(a.expr) then
          planner.compile(a.expr, cx)
          stored(a.column, a.expr, typed and overload.type_of(a.expr, cx) or nil)
        end
      end
      if c.where then
        planner.compile(c.where, cx)
      end
    end
    return returning()
  end
  if st.kind == "merge" then
    -- Each clause's condition and values, read from the target joined with the source, or from
    -- the one of them it sees (executor.lua merge_statement).
    local src = st.source
    local source = { schema = src.schema, name = src.name, ntok = src.ntok, stok = src.stok }
    source.select, source.args, source.columns = src.select, src.args, src.columns
    source.alias, source.system_time, source.match = src.alias, src.system_time, src.match
    local joined = setmetatable({ join = "inner", on = st.on }, { __index = source })
    local one = { expr = { kind = "literal", value = 1 } }
    planner.select(
      session,
      { kind = "select", columns = { one }, from = { target, joined } },
      null_param
    )
    local result
    if st.returning then
      local outer = planner.context(session, nil, null_param)
      outer.merge_state = {} -- merge_action()
      local q = { kind = "select", columns = st.returning, from = { target, joined } }
      result = planner.select(session, q, null_param, outer)
    end
    for _, c in ipairs(st.clauses) do
      local cols = { { expr = c.cond or { kind = "literal", value = 1 } } }
      local to = {} -- the column each is for
      local function add(e, column)
        if not is_default(e) then
          cols[#cols + 1] = { expr = e }
          to[#cols] = column
        end
      end
      for _, a in ipairs(c.set or {}) do
        add(a.expr, a.column)
      end
      for i, e in ipairs(c.values or {}) do
        add(e, (c.columns or {})[i] or i)
      end
      local from = c.match == "target" and { source }
        or c.match == "source" and { target }
        or { target, joined }
      local q = { kind = "select", columns = cols, from = from }
      local plan = planner.select(session, q, null_param)
      for i, column in pairs(typed and to or {}) do
        stored(column, cols[i].expr, overload.of_column(session, plan.last[i]))
      end
      set_names(c.set)
      names(c.columns or {}, c.column_toks or {})
      if c.values and not c.columns and rn and rn.whole then
        rn.whole(tdef)
      end
    end
    return result
  end
  if st.portion then
    local per = tdef.periods and tdef.periods[lower(st.portion.name)]
    if not per then
      E.raise("ERROR", "no such period: %s", st.portion.name)
    end
    if session.renaming and session.renaming.period then
      local at = { schema = st.schema, name = st.table }
      session.renaming.period(nil, { def = tdef, target = at }, per)
    end
    local cx = planner.context(session, nil, null_param)
    for _, e in ipairs({ st.portion.from, st.portion.to }) do
      planner.compile(e, cx)
      stored(tdef.columns[per.from].name, e, typed and overload.type_of(e, cx) or nil)
    end
  end
  local cols = {}
  for i, a in ipairs(st.set or {}) do
    cols[i] = { expr = is_default(a.expr) and { kind = "literal", value = 1 } or a.expr }
  end
  if not cols[1] then
    cols[1] = { expr = { kind = "literal", value = 1 } }
  end
  local from = {}
  for i, f in ipairs(st.from or {}) do
    from[i] = f
  end
  target.join = st.from and "," or nil
  from[#from + 1] = target
  local where = st.where
  if where and where.kind == "current_of" then
    where = nil -- its cursor is open when the statement runs only; it names no column
  end
  local plan = planner.select(
    session,
    { kind = "select", columns = cols, from = from, where = where },
    null_param
  )
  for i, a in ipairs(typed and st.set or {}) do
    if not is_default(a.expr) then
      stored(a.column, a.expr, overload.of_column(session, plan.last[i]))
    end
  end
  set_names(st.set)
  return returning()
end

-- A trigger planned as it would fire (trigger.lua): its table, UPDATE OF's columns, WHEN
-- and statements, NEW and OLD its table's rows.
local function plan_trigger(session, x, s)
  local tables = require("flatql.trigger").transition_names(s)
  if x.db then
    for _, st in ipairs(s.body) do
      planner.fix_schema(st, x.db, nil, tables)
    end
    if s.when then
      planner.fix_schema(s.when, x.db, nil, tables)
    end
  end
  local tschema, tdef = session.dbs:find(x.db or s.table_schema, s.table)
  local rn = session.renaming
  local cdef = tdef.view and planner.view_def(session, tschema, tdef) or tdef -- NEW's
  if rn then
    rn.table({ ntok = s.ttok }, nil, tdef)
    for k, c in ipairs(s.columns or {}) do
      local cid = cdef.by_name[lower(c)]
      if cid then
        rn.column({ tok = s.column_toks[k] }, { def = cdef, trigger = true }, cid)
      end
    end
  end
  M.check_trigger(session, cdef, s)
end

---Plan a trigger's WHEN and statements as they would run on a table (def; a view's, its
---query's), for their errors (and ALTER TABLE's renaming hooks): s { event, when, body,
---refs, std, each }.
---@param session table
---@param def table
---@param s table
function M.check_trigger(session, def, s)
  local saved, ctes = session.trigger, session.ctes
  local trigger = require("flatql.trigger")
  local new_name, old_name = trigger.row_names(s)
  local once = s.std and s.each == "statement"
  session.trigger = {
    def = def,
    has_new = s.event ~= "delete" and not once,
    has_old = s.event ~= "insert" and not once,
    new_name = new_name,
    old_name = old_name,
    std = s.std,
  }
  session.ctes = trigger.transitions(s, def) -- (the statement's WITH is not the trigger's)
  local ok, err = pcall(function()
    if s.when then
      planner.compile(s.when, planner.context(session, nil, null_param))
    end
    for _, st in ipairs(s.body) do
      plan_step(session, st)
    end
  end)
  session.trigger, session.ctes = saved, ctes
  if not ok then
    error(err, 0)
  end
end

M.plan_step = plan_step

-- What a routine's statement gives to its result or its parameters, as it is stored: the casts
-- that convert it are noted by the statement (usercast.lua). cursors: the plans of the body's.
local function note_results(session, x, s, k, plan, cursors)
  local list = require("flatql.routine").statements(s)
  local st = list[k]
  local final = st == s.body[#s.body]
  local function pass(p, m)
    if session.flagging and m and (st.kind == "fetch" or not DYNAMIC[st.kind]) then
      require("flatql.typeflag").result(session, p.type, x.db, overload.of_column(session, m), s)
    end
    pcall(distinct.pass, session, p, x.db, m, st)
  end
  if st.kind == "declare_cursor" then
    cursors[st.name] = plan
  elseif st.kind == "fetch" and st.into and cursors[st.name] then
    for i, to in ipairs(st.into) do
      for _, p in ipairs(require("flatql.routine").locals(s)) do
        if p.name and to.target and lower(p.name) == lower(to.target) then
          local of = to.index and T.collection_type(p.type)
          pass({ type = of or p.type }, cursors[st.name].last[i])
        end
      end
    end
  end
  if st.returning and st.table and final then
    local ok, schema, def = pcall(session.dbs.find, session.dbs, st.schema, st.table)
    if ok then
      ok, plan = pcall(planner.returning, session, st.returning, def, schema, nil, null_param)
      plan = ok and plan or nil
    end
  end
  if not (final and plan) then
    return
  elseif s.returns_table then
    for i, c in ipairs(s.returns_table) do
      pass(c, plan.last[i])
    end
  elseif s.routine == "function" then
    pass({ type = s.returns }, plan.last[1])
  end
  local n = 0
  for _, p in ipairs(s.routine == "procedure" and s.params or {}) do
    n = n + (p.mode and 1 or 0)
    if p.mode then
      pass(p, plan.last[n])
    end
  end
end

-- A routine's body planned as it would run, statement by statement: done(k, ok, err) after
-- each. One that does not plan fails; a procedure's fails unless done says it may (its
-- tables need not be there before it runs).
local function plan_routine(session, x, s, done)
  require("flatql.method").complete(s, x.row)
  if x.db then
    planner.fix_schema(s.body, x.db)
    for _, p in ipairs(require("flatql.routine").locals(s)) do
      p.home = x.db
      if p.default then
        planner.fix_schema(p.default, x.db)
      end
    end
  end
  local ctes, trigger, body = session.ctes, session.trigger, session.routine_body
  session.ctes, session.trigger = nil, nil
  session.routine_body = require("flatql.routine").scope(session, x.name, s, function()
    return NULL
  end)
  local failure
  local typed, cursors = distinct.any(session) or session.flagging, {}
  typed = typed and not session.renaming
  for _, p in ipairs(typed and s.params or {}) do
    if p.default then
      local cx = planner.context(session, nil, null_param)
      if pcall(planner.compile, p.default, cx) then
        pcall(distinct.pass, session, p, x.db, { ast = p.default, cx = cx }, p.default)
      end
    end
  end
  for k, st in ipairs(require("flatql.routine").statements(s)) do
    if st.kind == "return" then
      st = { kind = "select", columns = { { expr = st.expr } } }
    end
    local ok, err = true, nil
    if st.kind ~= "get_diagnostics" then -- (it names parameters only)
      ok, err = pcall(plan_step, session, st)
      if typed then
        note_results(session, x, s, k, ok and err or nil, cursors)
      end
    end
    local may = done and done(k, ok, not ok and err or nil)
    if not ok and not (may and s.routine == "procedure") then
      failure = err
      break
    end
  end
  session.ctes, session.trigger, session.routine_body = ctes, trigger, body
  if failure then
    error(failure, 0)
  end
end

-- Plan a text's tree as a statement would use it, over def (the table's definition now).
local function plan_tree(session, x, def, tree, names)
  if x.kind == "trigger" then
    plan_trigger(session, x, tree)
  elseif x.t == "routines" then
    plan_routine(session, x, tree, x.done)
  elseif x.kind == "view" then
    local ctes, busy = session.ctes, session.views_busy
    local at = x.home or x.db or x.schema
    session.ctes, session.views_busy = nil, { [at .. "\0" .. lower(x.name)] = true }
    local ok, plan = pcall(planner.select, session, tree, null_param, nil)
    session.ctes, session.views_busy = ctes, busy
    if not ok then
      error(plan, 0)
    end
    if names and #names ~= #plan.names then
      E.raise("ERROR", "expected %d columns for '%s' but got %d", #names, x.name, #plan.names)
    end
    if x.t ~= "routines" and type(x.row[12]) == "string" and not session.renaming then
      -- (a view of a type: its columns are of the attributes' types)
      planner.view_def(session, at, assert(x.d.catalog:def(x.schema, x.name)), true)
    end
  elseif x.kind == "check" then
    local of = x.of and assert(x.d.catalog:def(x.schema, x.of)) or def
    local schema = db_name(session, x.d, x.schema)
    planner.checks(session, of, { { expr = tree, sql = x.text, tree = true } }, schema)
  elseif x.kind == "domain" then
    require("flatql.domain").plan_check(session, x.d, x.row, tree)
  elseif x.kind == "assertion" then
    planner.assertion(session, db_name(session, x.d, x.schema), tree)
  elseif x.kind == "generated" then
    planner.index_expr(session, def, tree, "generated")
    if distinct.any(session) and x.row and not session.renaming then
      local _, t = planner.transform_expr(session, def, tree)
      distinct.assign(session, def.columns[x.row[3] + 1], t, tree)
    end
    if session.flagging and x.row and not session.renaming then
      local _, t = planner.transform_expr(session, def, tree)
      require("flatql.typeflag").store(session, def.columns[x.row[3] + 1], t, tree)
    end
  else
    planner.index_expr(session, def, tree, x.kind --[[@as "expr"|"where"]])
  end
end

local function plan_text(session, x, def)
  local tree, _, names = parse_text(x)
  plan_tree(session, x, def, tree, names)
end

---Plan the text of an object that calls routines (callers.lua texts), over its tree, so that
---its calls are told apart (overload.lua noted): whether it plans; a procedure's statements
---that do not are passed by. steps: whether each of a routine's statements does, their errors
---(errs), the first of all (err), and how many come before its first CREATE, ALTER or DROP (fixed).
---@param session table
---@param x table { kind, d, sc, schema (the session's name), row, text }
---@param tree table its text parsed, an expression's as a SELECT of it
---@return boolean
---@return table steps
function M.plan_object(session, x, tree)
  local row, db = x.row, x.schema ~= "temp" and x.schema or nil
  local o = { kind = x.kind, name = row[2], schema = x.sc, d = x.d, db = db, row = row }
  o.text = x.text
  local def = (x.kind == "check" or x.kind == "where" or x.kind == "expr" or x.kind == "generated")
    and x.d.catalog:def(x.sc, row[2])
  local no_scan, renaming, counting = session.no_scan, session.renaming, session.counting
  session.no_scan, session.renaming, session.counting = true, nil, true
  local steps = { errs = {} }
  local ok, err = pcall(function()
    if x.kind == "view" then
      if db then
        planner.fix_schema(tree.select, db)
      end
      plan_tree(session, o, nil, tree.select)
    elseif x.kind == "routine" then
      steps.fixed = 0
      for k, st in ipairs(require("flatql.routine").statements(tree)) do
        if st.kind:find("^create_") or st.kind:find("^alter_") or st.kind:find("^drop_") then
          break
        end
        steps.fixed = k
      end
      o.t, o.done =
        "routines", function(k, planned, failure)
          steps[k], steps.errs[k] = planned, failure
          steps.err = steps.err or failure
          return true
        end
      plan_tree(session, o, nil, tree)
      if steps.err then
        error(steps.err, 0)
      end
    elseif x.kind == "trigger" then
      plan_tree(session, o, nil, tree)
    elseif x.kind == "default" then
      local e = tree.columns[1].expr
      if db then
        planner.fix_schema(e, db)
      end
      local cx = planner.context(session, nil, null_param)
      planner.compile(e, cx)
      if distinct.any(session) or session.flagging then
        local col = { name = "", type = row[3] } -- a domain's
        if x.drop.kind == "alter_table" then
          local of = assert(x.d.catalog:def(x.sc, row[2]))
          col = of.columns[of.by_name[lower(row[4])]]
        end
        if session.flagging then
          require("flatql.typeflag").store(session, col, overload.type_of(e, cx), e)
        end
        distinct.assign(session, col, overload.type_of(e, cx), e)
      end
    else
      o.of = x.kind == "check" and row[2] or nil
      plan_tree(session, o, def, tree.columns[1].expr)
    end
  end)
  session.no_scan, session.renaming, session.counting = no_scan, renaming, counting
  steps.err = steps.err or not ok and err or nil
  return ok, steps
end

local WHAT = {
  view = "view",
  check = "table",
  domain = "domain",
  assertion = "assertion",
  where = "index",
  expr = "index",
  generated = "table",
  trigger = "trigger",
  ["function"] = "function",
  procedure = "procedure",
}

-- Whether a text plans (planned only: a materialized view not populated may be read),
-- and the error when it does not.
local function plans(session, x, def)
  local no_scan = session.no_scan
  session.no_scan = true
  local ok, err = pcall(plan_text, session, x, def)
  session.no_scan = no_scan
  return ok, err
end

-- A text of texts_of as a DROP's dependent: a view, or a table's CHECK with its constraint's
-- row (constraint) and its label for a notice.
local function dependent(x)
  local e = { x = x, name = x.name, schema = x.schema, matview = x.row[3] == "matview" }
  if x.kind == "trigger" then
    e.trigger, e.matview, e.label = true, false, "trigger " .. x.name
  elseif x.kind == "assertion" then
    e.constraint, e.d, e.matview, e.label = x.row, x.d, false, "assertion " .. x.name
  elseif x.kind == "domain" then
    e.constraint, e.d, e.matview, e.label = x.row, x.d, false, "constraint " .. x.row[3]
  elseif x.kind == "check" then
    e.constraint, e.d, e.matview = x.row, x.d, false
    for _, c in ipairs(catalog.constraints_of(assert(x.d.catalog:def(x.schema, x.of)))) do
      if c.check and c.check.row == x.row then
        e.label = ("constraint %s on table %s"):format(c.name, x.of)
      end
    end
  end
  return e
end

---The views and materialized views of a database's schema (sc) and temp's that plan now,
---and the CHECKs with a subquery there: each { name, schema (the catalog's: sc or "temp"),
---matview, constraint, label }: the ones a DROP may break.
function M.views_planning(session, d, sc)
  local out = {}
  for _, x in ipairs(texts_of(session, d, sc, "")) do
    if (x.kind == "view" or x.of) and plans(session, x, nil) then
      out[#out + 1] = dependent(x)
    end
  end
  return out
end

---Of those views (M.views_planning), the ones that plan no longer (a DROP's dependents).
function M.views_failing(session, list)
  local out = {}
  for _, v in ipairs(list) do
    if not plans(session, v.x, nil) then
      out[#out + 1] = v
    end
  end
  return out
end

-- A routine's statement k, as renamed_texts' failing knows it.
local function statement_key(x, k)
  return x.schema .. "\0" .. lower(require("flatql.routine").specific(x.row)) .. "\0" .. k
end

-- Plan every text again, after the change: the first that fails fails the statement.
-- cascade (the session's name of the database): a view or a trigger that fails is dropped
-- instead (DROP COLUMN ... CASCADE), with a notice. failing (a rename's, renamed_texts): the
-- routines are planned too, but for the procedures' statements that did not plan before.
function M.check_texts(session, d, sc, def, after, cascade, failing)
  local gone = {}
  for _, x in ipairs(texts_of(session, d, sc, def.name, failing ~= nil)) do
    x.done = failing and function(k)
      return failing[statement_key(x, k)]
    end
    local ok, err = plans(session, x, def)
    if not ok and cascade and (x.kind == "view" or x.of or x.kind == "trigger") then
      gone[#gone + 1] = dependent(x)
    elseif not ok then
      E.raise("ERROR", "error in %s %s after %s: %s", WHAT[x.kind], x.name, after, message(err))
    end
  end
  if #gone > 0 then
    require("flatql.executor").drop_dependents(session, cascade, gone)
  end
end

-- A name's token written anew: in double quotes when it was quoted, or must be.
local function name_text(tok, new)
  if tok.quoted then
    return '"' .. new:gsub('"', '""') .. '"'
  end
  return catalog.quote_name(new)
end

-- A text with tokens replaced: toks { tok, new text }, their places offset after the text's.
local function replaced(text, toks, offset)
  table.sort(toks, function(a, b)
    return a[1].pos > b[1].pos
  end)
  for _, t in ipairs(toks) do
    local tok = t[1]
    text = text:sub(1, tok.pos - 1 - offset) .. t[2] .. text:sub(tok.stop + 1 - offset)
  end
  return text
end

-- A routine's new values: toks replaced, those of a body given as a string (AS '...') in
-- it, a parameter's DEFAULT in its params too.
local function replaced_routine(x, s, toks)
  local defaults, body, outer, inner = {}, s.text_body, {}, {}
  local within = body and owned(s.body, {}) or {}
  for _, p in ipairs(s.params) do
    if p.default then
      owned(p.default, defaults)
    end
  end
  local changed = false
  for _, t in ipairs(toks) do
    local default = defaults[t[1]]
    changed = changed or default
    local list = within[t[1]] and inner or outer
    list[#list + 1] = t
  end
  if #inner > 0 then
    outer[#outer + 1] = { body, "'" .. replaced(body.value, inner, 0):gsub("'", "''") .. "'" }
  end
  local text = replaced(x.text, outer, 0)
  return {
    [x.col] = text,
    [4] = changed and require("flatql.routine").params_json(parser.parse(text)[1].params) or nil,
  }
end

---A routine's new values, { [column of flatql.routines] = value }, with the names of types in
---its text replaced (domain.lua): toks { token, new text }.
---@param text string its CREATE
---@param s table that parsed
---@param toks table[]
---@return table
function M.retyped_routine(text, s, toks)
  local new = replaced_routine({ text = text, col = 9 }, s, toks)[9]
  local made = parser.parse(new)[1]
  if made.routine == "method" then
    return { [9] = new } -- (its types: method.lua retyped_row)
  end
  return {
    [4] = require("flatql.routine").params_json(made.params),
    [5] = made.returns or NULL,
    [9] = new,
  }
end

---A statement's text with a text put before some of its tokens (sqlpath.lua): toks { token,
---text }, or { token, text, true }: the text in its place.
---@param s table a statement parsed alone
---@param toks table[]
---@return string
function M.qualified(s, toks)
  local list = {}
  local inner = s.text_body and owned(s.body, {}) or {}
  for k, t in ipairs(toks) do
    local from = inner[t[1]] and s.text_body.value or s.sql
    list[k] = { t[1], t[2] .. (t[3] and "" or from:sub(t[1].pos, t[1].stop)) }
  end
  if s.kind == "create_routine" then
    return replaced_routine({ text = s.sql, col = 1 }, s, list)[1]
  end
  return replaced(s.sql, list, 0)
end

-- The texts that change, as { [row] = { [col] = text } }: each planned with hooks that
-- note the tokens to replace (hooks: column(e, scope, cid), table(f, def), star(c, scope),
-- using(joined), each returning the token, or nil; using whether its name changes). A text
-- that does not plan now fails the statement as SQLite's renameTestSchema does ("error in
-- view v: ..."), but for a procedure's statement: those are the second value (check_texts).
local function renamed_texts(session, d, sc, def, new, hooks)
  local changes, failing = {}, {}
  for _, x in ipairs(texts_of(session, d, sc, def.name, true)) do
    local toks, seen, params = {}, {}, {}
    local named = false -- whether the text reads the table
    local tree, offset, names = parse_text(x)
    local mine = owned(tree, {})
    local function note(tok, text)
      if tok and mine[tok] and not seen[tok] then
        seen[tok] = true
        toks[#toks + 1] = { tok, text or name_text(tok, new) }
      end
    end
    session.renaming = {
      column = function(e, scope, cid)
        note(hooks.column and hooks.column(e, scope, cid))
      end,
      table = function(f, _, tdef)
        named = named or tdef == def
        note(hooks.table and hooks.table(f, tdef))
      end,
      star = function(c, scope)
        note(hooks.star and hooks.star(c, scope))
      end,
      using = function(tok, joined)
        note(hooks.using and hooks.using(joined) and tok)
      end,
      param = function(e)
        params[#params + 1] = e
      end,
    }
    local kept = 0 -- how many of toks are of statements that plan
    x.done = function(k, ok)
      if not ok then
        failing[statement_key(x, k)] = true
        for n = #toks, kept + 1, -1 do
          toks[n] = nil
        end
      end
      kept = #toks
      return true
    end
    local ok, err = pcall(plan_tree, session, x, def, tree, names)
    for _, p in ipairs(ok and x.t == "routines" and tree.params or {}) do
      if p.default then -- (one that fails now fails when used)
        pcall(planner.compile, p.default, planner.context(session, nil, null_param))
      end
    end
    session.renaming = nil
    if not ok then
      E.raise("ERROR", "error in %s %s: %s", WHAT[x.kind], x.name, message(err))
    end
    for _, e in ipairs(hooks.using and named and params or {}) do
      -- A parameter the column's new name would hide: f.x.
      if e.tok and not e.table and lower(e.name) == lower(new) then
        note(e.tok, catalog.quote_name(x.name) .. "." .. name_text(e.tok, e.name))
      end
    end
    if #toks > 0 then
      changes[x.row] = changes[x.row] or {}
      if x.t == "routines" then
        for col, text in pairs(replaced_routine(x, tree, toks)) do
          changes[x.row][col] = text
        end
      else
        changes[x.row][x.col] = replaced(x.text, toks, offset)
      end
    end
  end
  return changes, failing
end

-- An action's name in PostgreSQL's refusal of it on a materialized view (tablecmds.c
-- alter_table_type_to_string).
local AT_NAMES = {
  add_column = "ADD COLUMN",
  add_period = "ADD PERIOD",
  drop_period = "DROP PERIOD",
  drop_column = "DROP COLUMN",
  add_check = "ADD CONSTRAINT",
  alter_constraint = "ALTER CONSTRAINT",
  add_key = "ADD CONSTRAINT",
  add_foreign_key = "ADD CONSTRAINT",
  drop_constraint = "DROP CONSTRAINT",
  set_not_null = "ALTER COLUMN ... SET NOT NULL",
  drop_not_null = "ALTER COLUMN ... DROP NOT NULL",
  set_default = "ALTER COLUMN ... SET DEFAULT",
  drop_default = "ALTER COLUMN ... SET DEFAULT",
  set_type = "ALTER COLUMN ... SET DATA TYPE",
  add_identity = "ALTER COLUMN ... ADD IDENTITY",
  set_identity = "ALTER COLUMN ... SET",
  drop_identity = "ALTER COLUMN ... DROP IDENTITY",
  drop_expression = "ALTER COLUMN ... DROP EXPRESSION",
  options = "OPTIONS",
  column_options = "ALTER COLUMN ... OPTIONS",
}

-- What changes a column: not of a system-versioned table.
local UNVERSIONED = {
  drop_column = true,
  set_not_null = true,
  drop_not_null = true,
  set_default = true,
  drop_default = true,
  set_type = true,
  add_identity = true,
  set_identity = true,
  drop_identity = true,
  drop_expression = true,
}

-- The table ALTER TABLE names: its schema, definition, store, unit and schema there.
local function target(session, s)
  local dbs = session.dbs
  local ok, schema, def, st = pcall(dbs.find, dbs, s.schema, s.table)
  if not ok then
    error(schema, 0)
  end
  if def.system then
    E.raise("ERROR", "table %s may not be altered", def.name)
  end
  if s.matview and not def.matview then
    E.raise("ERROR", '"%s" is not a materialized view', def.name) -- tablecmds.c:21123
  elseif def.matview and AT_NAMES[s.action] then
    -- Only RENAME: its columns are its query's (ATSimplePermissions).
    E.raise(
      "ERROR",
      'ALTER action %s cannot be performed on relation "%s"',
      AT_NAMES[s.action],
      def.name
    )
  end
  if def.view then
    local a = s.action
    if a == "rename_table" then
      E.raise("ERROR", "view %s may not be altered", def.name)
    elseif a == "rename_column" then
      E.raise("ERROR", 'cannot rename columns of view "%s"', def.name)
    elseif a == "add_column" then
      E.raise("ERROR", "Cannot add a column to a view")
    elseif a == "drop_column" then
      E.raise("ERROR", 'cannot drop column from view "%s"', def.name)
    end
    E.raise("ERROR", 'cannot edit constraints of view "%s"', def.name)
  end
  require("flatql.typedtable").refuse(def, s)
  if def.sysperiod and def.sysperiod.mark and UNVERSIONED[s.action] then
    -- 11.12 SR 2, 11.19 SR 3: the old versions have the columns as they were
    E.raise("ERROR", "cannot alter a column of system-versioned table %s", def.name)
  end
  if session.fk_periods and require("flatql.fkey").pending_periods(session, schema, def.name) then
    E.raise("ERROR", "cannot alter table %s: deferred foreign key violations are pending", def.name)
  end
  if dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  local d, sc = dbs:unit_of(schema)
  if not d.catalog:def(sc, def.name) then
    E.raise(
      "ERROR",
      "table %s is not declared: CREATE TABLE adopts its file, then it may be altered",
      def.name
    )
  end
  if st then
    dbs:materialize(st)
  end
  return schema, def, st, d, sc
end

local function reserved(name)
  local l = lower(name)
  return l:sub(1, 7) == "sqlite_" or l:sub(1, 17) == "flatql_autoindex_"
end

-- The catalog's rows changed: fn(t, row) gives a row's new values in a copy (r), with the
-- texts edited.
local function update_catalog(session, d, changes, fn)
  local function edited(t, row)
    local r
    local edits = changes[row]
    if edits then
      r = copy(row)
      for col, text in pairs(edits) do
        r[col] = text
      end
    end
    local changed = fn and fn(t, r or row)
    if changed then
      r = changed
    end
    return r
  end
  session.journal:push(d.catalog:update(edited))
  session.journal:push(
    d.catalog:edit({ "routines", "domain_constraints", "assertions" }, function(t, row)
      local r = changes[row] and edited(t, row) or nil
      if r and t == "routines" then
        r[11] = catalog.now(session)
      end
      return r
    end)
  )
end

local function identity(def)
  local map = {}
  for cid = 1, #def.columns do
    map[cid] = cid
  end
  return map
end

-- An error when a column is one of a period's (11.13, 11.16, 11.19, 11.24 SR): what may not be done
-- to it.
local function not_of_period(def, cid, what)
  for _, per in pairs(def.periods or {}) do
    if per.from == cid or per.to == cid then
      local name = def.columns[cid].name
      E.raise("ERROR", 'cannot %s column "%s": period "%s" has it', what, name, per.name)
    end
  end
end

-- An error when a column's new name is a period's.
local function not_a_period(def, name)
  if def.periods and def.periods[lower(name)] then
    E.raise("ERROR", 'the name "%s" is a period\'s of table "%s"', name, def.name)
  end
end

-- RENAME TO (alter.c sqlite3AlterRenameTable).
local function rename_table(session, s)
  local dbs = session.dbs
  local schema, def, st, d, sc = target(session, s)
  local new = s.new
  if reserved(new) then
    E.raise("ERROR", "object name reserved for internal use: %s", new)
  end
  if dbs:exists(schema, new) or d.catalog:def(sc, new) or d.catalog:find_index(sc, new) then
    E.raise("ERROR", "there is already another table or index with this name: %s", new)
  elseif require("flatql.sequence").exists(session, schema, new) then
    E.raise("ERROR", 'relation "%s" already exists', new) -- a sequence's
  end
  require("flatql.domain").refuse_name(session, schema, new)
  if d.unit.kind == "file" and sc == "main" then
    E.raise("ERROR", "the one table of a database of one file cannot be renamed")
  end
  local path = st and st.file and dbs:new_path(schema, new, st.ext or (def.format or ""):lower())
  local old = def.name
  local changes, failing = renamed_texts(session, d, sc, def, new, {
    table = function(f, tdef)
      return tdef == def and f.ntok or nil
    end,
    column = function(e, scope)
      return scope.def == def and not scope.alias and not scope.trigger and e.ttok or nil
    end,
    star = function(c, scope)
      return scope.def == def and not scope.alias and c.ttok or nil
    end,
  })
  local lold = lower(old)
  local auto = "flatql_autoindex_" .. lold .. "_"
  local function autoname(v)
    if type(v) == "string" and lower(v):sub(1, #auto) == auto then
      return "flatql_autoindex_" .. new .. "_" .. v:sub(#auto + 1)
    end
    return v
  end
  local mv_columns = {}
  for i, c in ipairs(def.columns) do
    mv_columns[i] = c.name
  end
  update_catalog(session, d, changes, function(t, row)
    local r
    if row[1] == sc and lower(row[2]) == lold then
      r = copy(row)
      r[2] = new
      if t == "tables" and row[3] == "matview" then
        r[6] = require("flatql.matview").renamed(tostring(row[6]), new, mv_columns)
      elseif t == "indexes" then
        r[4] = autoname(r[4])
      elseif t == "index_columns" then
        r[3] = autoname(r[3])
      elseif t == "comments" and r[3] == "index" then
        r[4] = autoname(r[4])
      end
    end
    if t == "tables" and require("flatql.subtable").is_under(row, sc, old) then
      r = r or copy(row)
      r[13] = new
    end
    -- The sequences OWNED BY its columns.
    if
      t == "sequences"
      and row[1] == sc
      and type(row[11]) == "string"
      and lower(row[11]) == lold
    then
      r = r or copy(row)
      r[11] = new
    end
    -- The foreign keys naming it as their parent (alter.c renameTableFunc).
    if
      t == "constraints"
      and row[1] == sc
      and row[4] == "f"
      and lower(tostring(row[8])) == lold
    then
      r = r or copy(row)
      r[8] = new
    end
    return r
  end)
  require("flatql.reference").write(
    session,
    d,
    (require("flatql.reference").scoped(d, sc, old, new))
  )
  local ndef = assert(d.catalog:def(sc, new))
  if st then
    local nst = storage.altered(st, ndef, identity(ndef), nil, nil, path or nil)
    if not path then
      nst.file = nil
    end
    session.journal:push(dbs:rename_store(schema, old, new, nst))
  end
  M.check_texts(session, d, sc, ndef, "rename", nil, failing)
  return 0
end

-- RENAME [COLUMN] (alter.c sqlite3AlterRenameColumn).
local function rename_column(session, s)
  local dbs = session.dbs
  local schema, def, st, d, sc = target(session, s)
  local cid = def.by_name[lower(s.column)]
  if not cid then
    E.raise("ERROR", 'no such column: "%s"', s.column)
  end
  local new = s.new
  local other = def.by_name[lower(new)]
  if other and other ~= cid then
    E.raise("ERROR", "error in table %s after rename: duplicate column name: %s", def.name, new)
  end
  not_a_period(def, new)
  sysversion.check_name(new)
  sysversion.check_name(def.columns[cid].name)
  local oldname = def.columns[cid].name
  local changes, failing = renamed_texts(session, d, sc, def, new, {
    column = function(e, scope, c)
      return scope.def == def and c == cid and e.tok or nil
    end,
    -- USING (c): every table it joins is this one, so each c is renamed (else it stays, and
    -- the check after fails).
    using = function(joined)
      for _, j in ipairs(joined) do
        local scope, c = j[1], j[2]
        local base = scope.base
        if base and c > #scope.from.columns then
          scope = base -- a name AS alias (columns) leaves
        end
        if scope.def ~= def or c ~= cid then
          return false
        end
      end
      return true
    end,
  })
  local lt = lower(def.name)
  local lold = lower(oldname)
  -- A foreign key's list of names with the column's renamed, or nil when it has none.
  local function renamed_names(text)
    local names = catalog.names_of(text)
    local hit = false
    for i, n in ipairs(names or {}) do
      if lower(n) == lold then
        names[i], hit = new, true
      end
    end
    return hit and catalog.json_names(names) or nil
  end
  update_catalog(session, d, changes, function(t, row)
    if
      t == "sequences"
      and row[1] == sc
      and type(row[11]) == "string"
      and lower(row[11]) == lt
      and lower(tostring(row[12])) == lold
    then
      local r = copy(row)
      r[12] = new
      return r
    end
    if t == "constraints" and row[1] == sc and row[4] == "f" then
      -- Its columns (the table's own key), its parent's (alter.c renameColumnFunc).
      local r
      local cols = lower(row[2]) == lt and renamed_names(row[7])
      local refs = lower(tostring(row[8])) == lt and renamed_names(row[9])
      if cols or refs then
        r = copy(row)
        r[7], r[9] = cols or row[7], refs or row[9]
      end
      return r
    end
    if row[1] ~= sc or lower(row[2]) ~= lt then
      return nil
    end
    if t == "tables" and row[3] == "matview" then
      -- Its text names its columns.
      local names = {}
      for i, c in ipairs(def.columns) do
        names[i] = i == cid and new or c.name
      end
      local r = copy(row)
      r[6] = require("flatql.matview").renamed(tostring(row[6]), def.name, names)
      return r
    end
    if t == "columns" and row[3] == cid - 1 then
      local r = copy(row)
      r[4] = new
      return r
    elseif t == "periods" then
      local r = copy(row)
      for _, k in ipairs({ 4, 5 }) do
        r[k] = lower(tostring(row[k])) == lold and new or row[k]
      end
      return r
    elseif t == "comments" and row[3] == "column" and lower(tostring(row[4])) == lold then
      local r = copy(row)
      r[4] = new
      return r
    elseif t == "index_columns" and row[5] == cid - 1 then
      local r = copy(row)
      r[6] = new
      return r
    end
  end)
  local ndef = assert(d.catalog:def(sc, def.name))
  if st then
    local op = oldname ~= new and { op = "rename", old = oldname, new = new } or nil
    session.journal:push(
      dbs:replace_store(schema, def.name, storage.altered(st, ndef, identity(ndef), nil, op))
    )
  end
  M.check_texts(session, d, sc, ndef, "rename", nil, failing)
  return 0
end

-- A DEFAULT ALTER TABLE can give the rows a table has (alter.c sqlite3AlterFinishAddColumn
-- takes what sqlite3ValueFromExpr can read): a literal, signed or in parentheses, TRUE,
-- FALSE.
local CURRENT = { current_time = true, current_date = true, current_timestamp = true }
-- A new column's OPTIONS of a foreign table, checked by its wrapper's validator; stored
-- as columns.fdw_options.
local function med_options(d, def, c)
  local med = require("flatql.med")
  local srv = assert(med.server(d, def.foreign.server))
  local w = assert(med.wrapper(d, srv[2]))
  local list = med.apply({}, c.fdw_options)
  med.validate(d.realm, w[3], list, "column")
  return med.encode(list)
end

-- Whether a DEFAULT is written as it is (a value), else in parentheses (domain.lua too).
local plain_default
function plain_default(e)
  if e.kind == "literal" then
    return not (e.bare and CURRENT[lower(tostring(e.value))])
  elseif e.kind == "unary" and (e.op == "-" or e.op == "+") then
    return e.expr.kind == "literal"
  elseif e.introduced then -- _latin1'...'
    return true
  elseif e.kind == "array" then
    for _, x in ipairs(e.list) do
      if not plain_default(x) then
        return false
      end
    end
    return true
  elseif e.kind == "column" and not e.table and not e.quoted then
    local l = lower(e.name)
    return l == "true" or l == "false"
  end
  return false
end

-- ADD [COLUMN] (alter.c sqlite3AlterFinishAddColumn): at the end of the table; the rows
-- have its DEFAULT, written to a CSV file's lines, implied in JSON and YAML (a missing key
-- reads as it).
local function add_column(session, s)
  local dbs = session.dbs
  local schema, def, st, d, sc = target(session, s)
  local c = s.def
  if session.flagging and def.sysperiod and def.sysperiod.mark then -- 11.10 SR 3
    require("flatql.flagging").warn(session, "ADD COLUMN of a system-versioned table")
  end
  local ty = require("flatql.usercharset").declared(session, c.type, schema)
  c = ty == c.type and c or setmetatable({ type = ty }, { __index = c })
  require("flatql.domain").declared(session, c.type, schema)
  -- A SERIAL or identity column: its sequence, made with it; the rows there take its
  -- values (PostgreSQL's ATExecAddColumn fills them from it).
  local serial = c.type and require("flatql.sequence").SERIALS[c.type:lower()]
  local seqname, seqopts
  if serial or c.identity then
    local seqmod = require("flatql.sequence")
    local n = {}
    for k, v in pairs(c) do
      n[k] = v -- the parsed statement is kept for its next run: a copy changed
    end
    c, seqopts = n, {}
    for k, v in pairs(c.identity and c.identity.options or {}) do
      seqopts[k] = v
    end
    if serial and c.default then
      E.raise(
        "ERROR",
        'multiple default values specified for column "%s" of table "%s"',
        c.name,
        def.name
      )
    elseif serial and c.identity then
      E.raise(
        "ERROR",
        'both default and identity specified for column "%s" of table "%s"',
        c.name,
        def.name
      )
    elseif seqopts.owned ~= nil then
      E.raise("ERROR", "cannot change ownership of identity sequence")
    end
    if seqopts.sequence_name then
      seqname = seqopts.sequence_name[#seqopts.sequence_name]
      if seqmod.relation_exists(session, schema, seqname) then
        E.raise("ERROR", 'relation "%s" already exists', seqname)
      end
    else
      seqname = seqmod.choose_name(session, schema, def.name, c.name)
    end
    if serial then
      c.type, seqopts = serial, { as = serial }
      c.default_sql = "(nextval('" .. seqname:gsub("'", "''") .. "'))"
      c.default = nil -- not compiled as a constant one; the rows are filled below
    else
      seqopts.as = seqopts.as or seqmod.type_of(c.type or "", true)
    end
    c.notnull = true
  end
  not_a_period(def, c.name)
  sysversion.check_name(c.name)
  if c.system and not s.values then
    E.raise("ERROR", 'column "%s" is of no PERIOD FOR SYSTEM_TIME', c.name)
  end
  if def.by_name[lower(c.name)] then
    E.raise("ERROR", "duplicate column name: %s", c.name)
  elseif s.primary_key then
    E.raise("ERROR", "Cannot add a PRIMARY KEY column")
  elseif #s.unique > 0 then
    E.raise("ERROR", "Cannot add a UNIQUE column")
  end
  if c.collate then
    c.collate = collation.check(session, c.collate, schema)
  end
  require("flatql.sqlrow").only_null(c.type, c.default)
  local given = s.values and s.values[c.system] -- a system's column's (add_period)
  if c.default then
    local cx = planner.context(session, nil, null_param)
    cx.default_of, cx.home = c.name, planner.home_of(session, def)
    planner.compile(c.default, cx) -- constant, as CREATE TABLE's
  end
  local rows = st and sysversion.all(st) or {}
  local gen = c.generated
  if gen and gen.stored and #rows > 0 then
    E.raise("ERROR", "cannot add a STORED column") -- alter.c:470
  end
  if #rows > 0 and not gen and not seqname and not given then
    local null_default = not c.default or (c.default.kind == "literal" and c.default.value == NULL)
    if c.notnull and null_default then
      E.raise("ERROR", "Cannot add a NOT NULL column with default value NULL")
    elseif c.default and not plain_default(c.default) then
      E.raise("ERROR", "Cannot add a column with non-constant default")
    end
  end
  local cid = #def.columns
  local add = {
    {
      "columns",
      {
        sc,
        def.name,
        cid,
        c.name,
        c.type or NULL,
        c.notnull,
        c.default_sql or NULL,
        0,
        c.collate or NULL,
        false,
        c.notnull_conflict or NULL,
        d.catalog:type_owner(c.type) or NULL,
        gen and gen.sql or NULL,
        gen and (gen.stored and "stored" or "virtual") or NULL,
        def.foreign and med_options(d, def, c) or NULL,
        c.identity and c.identity.when or NULL,
      },
    },
  }
  for _, k in ipairs(s.checks) do
    local row = catalog.check_row(sc, def.name, k.name, k.sql, cid, k.enforced)
    add[#add + 1] = { "constraints", row }
  end
  for _, fk in ipairs(s.foreign_keys or {}) do
    local null_default = not c.default or (c.default.kind == "literal" and c.default.value == NULL)
    if #rows > 0 and not null_default and require("flatql.fkey").enabled(session) then
      E.raise("ERROR", "Cannot add a REFERENCES column with non-NULL default value") -- alter.c:461
    end
    add[#add + 1] = { "constraints", catalog.fkey_row(sc, def.name, fk, cid) }
  end
  for _, ix in ipairs(def.indexes) do
    if ix.entire then -- UNIQUE (VALUE) has the column too
      local coll = d.catalog:default_collation(sc, c.type, c.collate)
      local term = { sc, def.name, ix.name, #ix.cols, cid, c.name, false, coll, NULL }
      add[#add + 1] = { "index_columns", term }
    end
  end
  session.journal:push(d.catalog:insert_rows(add))
  local seqrow = seqname
    and require("flatql.sequence").make(
      session,
      schema,
      seqname,
      seqopts,
      def.name,
      c.name,
      c.identity ~= nil
    )
  local ndef = assert(d.catalog:def(sc, def.name))
  local fill = gen and planner.generated(session, ndef)
  if seqrow then
    local seq = { d = d, sc = sc, row = seqrow }
    fill = function(row)
      row[cid + 1] = require("flatql.sequence").next_of(session, seq)
    end
  end
  if #s.checks > 0 then
    -- Names the table's columns only (SQLite tests the table's schema after the change).
    local ok, err = pcall(planner.checks, session, ndef, s.checks, schema)
    if not ok then
      E.raise("ERROR", "error in table %s after add column: %s", def.name, message(err))
    end
  end
  if st then
    local value = NULL ---@type any
    if given then
      value = given
    elseif not seqrow then
      value = planner.default_value(session, ndef, cid + 1)
    end
    if value ~= NULL and #rows > 0 then
      -- The rows' value must fit the column's type (types are enforced: SQLite's STRICT).
      local col = ndef.columns[cid + 1]
      value = T.store(value, col)
      if value == nil then
        E.raise("ERROR", "type mismatch on DEFAULT")
      elseif col.xtype and col.xtype.input then
        value = col.xtype.input(value) -- a data type's canonical value (design 16.10)
      end
    end
    local dom = ndef.columns[cid + 1].domain
    if dom and #rows > 0 and not seqrow then
      -- Of a domain: its DEFAULT the rows take must be constant, and pass its constraints
      -- (PostgreSQL rewrites the table, checking each row).
      if not c.default and dom.default then
        local e = parser.parse("SELECT " .. dom.default)[1].columns[1].expr
        if not plain_default(e) then -- as a column's own (above)
          E.raise("ERROR", "Cannot add a column with non-constant default")
        end
      end
      require("flatql.domain").check(session, dom, value)
    end
    local map = identity(def)
    map[cid + 1] = false
    -- A VIRTUAL generated column is not in the file: its values are computed (a STORED
    -- one is added to an empty table only).
    local op = not (gen and not gen.stored)
        and { op = "add", name = c.name, col = ndef.columns[cid + 1] }
      or nil
    local nst = storage.altered(st, ndef, map, value, op)
    if given then
      storage.write_missing(nst, cid + 1) -- no DEFAULT that a missing key would read as
    end
    if fill then
      for _, row in ipairs(sysversion.all(nst)) do
        fill(row)
      end
    end
    -- The rows as they are must pass its CHECKs, and a generated column's NOT NULL, row by
    -- row (no name in the message, as SQLite's pragma_quick_check test, alter.c:531).
    local checks = planner.checks(session, ndef)
    local notnull = gen and c.notnull
    if checks or notnull then
      for _, row in ipairs(nst.rows) do
        if notnull and row[cid + 1] == NULL then
          constraint.fail({ def = ndef, column = cid + 1 }, "NOT NULL constraint failed")
        elseif checks then
          local bad, check = checks(row, true)
          if bad then
            constraint.fail({ def = ndef, item = check }, "CHECK constraint failed")
          end
        end
      end
    end
    session.journal:push(dbs:replace_store(schema, def.name, nst))
  end
  return 0
end

-- DROP [COLUMN] (alter.c sqlite3AlterDropColumn): not a PRIMARY KEY's, a UNIQUE's or the
-- last; its own CHECKs go with it; anything else that names it fails the statement.
local function drop_column(session, s)
  local dbs = session.dbs
  local schema, def, st, d, sc = target(session, s)
  local cid = def.by_name[lower(s.column)]
  if not cid then
    E.raise("ERROR", 'no such column: "%s"', s.column)
  end
  local col = def.columns[cid]
  if col.pk > 0 then
    E.raise("ERROR", 'cannot drop PRIMARY KEY column: "%s"', col.name)
  end
  not_of_period(def, cid, "drop")
  for _, ix in ipairs(def.indexes) do
    if ix.origin == "u" and #ix.cols == 1 and ix.cols[1] == cid then
      E.raise("ERROR", 'cannot drop UNIQUE column: "%s"', col.name)
    end
  end
  if #def.columns == 1 then
    E.raise("ERROR", 'cannot drop column "%s": no other columns exist', col.name)
  end
  -- What names it by number: an index's term, a table UNIQUE of several columns.
  for _, ix in ipairs(def.indexes) do
    for _, k in ipairs(ix.entire and {} or ix.cols) do
      if k == cid then
        E.raise(
          "ERROR",
          "error in %s %s after drop column: no such column: %s",
          ix.origin == "c" and "index" or "table",
          ix.origin == "c" and ix.name or def.name,
          col.name
        )
      end
    end
  end
  for _, x in ipairs(texts_of(session, d, sc, def.name)) do
    local ok, err = pcall(plan_text, session, x, def)
    if not ok then
      E.raise("ERROR", "error in %s %s: %s", WHAT[x.kind], x.name, message(err))
    end
  end
  -- A table's FOREIGN KEY naming it (a column's REFERENCES goes with its column).
  for _, fk in ipairs(def.fkeys or {}) do
    for _, n in ipairs(fk.cid and {} or fk.names) do
      if lower(n) == lower(col.name) then
        E.raise(
          "ERROR",
          'error in table %s after drop column: unknown column "%s" in foreign key definition',
          def.name,
          n
        )
      end
    end
  end
  local lt, c0 = lower(def.name), cid - 1
  local entire = {}
  for _, ix in ipairs(def.indexes) do
    entire[ix.name] = ix.entire
  end
  local function mine(row)
    return row[1] == sc and lower(row[2]) == lt
  end
  session.journal:push(d.catalog:remove_rows(function(t, row)
    if not mine(row) then
      return true
    elseif t == "columns" then
      return row[3] ~= c0
    elseif t == "constraints" then
      return row[6] ~= c0
    elseif t == "index_columns" then
      return row[5] ~= c0 -- UNIQUE (VALUE)'s
    elseif t == "comments" then
      return not (row[3] == "column" and lower(tostring(row[4])) == lower(col.name))
    end
    return true
  end))
  -- The sequences OWNED BY the column go with it.
  require("flatql.sequence").drop_owned(session, d, sc, def.name, col.name)
  session.journal:push(d.catalog:update(function(t, row)
    if not mine(row) then
      return nil
    end
    local at = (t == "columns" and 3)
      or ((t == "index_columns") and 5)
      or (t == "constraints" and 6)
    if at and type(row[at]) == "number" and row[at] > c0 then
      local r = copy(row)
      r[at] = row[at] - 1
      if t == "index_columns" and entire[row[3]] then
        r[4] = row[4] - 1 -- its place in the key too: the columns' order
      end
      return r
    end
  end))
  local ndef = assert(d.catalog:def(sc, def.name))
  local plain = s.after ~= nil
  for _, c in ipairs(ndef.columns) do
    plain = plain or not c.generated
  end
  if not plain then -- build.c:2911
    E.raise(
      "ERROR",
      "error in table %s after drop column: must have at least one non-generated column",
      def.name
    )
  end
  local cascade = s.cascade and schema or nil
  M.check_texts(session, d, sc, ndef, s.after or "drop column", cascade)
  if st then
    local map = {}
    for k = 1, #def.columns do
      if k ~= cid then
        map[#map + 1] = k
      end
    end
    local op = { op = "drop", name = col.name }
    local nst = storage.altered(st, ndef, map, nil, op)
    if s.action == "drop_versioning" then
      nst.history = nil -- 11.30 GR 2
    end
    session.journal:push(dbs:replace_store(schema, def.name, nst))
  end
  return 0
end

-- A constraint's name must be new in its table, in any letter case.
local function new_constraint(def, name)
  if not name then
    return
  end
  local ln = lower(name)
  for _, list in ipairs({ def.checks or {}, def.fkeys or {}, def.indexes or {} }) do
    for _, c in ipairs(list) do
      local n = c.name
      if list == def.indexes then
        n = c.constraint
      end
      if n and lower(n) == ln then
        E.raise("ERROR", "constraint %s already exists", name)
      end
    end
  end
end

-- PostgreSQL's refusal of a key on a foreign table (parse_utilcmd.c:923).
local function no_foreign_table(def, what)
  if def.foreign then
    E.raise("ERROR", "%s constraints are not supported on foreign tables", what)
  end
end

-- The table's store under its definition as the catalog has it now: its indexes built from
-- the rows again (a UNIQUE one fails on a duplicate key).
local function rebuild(session, d, sc, schema, def, st)
  local ndef = assert(d.catalog:def(sc, def.name))
  if st then
    session.journal:push(
      session.dbs:replace_store(schema, def.name, storage.altered(st, ndef, identity(ndef)))
    )
  end
  return ndef
end

-- ADD [CONSTRAINT name] PRIMARY KEY | UNIQUE (columns) (the standard's F381, F388;
-- PostgreSQL's ATExecAddIndexConstraint): recorded as CREATE TABLE records it (an INTEGER
-- PRIMARY KEY is the rowid's alias); the rows must have the key, a PRIMARY KEY's columns
-- no NULL.
local function add_key(session, s)
  local schema, def, st, d, sc = target(session, s)
  local k = catalog.entire_key(s.key, def.columns)
  if k.period then
    require("flatql.period").of_key(def, k.period)
  end
  local pk = k.origin == "pk"
  no_foreign_table(def, pk and "primary key" or "unique")
  if pk and def.under then -- 11.24 SR 2
    E.raise("ERROR", "subtable %s cannot have a PRIMARY KEY", def.name)
  end
  if pk and def.pk then
    E.raise("ERROR", 'table "%s" has more than one primary key', def.name)
  end
  new_constraint(def, k.name)
  local terms, cids = {}, {}
  for n, c in ipairs(k.columns) do
    local cid = def.by_name[lower(c.name)]
    if not cid then
      E.raise("ERROR", "no such column: %s", c.name)
    end
    local col = def.columns[cid]
    for _, had in ipairs(cids) do
      if had == cid then -- parse_utilcmd.c transformIndexConstraint
        E.raise(
          "ERROR",
          'column "%s" appears twice in %s constraint',
          col.name,
          pk and "primary key" or "unique"
        )
      end
    end
    if pk and col.generated then
      E.raise("ERROR", "generated columns cannot be part of the PRIMARY KEY")
    end
    local coll = c.collate
      or d.catalog:type_collation(col.type)
      or collation.own(session, col, schema)
    coll = collation.check(session, coll, schema) -- no such collation sequence
    terms[n] = { cid = cid - 1, name = col.name, desc = c.desc == true, coll = coll }
    cids[n] = cid
  end
  if pk then
    local col = def.columns[cids[1]]
    if
      k.deferrable
      and not k.period
      and #cids == 1
      and not terms[1].desc
      and (col.type or ""):upper() == "INTEGER"
    then
      E.raise("UNSUPPORTED", "a deferrable INTEGER PRIMARY KEY is not supported")
    end
    for _, row in ipairs(st and st.rows or {}) do
      for _, cid in ipairs(cids) do
        if row[cid] == NULL then
          constraint.fail(
            { def = def, column = cid, name = k.name, adding = { cids = cids, suffix = "pkey" } },
            "NOT NULL constraint failed: %s.%s",
            def.name,
            def.columns[cid].name
          )
        end
      end
    end
  end
  session.journal:push(d.catalog:add_key(sc, def.name, {
    origin = k.origin,
    terms = terms,
    conflict = k.conflict,
    deferrable = k.deferrable,
    name = k.name,
    nulls = k.nulls_not_distinct,
    entire = k.entire,
    period = k.period,
  }))
  sysversion.check_table(assert(d.catalog:def(sc, def.name)))
  rebuild(session, d, sc, schema, def, st)
  require("flatql.inherit").added(session, schema, def.name)
  return 0
end

-- ADD [CONSTRAINT name] FOREIGN KEY (columns) REFERENCES ... (F381; PostgreSQL's
-- ATAddForeignKeyConstraint): each row must have its parent row, unless the session does
-- not check foreign keys.
local function add_foreign_key(session, s)
  local schema, def, _, d, sc = target(session, s)
  local fk = s.foreign_key
  no_foreign_table(def, "foreign key")
  new_constraint(def, fk.name)
  require("flatql.period").check_key(def, fk)
  for _, n in ipairs(fk.columns) do
    if not def.by_name[lower(n)] then
      E.raise("ERROR", 'unknown column "%s" in foreign key definition', n)
    end
    T.groupable(def.columns[def.by_name[lower(n)]], "FOREIGN KEY")
  end
  session.journal:push(
    d.catalog:insert_rows({ { "constraints", catalog.fkey_row(sc, def.name, fk) } })
  )
  local ndef = assert(d.catalog:def(sc, def.name))
  sysversion.check_table(ndef)
  require("flatql.fkey").check_added(session, schema, ndef, ndef.fkeys[#ndef.fkeys])
  return 0
end

-- ADD [CONSTRAINT name] CHECK (expr) (alter.c, SQLite 3.54): a table's CHECK, which the
-- rows must pass ("constraint failed").
local function add_check(session, s)
  local schema, def, st, d, sc = target(session, s)
  local k = s.check
  new_constraint(def, k.name)
  local check = planner.checks(session, def, { k }, schema) -- its errors: no such column...
  if check and st then
    session.dbs:wrote(st) -- one with a subquery is checked at the statement's end
    for _, row in ipairs(st.rows) do
      if check(row, true) then
        local adding = { cids = catalog.columns_named(def, k.sql), suffix = "check" }
        constraint.fail({ def = def, name = k.name, adding = adding }, "constraint failed")
      end
    end
  end
  local row = catalog.check_row(sc, def.name, k.name, k.sql, nil, k.enforced)
  session.journal:push(d.catalog:insert_rows({ { "constraints", row } }))
  sysversion.check_table(assert(d.catalog:def(sc, def.name)))
  if k.enforced ~= false then
    require("flatql.inherit").added(session, schema, def.name)
  end
  return 0
end

-- The CHECK or FOREIGN KEY of that name (as DROP CONSTRAINT finds it: written, else made).
local function enforceable(def, name)
  local ln = lower(name)
  for _, list in ipairs({ def.checks or {}, def.fkeys or {} }) do
    for _, c in ipairs(list) do
      if c.name and lower(c.name) == ln then
        return c
      end
    end
  end
  for _, c in ipairs(catalog.constraints_of(def)) do
    if lower(c.name) == ln then
      local item = c.check or c.fk
      if not item or c.check and c.check.period then
        E.raise(
          "ERROR",
          'cannot alter enforceability of constraint "%s" of relation "%s"', -- tablecmds.c
          c.name,
          def.name
        )
      end
      return item
    end
  end
  E.raise("ERROR", "no such constraint: %s", name)
end

-- ALTER CONSTRAINT name [NOT] ENFORCED (the standard's 11.25, PostgreSQL's): enforced, the
-- rows are checked as ADD CONSTRAINT checks them.
local function alter_constraint(session, s)
  local schema, def, st, d, sc = target(session, s)
  local c = enforceable(def, s.name)
  if c.enforced == s.enforced then
    return 0
  end
  if c.names and (session.fk_deferred or 0) > 0 then
    E.raise(
      "ERROR",
      "cannot alter foreign key %s: deferred foreign key violations are pending",
      s.name
    )
  end
  session.journal:push(d.catalog:edit({ "constraints" }, function(_, row)
    if row ~= c.row then
      return nil
    end
    local r = copy(row)
    r[14] = catalog.enforced_value(s.enforced)
    return r
  end))
  if not s.enforced then
    return 0
  end
  local ndef = assert(d.catalog:def(sc, def.name))
  if c.names then
    for i, fk in ipairs(def.fkeys) do
      if fk == c then
        require("flatql.fkey").check_added(session, schema, ndef, ndef.fkeys[i])
      end
    end
    return 0
  end
  local check = planner.checks(session, def, { { sql = c.sql, name = c.name } }, schema)
  if check and st then
    session.dbs:wrote(st)
    for _, row in ipairs(st.rows) do
      if check(row, true) then
        constraint.fail({ def = def, item = c }, "constraint failed")
      end
    end
  end
  require("flatql.inherit").added(session, schema, def.name)
  return 0
end

-- DROP CONSTRAINT of a PRIMARY KEY or UNIQUE (ix of def.indexes). A foreign key whose
-- parent key it is keeps it, or goes with it (CASCADE); a PRIMARY KEY's columns stay NOT
-- NULL (both PostgreSQL's).
local function drop_key(session, s, schema, def, st, d, sc, ix)
  local pk = ix.origin == "pk"
  require("flatql.typedtable").refuse_key(def, ix)
  if pk and def.without_rowid then
    E.raise("ERROR", "cannot drop the PRIMARY KEY of a WITHOUT ROWID table: %s", def.name)
  elseif pk and def.autoincrement then
    E.raise("ERROR", "cannot drop the PRIMARY KEY of an AUTOINCREMENT column: %s", def.name)
  end
  local fkey = require("flatql.fkey")
  local before = fkey.broken(session, schema, def)
  session.journal:push(d.catalog:remove_index(sc, ix.name))
  if pk then
    session.journal:push(d.catalog:remove_primary_key(sc, def.name))
  end
  local ndef = rebuild(session, d, sc, schema, def, st)
  local _, new = fkey.broken(session, schema, ndef, before)
  if new[1] and not s.cascade then
    E.raise(
      "ERROR",
      "cannot drop constraint %s on table %s because other objects depend on it",
      s.name,
      def.name
    )
  elseif new[1] then
    if (session.fk_deferred or 0) > 0 then
      E.raise(
        "ERROR",
        "cannot drop constraint %s: deferred foreign key violations are pending",
        s.name
      )
    end
    local gone = {}
    for _, x in ipairs(new) do
      gone[x.row] = true
    end
    session.journal:push(d.catalog:remove_rows(function(_, row)
      return not gone[row]
    end))
  end
  return 0
end

-- DROP CONSTRAINT name [RESTRICT | CASCADE]: the first CHECK or foreign key of that name,
-- else the PRIMARY KEY or UNIQUE of that name, or whose index has it (one without a name),
-- else the one without a name for which catalog.constraints_of makes it.
-- A named NOT NULL's or DEFAULT's name is not recorded: "no such constraint".
local function drop_constraint(session, s)
  local schema, def, st, d, sc = target(session, s)
  local ln = lower(s.name)
  local gone -- the constraint's row of flatql.constraints
  for _, list in ipairs({ def.checks or {}, def.fkeys or {} }) do
    for _, c in ipairs(list) do
      if not gone and c.name and lower(c.name) == ln then
        gone = c.row
      end
    end
  end
  if not gone then
    for _, field in ipairs({ "constraint", "name" }) do
      for _, ix in ipairs(def.indexes) do
        if ix.origin ~= "c" and ix[field] and lower(ix[field]) == ln then
          return drop_key(session, s, schema, def, st, d, sc, ix)
        end
      end
    end
    local made = catalog.made_constraint(def, s.name)
    if not made then
      E.raise("ERROR", "no such constraint: %s", s.name)
    end
    ---@cast made -nil
    if made.kind == "n" then
      E.raise(
        "ERROR",
        "constraint %s is a NOT NULL: ALTER COLUMN %s DROP NOT NULL drops it",
        made.name,
        def.columns[made.cids[1]].name
      )
    elseif made.index then
      return drop_key(session, s, schema, def, st, d, sc, made.index)
    end
    local c = made.check or made.fk
    if c and c.period and made.check then
      E.raise(
        "ERROR",
        "constraint %s is of period %s: DROP PERIOD drops it",
        made.name,
        c.period.name
      )
    end
    gone = c and c.row
  end
  for _, fk in ipairs(def.fkeys or {}) do
    if fk.row == gone and (session.fk_deferred or 0) > 0 then
      E.raise(
        "ERROR",
        "cannot drop foreign key %s: deferred foreign key violations are pending",
        s.name
      )
    end
  end
  session.journal:push(d.catalog:remove_rows(function(_, row)
    return row ~= gone
  end))
  return 0
end

-- ALTER [COLUMN] c SET NOT NULL [ON CONFLICT alg] / DROP NOT NULL.
local function not_null(session, s)
  local schema, def, st, d, sc = target(session, s)
  local cid = def.by_name[lower(s.column)]
  if not cid then
    E.raise("ERROR", "no such column: %s", s.column)
  end
  local set = s.action == "set_not_null"
  if not set and def.columns[cid].identity then
    -- tablecmds.c:8411
    E.raise(
      "ERROR",
      'column "%s" of relation "%s" is an identity column',
      def.columns[cid].name,
      def.name
    )
  end
  if not set then
    not_of_period(def, cid, "drop NOT NULL of")
  end
  if set and st then
    for _, row in ipairs(st.rows) do
      if row[cid] == NULL then
        local adding = { cids = { cid }, suffix = "not_null" }
        constraint.fail({ def = def, column = cid, adding = adding }, "constraint failed")
      end
    end
  end
  local lt = lower(def.name)
  session.journal:push(d.catalog:update(function(t, row)
    if t == "columns" and row[1] == sc and lower(row[2]) == lt and row[3] == cid - 1 then
      local r = copy(row)
      r[6] = set
      r[11] = set and s.conflict or NULL
      return r
    end
  end))
  if set then
    require("flatql.inherit").added(session, schema, def.name)
  end
  return 0
end

local function column_of(def, s)
  local cid = def.by_name[lower(s.column)]
  if not cid then
    E.raise("ERROR", "no such column: %s", s.column)
  end
  return cid, def.columns[cid]
end

-- A column's row of flatql.columns changed by fn(copy).
local function update_column(session, d, sc, def, cid, fn)
  local lt = lower(def.name)
  session.journal:push(d.catalog:update(function(t, row)
    if t == "columns" and row[1] == sc and lower(row[2]) == lt and row[3] == cid - 1 then
      return fn(copy(row))
    end
  end))
end

-- ALTER [COLUMN] c SET DEFAULT e | DROP DEFAULT (tablecmds.c ATExecColumnDefault): the
-- catalog's only, the rows keep their values. A JSON or YAML record without the key read
-- it as the old DEFAULT (design 7.6): it is written with that value.
local function column_default(session, s)
  local dbs = session.dbs
  local schema, def, st, d, sc = target(session, s)
  local cid, col = column_of(def, s)
  if col.generated then
    E.raise("ERROR", 'column "%s" of relation "%s" is a generated column', col.name, def.name)
  elseif col.identity then
    -- tablecmds.c:8820 (DROP DEFAULT's hint: ALTER TABLE ... ALTER COLUMN ... DROP IDENTITY)
    E.raise("ERROR", 'column "%s" of relation "%s" is an identity column', col.name, def.name)
  elseif col.system then -- 11.12 SR 9
    not_of_period(def, cid, "set the DEFAULT of")
  end
  local text = NULL
  if s.action == "set_default" then
    require("flatql.sqlrow").only_null(col.type, s.default)
    local cx = planner.context(session, nil, null_param)
    cx.default_of, cx.home = col.name, planner.home_of(session, def)
    planner.compile(s.default, cx) -- constant, as CREATE TABLE's
    if distinct.any(session) then
      distinct.assign(session, col, overload.type_of(s.default, cx))
    end
    -- In parentheses unless a value: CREATE TABLE's DEFAULT takes no more (.schema).
    text = plain_default(s.default) and s.default_sql or ("(" .. s.default_sql .. ")")
  end
  update_column(session, d, sc, def, cid, function(r)
    r[7] = text
    return r
  end)
  if st and not def.foreign then
    local ndef = assert(d.catalog:def(sc, def.name))
    local nst = storage.altered(st, ndef, identity(ndef), nil, nil)
    storage.write_missing(nst, cid)
    session.journal:push(dbs:replace_store(schema, def.name, nst))
  end
  return 0
end

-- ALTER [COLUMN] c DROP EXPRESSION [IF EXISTS] (the standard's F385; tablecmds.c
-- ATExecDropExpression): a stored generated column becomes an ordinary one, its values
-- those it holds. A virtual one has none to keep: refused, as PostgreSQL's.
local function drop_expression(session, s)
  local dbs = session.dbs
  local schema, def, st, d, sc = target(session, s)
  local cid, col = column_of(def, s)
  if not (col.generated and col.generated.stored) then
    if col.generated then
      E.raise(
        "UNSUPPORTED",
        "ALTER TABLE / DROP EXPRESSION is not supported for virtual generated columns"
      )
    elseif s.if_exists then
      require("flatql.declare").notify(
        session,
        "notice",
        'column "%s" of relation "%s" is not a generated column, skipping',
        col.name,
        def.name
      )
      return 0
    end
    E.raise("ERROR", 'column "%s" of relation "%s" is not a generated column', col.name, def.name)
  end
  update_column(session, d, sc, def, cid, function(r)
    r[13], r[14] = NULL, NULL
    return r
  end)
  if st and not def.foreign then
    local ndef = assert(d.catalog:def(sc, def.name))
    local nst = storage.altered(st, ndef, identity(ndef), nil, nil)
    session.journal:push(dbs:replace_store(schema, def.name, nst))
  end
  return 0
end

-- What names a column whose type ALTER COLUMN ... TYPE changes, as PostgreSQL refuses it
-- (tablecmds.c RememberAllDependentForRebuilding): a view (any reference, * too), a
-- trigger's UPDATE OF or WHEN, another generated column, a routine's body. CHECKs and indexes
-- are planned again with the new type.
local function type_dependents(session, d, sc, def, cid)
  for _, x in ipairs(texts_of(session, d, sc, def.name, true)) do
    local routine = x.t == "routines"
    local k = x.kind
    if k == "view" or k == "trigger" or routine or (k == "generated" and x.row[3] ~= cid - 1) then
      local tree, _, names = parse_text(x)
      local when = k == "trigger" and tree.when and owned(tree.when, {}) or nil
      local of = {}
      for _, tok in ipairs(k == "trigger" and tree.column_toks or {}) do
        of[tok] = true
      end
      local hit = false
      session.renaming = {
        column = function(e, scope, c)
          if scope.def == def and c == cid then
            hit = hit or k ~= "trigger" or (when and when[e]) or of[e.tok] or false
          end
        end,
        table = function() end,
        whole = function(tdef) -- (an INSERT without a list names every column)
          hit = hit or (routine and tdef == def)
        end,
        star = function(_, scope)
          hit = hit or ((k == "view" or routine) and scope.def == def)
        end,
      }
      x.done = function()
        return true -- (a procedure's statement may fail, as it may when it is made)
      end
      local ok, err = pcall(plan_tree, session, x, def, tree, names)
      session.renaming = nil
      if not ok and not routine then
        E.raise("ERROR", "error in %s %s: %s", WHAT[k], x.name, message(err))
      end
      if hit and routine then
        E.raise("ERROR", "cannot alter type of a column used by a function or procedure")
      elseif hit and k == "view" then
        E.raise("ERROR", "cannot alter type of a column used by a view or rule")
      elseif hit and k == "trigger" then
        E.raise("ERROR", "cannot alter type of a column used in a trigger definition")
      elseif hit then
        E.raise("ERROR", "cannot alter type of a column used by a generated column")
      end
    end
  end
end

-- ALTER [COLUMN] c ADD GENERATED ... AS IDENTITY [(options)] | SET GENERATED ... | SET
-- option | RESTART [[WITH] n] | DROP IDENTITY [IF EXISTS] (tablecmds.c ATExecAddIdentity,
-- ATExecSetIdentity, ATExecDropIdentity). Its sequence is made, changed or dropped with
-- the column's row, in the transaction.
local function identity_column(session, s)
  local schema, def, _, d, sc = target(session, s)
  local cid = def.by_name[lower(s.column)]
  if not cid then
    E.raise("ERROR", 'column "%s" of relation "%s" does not exist', s.column, def.name)
  end
  local col = def.columns[cid]
  local seqmod = require("flatql.sequence")
  if s.action == "add_identity" then
    not_of_period(def, cid, "make an identity column of")
    if not col.notnull then
      E.raise(
        "ERROR",
        'column "%s" of relation "%s" must be declared NOT NULL before identity can be added',
        col.name,
        def.name
      )
    elseif col.identity then
      E.raise(
        "ERROR",
        'column "%s" of relation "%s" is already an identity column',
        col.name,
        def.name
      )
    elseif col.default_sql or col.generated then
      E.raise(
        "ERROR",
        'column "%s" of relation "%s" already has a default value',
        col.name,
        def.name
      )
    end
    local o = {}
    for k, v in pairs(s.identity.options) do
      o[k] = v
    end
    if o.owned ~= nil then
      E.raise("ERROR", "cannot change ownership of identity sequence")
    end
    local name
    if o.sequence_name then
      name = o.sequence_name[#o.sequence_name]
      if seqmod.relation_exists(session, schema, name) then
        E.raise("ERROR", 'relation "%s" already exists', name)
      end
    else
      name = seqmod.choose_name(session, schema, def.name, col.name)
    end
    o.as = o.as or seqmod.type_of(col.type or "", true)
    seqmod.make(session, schema, name, o, def.name, col.name, true)
    update_column(session, d, sc, def, cid, function(r)
      r[16] = s.identity.when
      return r
    end)
    return 0
  end
  if not col.identity then
    if s.if_exists then
      require("flatql.declare").notify(
        session,
        "notice",
        'column "%s" of relation "%s" is not an identity column, skipping',
        col.name,
        def.name
      )
      return 0
    end
    E.raise("ERROR", 'column "%s" of relation "%s" is not an identity column', col.name, def.name)
  end
  if s.action == "drop_identity" then
    seqmod.remove_identity(session, d, sc, def.name, col.name)
    update_column(session, d, sc, def, cid, function(r)
      r[16] = NULL
      return r
    end)
    return 0
  end
  local o, change = {}, false
  for k, v in pairs(s.identity.options) do
    if k ~= "generated" and k ~= "at" then
      o[k], change = v, true
    end
  end
  if change then
    seqmod.change(session, assert(seqmod.identity_of(d, sc, def.name, col.name)), o)
  end
  local when = s.identity.options.generated
  if when then
    update_column(session, d, sc, def, cid, function(r)
      r[16] = when
      return r
    end)
  end
  return 0
end

-- The indexes of a column of the collation it had by default (was) are of its new one's (now): a
-- PRIMARY KEY's, a UNIQUE's and others, but those with another COLLATE (tablecmds.c
-- RememberIndexForRebuilding: an index's text has no COLLATE that is its column's).
local function follow_collation(session, d, sc, def, cid, was, now)
  local cat = d.catalog
  local order, own = cat:order(sc, was)
  local lt = lower(def.name)
  session.journal:push(cat:edit({ "index_columns" }, function(_, row)
    if row[1] ~= sc or lower(row[2]) ~= lt or row[5] ~= cid - 1 or type(row[8]) ~= "string" then
      return nil
    end
    local o, r = cat:order(sc, row[8])
    if lower(o) ~= lower(order) or r ~= own then
      return nil
    end
    local new = copy(row)
    new[8] = now
    return new
  end))
end

-- ALTER [COLUMN] c [SET DATA] TYPE t [COLLATE c] [USING e] (tablecmds.c
-- ATPrepAlterColumnType, ATExecAlterColumnType): every row's value converted to the new
-- type (USING's, computed from the row as it was), without loss as a write converts; the
-- table checked and its indexes made again; its DEFAULT must convert.
local function set_type(session, s)
  local schema, def, st, d, sc = target(session, s)
  local cid, col = column_of(def, s)
  not_of_period(def, cid, "alter the type of")
  local kept = require("flatql.usercharset").declared(session, s.type, schema)
  s = kept == s.type and s or setmetatable({ type = kept }, { __index = s })
  require("flatql.domain").declared(session, s.type, schema)
  if s.using and col.generated then
    E.raise("ERROR", "cannot specify USING when altering type of generated column")
  elseif s.using and def.foreign then
    E.raise("ERROR", '"%s" is not a table', def.name)
  elseif col.autoincrement and s.type:upper() ~= "INTEGER" then
    E.raise("ERROR", "AUTOINCREMENT is only allowed on an INTEGER PRIMARY KEY")
  end
  if s.collate then
    s.collate = collation.check(session, s.collate, schema)
  end
  type_dependents(session, d, sc, def, cid)
  if col.identity then
    -- Its sequence takes the type (parse_utilcmd.c transformAlterTableStmt: ALTER SEQUENCE
    -- ... AS), which must be an integer one.
    local seqmod = require("flatql.sequence")
    local ty = seqmod.type_of(s.type, true)
    seqmod.change(session, assert(seqmod.identity_of(d, sc, def.name, col.name)), { as = ty })
  end
  local x, t
  if s.using then
    x, t = planner.transform_expr(session, def, s.using)
  elseif not col.generated then
    t = distinct.any(session) and distinct.of_column(session, col) or nil
  end
  local f = x and x.f
  local vals = {}
  if f and st then
    for i, row in ipairs(st.rows) do
      vals[i] = f(row)
    end
  end
  local was, now
  update_column(session, d, sc, def, cid, function(r)
    local had = r[9] ~= NULL and r[9] or nil
    was = d.catalog:default_collation(sc, col.type, had)
    now = d.catalog:default_collation(sc, s.type, s.collate)
    r[5] = s.type
    r[12] = d.catalog:type_owner(s.type) or NULL
    r[9] = s.collate or NULL -- none written: the new type's (GetColumnDefCollation)
    return r
  end)
  follow_collation(session, d, sc, def, cid, was, now)
  local ndef = assert(d.catalog:def(sc, def.name))
  local ncol = ndef.columns[cid]
  local conv = distinct.assign(session, ncol, t)
  if conv and st then
    for i, row in ipairs(st.rows) do
      if not f then
        vals[i] = row[cid]
      end
      vals[i] = conv(vals[i])
    end
  end
  if col.generated then
    planner.generated(session, ndef)
  end
  if ncol.default_sql then
    -- tablecmds.c: "default for column ... cannot be cast automatically"
    local cx = planner.context(session, nil, null_param)
    cx.home = planner.home_of(session, ndef)
    local e = parser.parse("SELECT " .. ncol.default_sql)[1].columns[1].expr
    e.assigned = true
    local v = planner.compile(e, cx)
    local by = distinct.any(session) and distinct.assign(session, ncol, overload.type_of(e, cx))
      or nil
    local value = distinct.put(by, v.f({}))
    local ok = pcall(require("flatql.executor").store_value, ndef, cid, value)
    if not ok then
      E.raise(
        "ERROR",
        'default for column "%s" cannot be cast automatically to type %s',
        col.name,
        s.type
      )
    end
  end
  if st and not def.foreign then
    require("flatql.syswrite").rebuild(session, schema, def.name, cid, (f or conv) and function(nst)
      for i, row in ipairs(nst.rows) do
        row[cid] = vals[i]
      end
    end or nil)
  end
  return 0
end

-- OPTIONS (...) and ALTER [COLUMN] c OPTIONS (...) of a foreign table (SQL/MED).
local function options(session, s)
  local _, def, _, d, sc = target(session, s)
  if not def.foreign then
    E.raise("ERROR", '"%s" is not a foreign table', def.name) -- tablecmds.c:21128
  end
  require("flatql.med").alter_options(session, d, sc, def, s)
  return 0
end

-- ADD PERIOD FOR SYSTEM_TIME (s, e) with its two ADD COLUMN (11.27): the rows there are current
-- from now on.
local function add_system_period(session, s, def, d, sc)
  if def.sysperiod then
    E.raise("ERROR", 'table "%s" has more than one SYSTEM_TIME period', def.name)
  elseif def.by_name.system_time then
    E.raise("ERROR", 'the period "SYSTEM_TIME" has the name of a column')
  elseif #(s.adds or {}) ~= 2 then
    E.raise("ERROR", "ADD PERIOD FOR SYSTEM_TIME needs an ADD COLUMN of its start and of its end")
  end
  local cols = { s.adds[1].def, s.adds[2].def }
  sysversion.check({ name = def.name, columns = cols, periods = { s.period } })
  local values = sysversion.values(session, cols)
  for _, a in ipairs(s.adds) do
    a = setmetatable({ schema = s.schema, table = s.table, values = values }, { __index = a })
    add_column(session, a)
  end
  local row = catalog.period_row(sc, def.name, s.period)
  session.journal:push(d.catalog:insert_rows({ { "periods", row } }))
  sysversion.check_table(assert(d.catalog:def(sc, def.name)))
  return 0
end

-- DROP PERIOD FOR SYSTEM_TIME (11.28): its two columns go with it.
local function drop_system_period(session, s, def, d)
  local per = def.sysperiod
  if per.mark then
    E.raise("ERROR", "cannot drop the period SYSTEM_TIME of system-versioned table %s", def.name)
  end
  session.journal:push(d.catalog:remove_rows(function(t, row)
    return not (t == "periods" and row == per.row)
  end))
  for _, cid in ipairs({ per.from, per.to }) do
    drop_column(session, {
      schema = s.schema,
      table = s.table,
      column = def.columns[cid].name,
      cascade = s.cascade,
      after = "drop period",
    })
  end
  return 0
end

-- ADD SYSTEM VERSIONING (11.29): the hidden column, false in every row.
local function add_versioning(session, s)
  local schema, def, st, d, sc = target(session, s)
  if not def.sysperiod then
    E.raise("ERROR", "SYSTEM VERSIONING needs a PERIOD FOR SYSTEM_TIME")
  elseif def.sysperiod.mark then
    E.raise("ERROR", 'table "%s" is system-versioned already', def.name)
  end
  local c = sysversion.mark_column()
  local row = { sc, def.name, #def.columns, c.name, c.type, c.notnull, NULL, 0, NULL, false }
  for i = #row + 1, 16 do
    row[i] = NULL
  end
  session.journal:push(d.catalog:insert_rows({ { "columns", row } }))
  local ndef = assert(d.catalog:def(sc, def.name))
  if st then
    local map = identity(def)
    map[#def.columns + 1] = false
    local op = { op = "add", name = c.name, col = ndef.columns[#def.columns + 1] }
    local nst = storage.altered(st, ndef, map, false, op)
    nst.history = {}
    storage.write_missing(nst, #ndef.columns)
    session.journal:push(session.dbs:replace_store(schema, def.name, nst))
  end
  return 0
end

-- DROP SYSTEM VERSIONING (11.30): the old versions go, and the hidden column.
local function drop_versioning(session, s)
  local _, def = target(session, s)
  if not (def.sysperiod and def.sysperiod.mark) then
    E.raise("ERROR", 'table "%s" is not system-versioned', def.name)
  end
  return drop_column(session, {
    action = "drop_versioning",
    schema = s.schema,
    table = s.table,
    column = sysversion.MARK,
    cascade = s.cascade,
    after = "drop system versioning",
  })
end

-- ADD PERIOD FOR p (s, e) (the standard's 11.27): each row's period must start before it ends.
local function add_period(session, s)
  local _, def, st, d, sc = target(session, s)
  if s.period.system then
    return add_system_period(session, s, def, d, sc)
  end
  local period = require("flatql.period")
  local before = false
  for _, per in pairs(def.periods or {}) do
    before = before or not per.system
  end
  period.check(def, s.period, before)
  local row = catalog.period_row(sc, def.name, s.period)
  session.journal:push(d.catalog:insert_rows({ { "periods", row } }))
  local ndef = assert(d.catalog:def(sc, def.name))
  local per = ndef.periods[lower(s.period.name)]
  for _, c in ipairs(ndef.checks) do
    for _, r in ipairs(c.period == per and st and st.rows or {}) do
      if T.compare(r[per.from], r[per.to]) >= 0 then
        constraint.fail({ def = ndef, item = c }, "CHECK constraint failed: %s", c.sql)
      end
    end
  end
  return 0
end

-- DROP PERIOD FOR p [RESTRICT | CASCADE] (11.28): not while a key, a foreign key or a text (a
-- view, a CHECK...) names it; CASCADE drops them too.
local function drop_period(session, s)
  local schema, def, _, d, sc = target(session, s)
  local ln = lower(s.name)
  local per = def.periods and def.periods[ln]
  if not per then
    E.raise("ERROR", "no such period: %s", s.name)
  elseif per.system then
    return drop_system_period(session, s, def, d)
  end
  local function need_cascade()
    if not s.cascade then
      E.raise(
        "ERROR",
        "cannot drop period %s of table %s because other objects depend on it",
        per.name,
        def.name
      )
    end
  end
  local function drop(t, name)
    M.run(session, {
      kind = "alter_table",
      action = "drop_constraint",
      schema = schema,
      table = t,
      name = name,
      cascade = true,
    })
  end
  for _, c in ipairs(catalog.constraints_of(def)) do
    local own = c.index and c.index.period_name or c.fk and c.fk.period
    if own and lower(own) == ln then
      need_cascade()
      drop(def.name, c.name) -- (a key's foreign keys go with it)
    end
  end
  session.journal:push(d.catalog:remove_rows(function(t, row)
    return not (t == "periods" and row == per.row)
  end))
  local ndef = assert(d.catalog:def(sc, def.name))
  M.check_texts(session, d, sc, ndef, "drop period", s.cascade and schema or nil)
  return 0
end

-- ALTER [COLUMN] c ADD SCOPE s | DROP SCOPE (reference.lua).
local function column_scope(session, s, run)
  local schema, def, _, d, sc = target(session, s)
  return require("flatql.reference").alter_scope(session, s, schema, def, d, sc, run)
end

-- The actions after which nothing may be left that used what they drop, by the words of the error.
local DROPS = {
  drop_column = "drop column",
  drop_period = "drop period",
  drop_versioning = "drop system versioning",
}

local ACTIONS = {
  add_scope = column_scope,
  drop_scope = column_scope,
  add_period = add_period,
  add_versioning = add_versioning,
  drop_versioning = drop_versioning,
  drop_period = drop_period,
  options = options,
  column_options = options,
  rename_table = rename_table,
  rename_column = rename_column,
  add_column = add_column,
  drop_column = drop_column,
  add_check = add_check,
  alter_constraint = alter_constraint,
  add_key = add_key,
  add_foreign_key = add_foreign_key,
  drop_constraint = drop_constraint,
  set_not_null = not_null,
  drop_not_null = not_null,
  add_identity = identity_column,
  set_identity = identity_column,
  drop_identity = identity_column,
  set_default = column_default,
  drop_default = column_default,
  set_type = set_type,
  drop_expression = drop_expression,
}

M.plain_default = plain_default

---Run an ALTER TABLE statement; returns its changes (0).
---@param session table
---@param s table the alter_table statement
---@param run fun(s: table)? runs a statement of CASCADE
---@return integer
function M.run(session, s, run)
  if s.matview and s.if_exists then
    local ok = pcall(session.dbs.find, session.dbs, s.schema, s.table)
    if not ok then
      require("flatql.declare").notify(
        session,
        "notice",
        'relation "%s" does not exist, skipping',
        s.table
      )
      return 0
    end
  end
  if s.foreign then
    -- ALTER FOREIGN TABLE [IF EXISTS] t: a foreign table's (PG's texts).
    local dbs = session.dbs
    local ok, _, def = pcall(dbs.find, dbs, s.schema, s.table)
    if not ok and s.if_exists then
      require("flatql.declare").notify(
        session,
        "notice",
        'relation "%s" does not exist, skipping',
        s.table
      )
      return 0
    elseif ok and not def.foreign then
      E.raise("ERROR", '"%s" is not a foreign table', def.name)
    end
  end
  local fn = ACTIONS[s.action]
  if not fn then
    local what = s.action:upper():gsub("_", " ")
    E.raise("UNSUPPORTED", "ALTER TABLE ... %s is not supported", what)
  end
  local after = DROPS[s.action]
  if not after then
    return fn(session, s, run)
  end
  -- The routines that use what goes, and by a view what triggers do (9075-2 11.23 SR 7, 11.28
  -- SR 6, 11.30): the text of an error here is as check_texts has it.
  local callers = require("flatql.callers")
  local names = callers.names_over(session, s.column or s.name, s.table)
  local broken = callers.watch(session, callers.BODIES, names)
  local of_sequences = require("flatql.sequence").watch_owned(session, s)
  local n = fn(session, s, run)
  local function refuse(x, err)
    local what = WHAT[x.kind] or x.row[3]
    E.raise("ERROR", "error in %s %s after %s: %s", what, x.row[2], after, message(err))
  end
  callers.follow(session, broken, s.cascade, refuse, function(st)
    require("flatql.executor").cascade(session, st)
  end)
  of_sequences(s.cascade, function()
    local what = "cannot drop column %s of table %s because other objects depend on it"
    E.raise("ERROR", what, s.column, s.table)
  end)
  return n
end

return M
