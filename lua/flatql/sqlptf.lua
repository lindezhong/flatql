-- Polymorphic table functions made in SQL (the standard's B200 to B209; SQL:2016 11.60):
--
--   CREATE FUNCTION f (t TABLE ..., d DESCRIPTOR, n integer)
--     RETURNS TABLE | RETURNS TABLE (columns) | RETURNS ONLY PASS THROUGH
--     PRIVATE DATA (k integer DEFAULT 0)
--     DESCRIBE WITH PROCEDURE p1 START WITH PROCEDURE p2
--     FULFILL WITH PROCEDURE p3 FINISH WITH PROCEDURE p4
--
-- To ptf.lua, which plans a call and splits the tables, it is what an extension's table function is
-- (of): columns runs DESCRIBE, once when the query is planned; rows START, FULFILL and FINISH, for
-- each virtual processor. Tables and descriptors go to these procedures as the names of descriptor
-- areas and of a cursor, found by PTF name while the procedure runs (descriptor.lua ptf_area,
-- cursor.lua over).
--
-- The parameters of a component procedure are flatql's own, not compared with the text of the
-- standard, in this order (parameters):
--
--   each item of PRIVATE DATA, INOUT
--   each parameter of the function: a value; a descriptor's area; a table's areas for a row, for
--     what it is partitioned by and for what it is ordered by, and in FULFILL its cursor (START and
--     FINISH: no table)
--   DESCRIBE: the area for the function's columns; FULFILL: the area for its rows (PIPE ROW)
--   the status, INOUT char(5): '00000', or what it is set to
--
-- A row of a table that is passed through has one more item in FULFILL, a mark: its number in the
-- partition. The area for the function's rows has one for each such table, after its own columns.
--
-- They run within a query, so they read and write nothing (reads_only).
local E = require("flatql.error")
local T = require("flatql.types")
local routine = require("flatql.routine")

local NULL = T.NULL
local M = {}

local COMPONENTS = { "describe", "start", "fulfill", "finish" }

-- How deep functions may call themselves by the queries of their procedures: each level is many
-- calls of Lua, and of C (Lua 5.1 has room for 200).
M.MAX_DEPTH = 16

local WRITES = {
  insert = true,
  update = true,
  delete = true,
  merge = true,
  truncate = true,
  savepoint = true,
  release = true,
  rollback_to = true,
}

---Refuse a statement that writes, in a component procedure or what it calls.
---@param kind string
function M.reads_only(kind)
  if WRITES[kind] or routine.SCHEMA_STATEMENTS[kind] then
    local what = kind:gsub("_", " "):upper()
    E.raise_state(
      "ERROR",
      "2F002", -- SQL routine exception: modifying SQL-data not permitted
      "%s cannot be used in a component procedure of a table function",
      what
    )
  end
end

-- The parameters of a component procedure (c) of s: { mode ("in" | "inout"), what }...
local function parameters(s, c)
  local out = {}
  local function add(mode, what, ...)
    out[#out + 1] = { mode = mode, what = what:format(...) }
  end
  for _, p in ipairs(s.ptf.private or {}) do
    add("inout", "private data %s", p.name)
  end
  for _, p in ipairs(s.params) do
    if p.descriptor then
      add("in", "the area of the descriptor %s", p.name)
    elseif not p.table then
      add("in", "%s", p.name)
    elseif c == "describe" or c == "fulfill" then
      add("in", "the area of a row of %s", p.name)
      add("in", "the area of the partitioning of %s", p.name)
      add("in", "the area of the ordering of %s", p.name)
      if c == "fulfill" then
        add("in", "the cursor of %s", p.name)
      end
    end
  end
  if c == "describe" then
    add("in", "the area of the function's columns")
  elseif c == "fulfill" then
    add("in", "the area of the function's rows")
  end
  add("inout", "the status")
  return out
end

---The procedure of a component x (parseptf.lua), routine.lua's find's: the one of the function's
---database.
---@param session table
---@param x table
---@param schema string? the function's database; nil or temp: found as any
---@return table
function M.component(session, x, schema)
  if not x.schema and schema and schema ~= "temp" then
    x = setmetatable({ schema = schema }, { __index = x })
  end
  local r, shown = routine.designated(session, x, "procedure")
  if not r then
    E.raise("ERROR", "procedure %s does not exist", shown)
  end
  return r --[[@as table]]
end

-- A component procedure has the parameters it is given.
local function check_component(session, s, c, schema)
  local r = M.component(session, s.ptf[c], schema)
  if schema ~= "temp" and r.d ~= (session.dbs:unit_of(schema)) then -- (as a call: sqlpath.lua)
    local shown = "function %s cannot reference objects in database %s"
    E.raise("ERROR", shown, s.name, r.schema)
  end
  local def = routine.definition(r.row, r.schema)
  local want = parameters(s, c)
  local function bad(message, ...)
    local text = message:format(...)
    E.raise("ERROR", "%s cannot %s %s: %s", def.name, c:upper(), s.name, text)
  end
  if #def.params ~= #want then
    local list = {}
    for i, p in ipairs(want) do
      list[i] = p.what
    end
    local has = "it has %d parameters, not %d (%s)"
    bad(has, #def.params, #want, table.concat(list, ", "))
  end
  for i, p in ipairs(want) do
    local mode = def.params[i].mode or "in"
    if mode ~= p.mode then
      bad("its parameter %d (%s) is %s, not %s", i, p.what, mode:upper(), p.mode:upper())
    end
  end
  for _, st in ipairs(routine.statements(def)) do
    if WRITES[st.kind] or routine.SCHEMA_STATEMENTS[st.kind] then
      bad("%s is in it, and a query writes nothing", (st.kind:gsub("_", " "):upper()))
    end
  end
end

---CREATE OR REPLACE PROCEDURE: the polymorphic table functions a procedure is a component of can
---still use it.
---@param session table
---@param r table the procedure, as routine.lua's find's
function M.replaced(session, r)
  if r.row[3] ~= "procedure" then
    return
  end
  for _, x in ipairs(require("flatql.callers").of(session, r.row)) do
    local s = x.kind == "routine" and require("flatql.parser").parse(x.text)[1] or {}
    for _, c in ipairs(s.ptf and COMPONENTS or {}) do
      if s.ptf[c] and M.component(session, s.ptf[c], x.schema).row == r.row then
        check_component(session, s, c, x.schema)
      end
    end
  end
end

---Check a CREATE FUNCTION before it is one: of a polymorphic table function (s.ptf), and that no
---other routine has the name of one, which a call would not tell apart.
---@param session table
---@param s table
---@param schema string
function M.check(session, s, schema)
  for _, r in ipairs(routine.of_name(session, schema, s.name)) do
    local other = routine.definition(r.row, r.schema)
    if (s.ptf or other.ptf) and not (s.ptf and other.ptf and s.or_replace) then
      E.raise(
        "ERROR",
        "%s %s already exists: a polymorphic table function shares its name with no routine",
        other.routine,
        s.name
      )
    end
  end
  if not s.ptf then
    return
  elseif s.null_call == false then
    E.raise("ERROR", "a polymorphic table function cannot be RETURNS NULL ON NULL INPUT")
  end
  local rowwise, passes = false, false
  for _, p in ipairs(s.params) do
    if p.table and p.semantics == "row" then
      if rowwise then
        E.raise("ERROR", "one table of a function may have row semantics")
      end
      rowwise = true
    end
    passes = passes or p.pass_through
  end
  if s.returns_generic == "pass through" and not passes then
    E.raise("ERROR", "a function that RETURNS ONLY PASS THROUGH has a table that is passed through")
  end
  local known = require("flatql.domain").known
  for _, p in ipairs(s.ptf.private or {}) do
    if T.row_type(p.type) then
      E.raise("UNSUPPORTED", 'private data "%s" of a row type is not supported', p.name)
    end
    known(session, p.type)
  end
  for _, c in ipairs(s.returns_table) do
    known(session, c.type)
  end
  for _, c in ipairs(COMPONENTS) do
    if s.ptf[c] then
      check_component(session, s, c, schema)
    end
  end
end

-- What a component procedure finds its areas and cursors by, while fn runs: nothing of the query
-- around it. An error may be caught by who plans a query to try it (alter.lua): all is put back.
local function isolated(session, areas, cursors, fn)
  local depth = (session.in_ptf or 0) + 1
  if depth > M.MAX_DEPTH then
    E.raise("ERROR", "stack depth limit exceeded")
  end
  local ctes, trigger, renaming, typing =
    session.ctes, session.trigger, session.renaming, session.typing
  local scope, bodies, runs, diagnostics =
    session.routine_body, session.body_cursors, session.runs, session.diagnostics
  local frames, savepoints = routine.frames(session), session.savepoints
  local nf, ns = #frames, #savepoints
  session.ctes, session.trigger, session.renaming, session.typing = nil, nil, nil, nil
  session.routine_body, session.runs, session.in_ptf = nil, {}, depth
  session.body_cursors = { list = cursors, descriptors = areas, up = bodies }
  local ok, err = pcall(fn)
  session.ctes, session.trigger, session.renaming, session.typing = ctes, trigger, renaming, typing
  session.routine_body, session.body_cursors, session.runs = scope, bodies, runs
  session.diagnostics, session.in_ptf = diagnostics, depth > 1 and depth - 1 or nil
  for k = #frames, nf + 1, -1 do
    frames[k] = nil
  end
  for k = #savepoints, ns + 1, -1 do
    savepoints[k] = nil
  end
  if not ok then
    error(err, 0)
  end
end

local function literal(v)
  return { kind = "literal", value = v == nil and NULL or v }
end

-- A component procedure run with its arguments between the private data, which it may change, and
-- the status.
local function call(session, s, c, r, private, args)
  local list = {}
  for i = 1, #private do
    list[i] = literal(private[i])
  end
  for _, v in ipairs(args) do
    list[#list + 1] = literal(v)
  end
  list[#list + 1] = literal("00000")
  local st = { kind = "call", syntax = "CALL", name = r.row[2], args = list, designated = r }
  local row = require("flatql.trigger").exec(session, st).rows[1]
  for i = 1, #private do
    private[i] = row[i]
  end
  local status = row[#private + 1]
  if type(status) ~= "string" or not status:find("^[%dA-Z][%dA-Z][%dA-Z][%dA-Z][%dA-Z]$") then
    local shown = tostring(status == NULL and "NULL" or status)
    E.raise("ERROR", "%s: %s gave the status %s", s.name, r.row[2], shown)
  end
  local class = status:sub(1, 2)
  if class ~= "00" and class ~= "01" and class ~= "02" then
    local shown = "%s: %s procedure %s gave the status %s"
    E.raise_state("ERROR", status, shown, s.name, c:upper(), r.row[2], status)
  end
end

-- The areas of a table argument t (ptf.lua described) for its parameter's number k: into areas, and
-- their names into args. marked: a row has a mark.
local function table_areas(session, areas, args, k, t, marked)
  local area = require("flatql.descriptor").ptf_area
  local x = t.input
  local cols, partition, order = {}, {}, {}
  for i, n in ipairs(x.names) do
    cols[i] = { name = n, m = x.plan.cols[i] }
  end
  for i, cid in ipairs(x.partition) do
    partition[i] = cols[cid]
  end
  for i, o in ipairs(x.order) do
    local c = cols[o.cid]
    order[i] = { name = c.name, m = c.m }
    order[i].direction, order[i].nulls = o.desc and -1 or 1, o.nulls_first and 1 or -1
  end
  if marked then
    cols[#cols + 1] = { name = "mark", type = "bigint" }
  end
  local n = #args
  for i, what in ipairs({ { "row", cols }, { "partition", partition }, { "order", order } }) do
    local name = what[1] .. "_" .. k
    areas["ptf=" .. name] = area(session, what[2])
    args[n + i] = name
  end
  return areas["ptf=" .. args[n + 1]], cols
end

-- The area of a descriptor, its name into args; NULL for one that is NULL.
local function descriptor_area(session, areas, args, k, list)
  if list == NULL then
    args[#args + 1] = NULL
    return
  end
  local name = "descriptor_" .. k
  areas["ptf=" .. name] = require("flatql.descriptor").ptf_area(session, list)
  args[#args + 1] = name
end

-- The columns DESCRIBE put into its area.
local function columns_of(s, area)
  local out = {}
  for i, c in ipairs(require("flatql.descriptor").columns_of(area)) do
    local name = c.x.NAME
    if not name or name == "" then
      E.raise("ERROR", "%s: DESCRIBE gave column %d no name", s.name, i)
    end
    out[i] = { name = name, type = c.type }
  end
  return out
end

-- The area for the function's rows, and the list the rows it pipes go into: { rows, given }, given
-- the partitions' rows by parameter.
local function output(session, s, own, home)
  local descriptor = require("flatql.descriptor")
  local cols, passes = {}, {}
  for i, c in ipairs(own) do
    cols[i] = { name = c.name, type = c.type }
  end
  for k, p in ipairs(s.params) do
    if p.pass_through then
      passes[#passes + 1] = { k = k, name = p.name }
      cols[#cols + 1] = { name = p.name, type = "bigint" }
    end
  end
  local area = descriptor.ptf_area(session, cols, home)
  local to = {}
  local function value(x)
    return ((x.INDICATOR or 0) < 0 or x.DATA == nil) and NULL or x.DATA
  end
  function area.pipe()
    if not to.open then
      E.raise("ERROR", "PIPE ROW is for the procedure of FULFILL")
    end
    local list, row = descriptor.columns_of(area), {}
    if #list ~= #cols then
      E.raise("ERROR", "PIPE ROW: the area has %d columns, not %d", #list, #cols)
    end
    for i = 1, #own do
      row[i] = value(list[i].x)
    end
    for j, p in ipairs(passes) do
      local v = value(list[#own + j].x)
      row[p.name] = v ~= NULL and to.given[p.k][v] or nil
      if v ~= NULL and not row[p.name] then
        E.raise("ERROR", "PIPE ROW: %s is no mark of a row of %s", tostring(v), p.name)
      end
    end
    to.rows[#to.rows + 1] = row
  end
  return area, to
end

---The polymorphic table function of the database that a FROM item calls, as a table function of the
---realm is to ptf.lua; nil when it calls none.
---@param session table
---@param f table the FROM item
---@return table?
function M.of(session, f)
  if not f.schema and session.realm:table_function(f.name) then
    return nil
  end
  local r0 = routine.find(session, f.name, f.home, f.schema)
  local s = r0 and routine.definition(r0.row, r0.schema)
  if not s or not s.ptf then
    return nil
  end
  ---@cast r0 table
  local planner = require("flatql.planner")
  local schema = r0.schema
  local home = schema ~= "temp" and schema or nil
  local procedures = {}
  for _, c in ipairs(COMPONENTS) do
    if s.ptf[c] then
      check_component(session, s, c, schema) -- (one that was replaced since)
      procedures[c] = M.component(session, s.ptf[c], schema)
    end
  end
  local d = { name = s.name, parameters = {}, params = {}, trusted = true }
  for k, p in ipairs(s.params) do
    d.parameters[k] = {
      name = p.name,
      table = p.table,
      semantics = p.semantics,
      empty = p.empty,
      pass_through = p.pass_through,
      descriptor = p.descriptor,
    }
    if p.pass_through then
      d.passes = d.passes or {}
      table.insert(d.passes, p.name)
    end
  end

  local function cast(e, p)
    return { kind = "cast", expr = e, type = p.type, assign = true, home = home }
  end

  -- An argument as it is planned: its parameter's default, a value of its parameter's type.
  function d.made(k, a)
    local p = s.params[k]
    a = a or p.default
    if a and not p.table and not p.descriptor then
      if a.kind ~= "table_arg" and a.kind ~= "descriptor" then
        a = cast(a, p)
      end
    end
    return a
  end

  local private, own = {}, nil
  function d.columns(_, args)
    for i, p in ipairs(s.ptf.private or {}) do
      local cx = planner.context(session, nil, function()
        return NULL
      end)
      private[i] = planner.compile(cast(p.default or literal(NULL), p), cx).f(nil)
    end
    own = {}
    for i, c in ipairs(s.returns_table) do
      own[i] = { name = c.name, type = c.type }
    end
    if not procedures.describe then
      return own
    end
    local areas, list = {}, {}
    for k, p in ipairs(s.params) do
      if p.table then
        table_areas(session, areas, list, k, args[k])
      elseif p.descriptor then
        descriptor_area(session, areas, list, k, args[k])
      else
        list[#list + 1] = args[k] == nil and NULL or args[k] -- (NULL: no constant)
      end
    end
    local described = s.returns_generic == "described"
    if described then
      areas["ptf=result"] = require("flatql.descriptor").ptf_area(session, {})
    end
    list[#list + 1] = described and "result" or NULL
    isolated(session, areas, {}, function()
      call(session, s, "describe", procedures.describe, private, list)
    end)
    if described then
      own = columns_of(s, areas["ptf=result"])
    end
    return own
  end

  -- What a processor runs with: the areas, kept for the next one unless the procedures changed one
  -- (a function that is called again while it runs has its own).
  local spare
  local function prepared(args)
    local descriptor = require("flatql.descriptor")
    local x = spare
    spare = nil
    if x then
      for _, area in pairs(x.areas) do
        if not area.whole then
          x = nil
          break
        end
      end
    end
    if x then
      for _, area in pairs(x.areas) do
        descriptor.emptied(area)
      end
      return x
    end
    x = { areas = {}, fulfill = {}, others = {}, tables = {} }
    for k, p in ipairs(s.params) do
      local list = x.fulfill
      if p.table then
        local area, cols = table_areas(session, x.areas, list, k, args[k], p.pass_through)
        area.source = area
        local names, last = {}, {}
        for i, c in ipairs(cols) do
          names[i], last[i] = c.name, c.m or { type = c.type }
        end
        x.tables[k] = { area = area, names = names, last = last }
        list[#list + 1] = "cursor_" .. k
      elseif p.descriptor then
        descriptor_area(session, x.areas, list, k, args[k])
        x.others[#x.others + 1] = list[#list]
      else
        list[#list + 1], x.others[#x.others + 1] = NULL, NULL
        x.values = x.values or {}
        table.insert(x.values, { k, #list, #x.others })
      end
    end
    x.areas["ptf=output"], x.to = output(session, s, own, home)
    x.fulfill[#x.fulfill + 1] = "output"
    return x
  end

  function d.rows(_, args)
    local x = prepared(args)
    local cursors, given, now = {}, {}, {}
    for i, v in ipairs(private) do
      now[i] = v
    end
    for _, v in ipairs(x.values or {}) do
      x.fulfill[v[2]], x.others[v[3]] = args[v[1]], args[v[1]]
    end
    for k, t in pairs(x.tables) do
      local rows = args[k].rows
      if s.params[k].pass_through then
        for i, row in ipairs(rows) do
          row[#t.names] = i
        end
      end
      given[k] = rows
      local over = require("flatql.cursor").over
      local key, c = over(session, "cursor_" .. k, t.names, t.last, rows, t.area)
      cursors[key] = c
    end
    x.to.rows, x.to.given = {}, given
    isolated(session, x.areas, cursors, function()
      if procedures.start then
        call(session, s, "start", procedures.start, now, x.others)
      end
      x.to.open = true
      call(session, s, "fulfill", procedures.fulfill, now, x.fulfill)
      x.to.open = false
      if procedures.finish then
        call(session, s, "finish", procedures.finish, now, x.others)
      end
    end)
    spare = x
    return x.to.rows
  end
  return d
end

return M
