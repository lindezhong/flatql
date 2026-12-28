-- SQL-invoked routines (the standard's T321; PostgreSQL's functioncmds.c and functions.c):
-- CREATE FUNCTION, DROP FUNCTION, and a call of one in an expression. A routine is a row of
-- flatql.routines, its CREATE text what it is. A function's body is compiled once per
-- catalog generation (recursion finds it being compiled), with a context of its own: no
-- table of the caller's, its parameters by name ($n too) after the columns of its
-- queries. A call converts its arguments and its result as CAST does, and keeps the
-- values in a frame on session.routine_frames, which the body's parameters read.
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local cursor = require("flatql.cursor")
local diagnostics = require("flatql.diagnostics")
local distinct = require("flatql.distinct")
local overload = require("flatql.overload")
local sqlpath = require("flatql.sqlpath")

local NULL = T.NULL
local lower = catalog.lower
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")

local M = {}

-- How deep calls may go (PostgreSQL's max_stack_depth gives "stack depth limit exceeded").
M.MAX_DEPTH = 1000

-- Names a routine may not take: the built-in functions the planner knows by name.
local SPECIAL = { iif = true, ["if"] = true, grouping = true, merge_action = true }

---What a routine's body reads and assigns to by name: its parameters, then the variables a
---procedure's declares (parsepsm.lua), whose mode is "variable".
---@param s table its statement
---@return table[]
function M.locals(s)
  if not s.locals then
    s.locals = { unpack(s.params) }
    for _, st in ipairs(s.body) do
      for _, v in ipairs(st.kind == "declare_variable" and st.vars or {}) do
        s.locals[#s.locals + 1] = v
      end
    end
  end
  return s.locals
end

---The statements of a routine's body in the order they are written, those of an IF or a WHILE
---after its condition ({ kind = "condition", expr }) instead of it (parsepsm.lua).
---@param s table its statement
---@return table[]
function M.statements(s)
  if not s.flat then
    s.flat = {}
    local function walk(body)
      for _, st in ipairs(body or {}) do
        if st.kind == "if" then
          for _, c in ipairs(st.cases) do
            s.flat[#s.flat + 1] = c.cond
            walk(c.body)
          end
          walk(st.otherwise)
        elseif st.kind == "while" then
          s.flat[#s.flat + 1] = st.cond
          walk(st.body)
        else
          s.flat[#s.flat + 1] = st
        end
      end
    end
    walk(s.body)
  end
  return s.flat
end

-- A routine's statement, parsed once per row and database name. Its body (and parameters'
-- defaults) names the tables and routines of its database, as a view's query does (schema:
-- the name it is found by); a temp one's, of the current database.
local parsed = setmetatable({}, { __mode = "k" })
local function definition(row, schema)
  local p = parsed[row]
  if not p or p.schema ~= schema then
    p = { s = require("flatql.parser").parse(row[9])[1], schema = schema }
    require("flatql.method").complete(p.s, row)
    if schema ~= "temp" then
      local fix_schema = require("flatql.planner").fix_schema
      fix_schema(p.s.body, schema)
      for _, list in ipairs({ M.locals(p.s), p.s.ptf and p.s.ptf.private }) do
        for _, x in ipairs(list) do
          x.home = schema
          if x.default then
            fix_schema(x.default, schema)
          end
        end
      end
    end
    parsed[row] = p
  end
  return p.s
end

M.definition = definition

-- The routines of a name in a database, but for methods (method.lua): each { schema, d, sc, row }.
local function all_in(session, at, name)
  local ok, d, sc = pcall(session.dbs.unit_of, session.dbs, at)
  local out = {}
  if not ok or not d.catalog then
    return out
  end
  local ln = lower(name)
  for _, row in ipairs(d.catalog.rows.routines) do
    if row[1] == sc and lower(tostring(row[2])) == ln and row[3] ~= "method" then
      out[#out + 1] = { schema = at, d = d, sc = sc, row = row }
    end
  end
  return out
end
M.of_name = all_in

-- The databases a name is looked up in: one (schema), or a path (sqlpath.lua): the one of
-- the names a database's objects keep (home: a view's, a routine's), else the session's.
local function path_of(session, home, schema)
  local dbs = session.dbs
  return schema and { dbs:database(schema) or schema }
    or home and sqlpath.of(dbs, home)
    or sqlpath.current(session)
end

---The first routine of a name: in a database (schema), or along a path (path_of), of any
---parameters. { schema, d, sc, row }, or nil.
---@param session table
---@param name string
---@param home string?
---@param schema string?
---@return table?
function M.find(session, name, home, schema)
  for _, at in ipairs(path_of(session, home, schema)) do
    local r = all_in(session, at, name)[1]
    if r then
      return r
    end
  end
  return nil
end

local signatures = setmetatable({}, { __mode = "k" })
-- A routine's parameters' types (overload.lua signature).
local function signature(session, r)
  local sig = signatures[r.row]
  if not sig then
    sig = overload.signature(session, r, definition(r.row, r.schema).params)
    signatures[r.row] = sig
  end
  return sig
end

M.types_of = signature

---The routines a call may be of (9075-2 10.4 SR 9, 10): those of its name along the path that
---its arguments fit in number, each { r, params, types, at }; one whose types an earlier
---one has is hidden by it. Second, all of its name and kind.
---@param session table
---@param e table { name, schema?, args, arg_names? }
---@param home string?
---@param kind string function or procedure
---@return table[] fitting
---@return table[] all
function M.fitting(session, e, home, kind)
  local all, others = {}, {}
  for _, at in ipairs(path_of(session, home, e.schema)) do
    for _, r in ipairs(all_in(session, at, e.name)) do
      local list = r.row[3] == kind and all or others
      list[#list + 1] = r
    end
  end
  local out, seen = {}, {}
  if #all == 0 then
    return out, others
  end
  for _, r in ipairs(all) do
    local params = definition(r.row, r.schema).params
    local at = overload.places(params, e)
    if at then
      local c = { r = r, params = params, at = at }
      if #all > 1 then
        c.types = signature(session, r)
        local key = table.concat(c.types, "\0")
        if not seen[key] then
          out[#out + 1] = c
        end
        seen[key] = true
      else
        out[1] = c
      end
    end
  end
  return out, all
end

---Whether a name is a built-in function's, which a routine may not have.
---@param session table
---@param name string
---@return boolean
function M.reserved(session, name)
  local ln = lower(name)
  return SPECIAL[ln]
    or session.realm:has_function(ln)
    or require("flatql.window").BUILTIN[ln] ~= nil
end

---Whether a database has a routine of a name and parameters' types (designators).
---@param session table
---@param schema string
---@param name string
---@param types string[]
---@return boolean
function M.has(session, schema, name, types)
  for _, r in ipairs(all_in(session, schema, name)) do
    if table.concat(signature(session, r), "\0") == table.concat(types, "\0") then
      return true
    end
  end
  return false
end

-- A distinct type's value goes to a parameter of its type only, and only such a value does
-- (9075-2 9.7: its precedence list has it alone), also where one routine fits.
local function strict(session, r, e, params, types)
  local sig, at = signature(session, r), assert(overload.places(params, e))
  for k in ipairs(e.args or {}) do
    local to = params[at[k]].mode ~= "out" and sig[at[k]] or nil
    local any = overload.distinct_in(types[k]) or overload.distinct_in(to)
    if any and types[k] and to and not overload.precedence(types[k], to) then
      return false
    end
  end
  return true
end

---The routine a call is of, or nil when none has its name; the call to compile: with several
---that fit, its arguments are compiled to tell their types (overload.lua). An argument's
---number that fits none is refused as the only one's call would be.
---@param cx table
---@param e table
---@param home string?
---@param kind string
---@param compile function the planner's
---@return table? r
---@return table e
function M.choose(cx, e, home, kind, compile)
  local session = cx.session
  local list, all = M.fitting(session, e, home, kind)
  local r = #list == 1 and list[1].r or #all == 1 and all[1] or nil
  if not r and (#all == 0 or all[1].row[3] ~= kind) then
    r = all[1]
    return r, e
  elseif r and not (list[1] and distinct.any(session)) then
    overload.note(e, r)
    return r, e
  end
  local xs, types = {}, {}
  for k, a in ipairs(e.args or {}) do
    xs[k] = { kind = "compiled", x = compile(a, cx) }
    types[k] = overload.type_of(a, cx)
  end
  local found
  if r then
    found = strict(session, r, e, list[1].params, types) and { r = r } or nil
  elseif #list > 0 then
    found = overload.pick(list, types, #xs)
  end
  if not found then
    overload.fail(found, kind, e.name, types, e)
  end
  ---@cast found table
  overload.note(e, found.r)
  M.typing(session, e, found.r)
  return found.r, setmetatable({ args = xs }, { __index = e })
end

---The specific name of a routine (9075-2 11.60 SR 6): the one it was given, or made for it.
---@param row table of flatql.routines
---@return string
function M.specific(row)
  if row[12] ~= nil and row[12] ~= NULL then
    return row[12]
  end
  -- (one made before flatql.routines had the column says it in its text)
  return lower(row[9]):find("specific", 1, true) and definition(row, "temp").specific or row[2]
end

-- params as flatql.routines keeps them: a JSON array.
local function params_json(params)
  local json = require("flatql.codec.json")
  local out = {}
  for i, p in ipairs(params) do
    local f = {}
    if p.name then
      f[#f + 1] = '"name": ' .. json.quote(p.name)
    end
    if p.mode then
      f[#f + 1] = '"mode": ' .. json.quote(p.mode)
    end
    f[#f + 1] = '"type": ' .. json.quote(p.type)
    if p.default_sql then
      f[#f + 1] = '"default": ' .. json.quote(p.default_sql)
    end
    out[i] = "{" .. table.concat(f, ", ") .. "}"
  end
  return "[" .. table.concat(out, ", ") .. "]"
end
M.params_json = params_json

-- What a procedure's body may run (PostgreSQL's BEGIN ATOMIC): writes, queries (their
-- rows dropped), CALL; and GET DIAGNOSTICS and cursors (its own: cursor.lua).
local IN_PROCEDURE = {
  condition = true, -- (an IF's, a WHILE's: M.statements)
  declare_variable = true,
  set_variable = true,
  insert = true,
  update = true,
  delete = true,
  merge = true,
  select = true,
  call = true,
  get_diagnostics = true,
  declare_cursor = true,
  open_cursor = true,
  fetch = true,
  close_cursor = true,
  allocate_cursor = true,
  prepare = true,
  execute = true,
  execute_immediate = true,
  deallocate = true,
  allocate_descriptor = true,
  deallocate_descriptor = true,
  get_descriptor = true,
  set_descriptor = true,
  describe = true,
  copy_descriptor = true,
  pipe_row = true,
  savepoint = true,
  release = true,
  rollback_to = true,
  truncate = true,
}

-- The schema statements it may have (T651; not CREATE and DROP SCHEMA).
local SCHEMA_STATEMENTS = {
  create_table = true,
  alter_table = true,
  drop_table = true,
  create_view = true,
  drop_view = true,
  create_matview = true,
  refresh_matview = true,
  drop_matview = true,
  create_index = true,
  drop_index = true,
  create_trigger = true,
  drop_trigger = true,
  create_sequence = true,
  alter_sequence = true,
  drop_sequence = true,
  create_domain = true,
  alter_domain = true,
  drop_domain = true,
  create_type = true,
  alter_type = true,
  drop_type = true,
  create_collation = true,
  create_charset = true,
  drop_charset = true,
  create_translation = true,
  drop_translation = true,
  create_cast = true,
  drop_cast = true,
  create_ordering = true,
  drop_ordering = true,
  create_transform = true,
  alter_transform = true,
  drop_transform = true,
  drop_collation = true,
  create_xmlschema = true,
  drop_xmlschema = true,
  create_assertion = true,
  drop_assertion = true,
  create_routine = true,
  drop_routine = true,
  comment = true,
}

-- How many OUT and INOUT parameters a procedure has: the values its CALL gives.
local function outputs(params)
  local n = 0
  for _, p in ipairs(params) do
    n = n + (p.mode and 1 or 0)
  end
  return n
end

-- Whether a statement gives rows, as a query does.
local function gives_rows(st)
  local kind = st.kind
  return kind == "select"
    or kind == "fetch" and not st.into and not st.into_descriptor and not st.move
    or kind ~= "call" and st.returning ~= nil
end

-- Whether a statement assigns to the procedure's parameters itself, or is one of a table function's
-- component procedure (PTF name), which gives its result otherwise.
local function assigns(st)
  local x = st.ext or st.name
  if type(x) == "table" and x.scope == "ptf" or st.kind == "copy_descriptor" then
    return true
  end
  return st.kind == "get_diagnostics" or st.kind == "get_descriptor" or st.into ~= nil
end

-- Whether a statement of a body reads the routine's parameters by $n (a routine it creates
-- has its own).
local function reads_params(node, seen)
  if type(node) ~= "table" or seen[node] or node.kind == "create_routine" then
    return false
  end
  seen[node] = true
  if node.kind == "routine_param" then
    return true
  end
  for _, v in pairs(node) do
    if reads_params(v, seen) then
      return true
    end
  end
  return false
end

local function null_param()
  return NULL
end

-- What messages call a statement.
local function assigning(st)
  return st.kind == "set_variable" and "SET" or st.kind:gsub("_", " "):upper()
end

-- The standard's forms of what PostgreSQL has for a session only.
local FORMS = {
  prepare = "use PREPARE name FROM text",
  execute = "use EXECUTE name USING values",
  deallocate = "use DEALLOCATE PREPARE name",
}

-- What a function's body may have: queries and RETURN, the last giving the result. A
-- procedure's last statement gives its OUT and INOUT parameters' values (PostgreSQL's),
-- unless it gives no row and some statement assigned to them.
local function check_body(s)
  local body = s.body
  if s.routine == "procedure" then
    local assigned, locals = false, M.locals(s)
    for _, st in ipairs(M.statements(s)) do
      assigned = assigned or assigns(st)
      local what = st.kind:gsub("_", " "):upper()
      if SCHEMA_STATEMENTS[st.kind] then
        if not st.as_select and reads_params(st, {}) then
          E.raise("ERROR", "%s in a procedure's body cannot use its parameters", what)
        end
      elseif FORMS[st.kind] and (st.statement or st.args or st.all) then
        local form = FORMS[st.kind]
        E.raise("ERROR", "PostgreSQL's %s is not allowed in a procedure's body: %s", what, form)
      elseif not IN_PROCEDURE[st.kind] then
        E.raise("ERROR", "%s is not allowed in a procedure's body", what)
      elseif st.kind == "get_diagnostics" then
        diagnostics.check(st, s.name, locals)
      end
      for _, x in ipairs(st.into or st.kind == "get_descriptor" and st.items or {}) do
        diagnostics.target(s.name, locals, x, assigning(st))
      end
    end
    local last = body[#body]
    if outputs(s.params) > 0 and not (last and (assigned or gives_rows(last))) then
      E.raise(
        "ERROR",
        "a procedure with OUT or INOUT parameters ends with a query (or RETURNING) of their "
          .. "values, or assigns them (SET, GET DIAGNOSTICS)"
      )
    end
    if s.savepoint_level == "new" and s.data_access and s.data_access ~= "MODIFIES SQL DATA" then
      E.raise("ERROR", "NEW SAVEPOINT LEVEL needs MODIFIES SQL DATA")
    end
    if s.null_call == false then
      E.raise("ERROR", "invalid attribute in procedure definition: RETURNS NULL ON NULL INPUT")
    end
    return
  end
  for k, st in ipairs(s.ptf and {} or body) do
    local kind = st.kind
    if st.return_table and not s.returns_table then
      E.raise("ERROR", "RETURN TABLE is for a function that RETURNS TABLE")
    elseif st.return_table and k ~= #body then
      E.raise("ERROR", "RETURN must be the last statement of a function's body")
    elseif kind == "return" and s.returns_table then
      E.raise("ERROR", "a function that returns a table ends with RETURN TABLE (query), or a query")
    elseif kind == "return" then
      if k ~= #body then
        E.raise("ERROR", "RETURN must be the last statement of a function's body")
      end
    elseif kind ~= "select" then
      local what = kind:gsub("_", " "):upper()
      if kind == "insert" or kind == "update" or kind == "delete" or kind == "merge" then
        E.raise("UNSUPPORTED", "%s in a function's body is not supported: use a procedure", what)
      end
      E.raise("ERROR", "%s is not allowed in a function's body", what)
    end
  end
  if #body == 0 and not s.ptf then
    E.raise("ERROR", "a function's body needs a RETURN or a query to give its result")
  end
end

M.SCHEMA_STATEMENTS = SCHEMA_STATEMENTS

local entry_of -- below

---The specific names of a database's routines, but of one (old), and of its methods, in lower case.
---@param d table
---@param sc string
---@param old table?
---@return table<string, boolean>
function M.specific_names(d, sc, old)
  local taken = {}
  for _, row in ipairs(d.catalog.rows.routines) do
    if row[1] == sc and row ~= old then
      taken[lower(M.specific(row))] = true
    end
  end
  require("flatql.method").specific_names(d, sc, taken)
  return taken
end

-- The specific name of a new routine: its own, the one it replaces', its name, or that and a
-- number. A database has one routine of each.
local function specific_name(d, sc, s, old)
  local taken = M.specific_names(d, sc, old)
  if s.specific then
    if taken[lower(s.specific)] then
      E.raise("ERROR", "specific name %s already exists", s.specific)
    end
    return s.specific
  elseif old then
    return M.specific(old)
  end
  local name, n = s.name, 1
  while taken[lower(name)] do
    n = n + 1
    name = s.name .. "_" .. n
  end
  return name
end

-- CREATE [OR REPLACE] METHOD: what it is is its type's specification (method.lua).
local function create_method(session, s, schema)
  local d, sc = session.dbs:unit_of(schema)
  check_body(s)
  local row, old = require("flatql.method").row(session, s)
  if old then
    row[10] = old[10]
    session.journal:push(d.catalog:edit({ "routines" }, function(_, r)
      return r == old and row or nil
    end))
  else
    session.journal:push(d.catalog:insert_rows({ { "routines", row } }))
  end
  entry_of(session, { schema = schema, d = d, sc = sc, row = row })
  if old then
    local new = { schema = schema, d = d, sc = sc, row = row }
    require("flatql.usercast").replaced(session, new)
    require("flatql.ordering").replaced(session, new)
    require("flatql.transform").replaced(session, new)
    require("flatql.translation").replaced(session, new)
  end
  return 0
end

---CREATE [OR REPLACE] FUNCTION (parser create_routine) in schema.
---@param session table
---@param s table
---@param schema string
function M.create(session, s, schema)
  if s.routine == "method" then
    return create_method(session, s, schema)
  end
  local dbs = session.dbs
  local d, sc = dbs:unit_of(schema)
  if M.reserved(session, s.name) then
    E.raise("ERROR", "%s is a built-in function", s.name)
  end
  check_body(s)
  local known = require("flatql.domain").known
  for _, p in ipairs(s.params) do
    if T.row_type(p.type) then -- 9075-2 11.60 SR 12 a)
      E.raise("ERROR", 'parameter "%s" cannot be of a row type', p.name or "")
    end
    if not p.table and not p.descriptor then
      known(session, p.type, nil, schema)
    end
  end
  require("flatql.sqlptf").check(session, s, schema)
  for k = #s.params + 1, #M.locals(s) do
    local v = s.locals[k]
    if T.row_type(v.type) then
      E.raise("UNSUPPORTED", 'variable "%s" of a row type is not supported', v.name)
    end
    known(session, v.type, nil, schema)
  end
  if not s.ptf then
    known(session, s.returns, nil, schema)
  end
  local row = {
    sc,
    s.name,
    s.routine,
    params_json(s.params),
    s.returns or NULL,
    s.deterministic == true,
    s.null_call ~= false,
    s.data_access or (s.routine == "procedure" and "MODIFIES SQL DATA" or "CONTAINS SQL"),
    s.routine_sql,
  }
  local now = catalog.now(session)
  row[10], row[11], row[13] = now, now, NULL
  local new = { schema = schema, d = d, sc = sc, row = row }
  local types = signature(session, new)
  local shown = s.name .. overload.shown(types, #types)
  local old
  for _, r in ipairs(all_in(session, schema, s.name)) do
    local t = signature(session, r)
    if table.concat(t, "\0") == table.concat(types, "\0") then
      old = r.row
    end
  end
  if s.routine == "function" and distinct.taken(session, schema, s.name, types) then
    E.raise("ERROR", "function %s already exists", shown)
  elseif s.routine == "function" and types[1] then
    require("flatql.method").refuse_function(session, s.name, types)
  end
  if old and not s.or_replace then
    local what = old[3] == "function" and "function %s already exists"
      or "procedure %s already exists"
    E.raise("ERROR", what, shown)
  elseif old and old[3] ~= s.routine then
    E.raise("ERROR", "cannot change routine kind: %s is a %s", shown, old[3])
  end
  row[12] = specific_name(d, sc, s, old)
  local callers, trees = not old and require("flatql.callers"), {}
  local before = callers and callers.calls(session, s.name, trees)
  if old then
    row[10] = old[10]
    session.journal:push(d.catalog:edit({ "routines" }, function(_, r)
      return r == old and row or nil
    end))
  else
    session.journal:push(d.catalog:insert_rows({ { "routines", row } }))
  end
  -- Its body compiles (its tables and columns are there), as PostgreSQL's validator; it
  -- may call itself, made above.
  entry_of(session, new)
  if old then
    require("flatql.usercast").replaced(session, new)
    require("flatql.ordering").replaced(session, new)
    require("flatql.transform").replaced(session, new)
    require("flatql.translation").replaced(session, new)
    require("flatql.sqlptf").replaced(session, new)
  end
  if callers and before then
    -- What calls a routine calls the one it was made with (9075-2 10.4: found once).
    local x, was = callers.changed(before, callers.calls(session, s.name, trees))
    if x and was then
      E.raise(
        "ERROR",
        "cannot create %s %s because other objects depend on %s: %s in %s first",
        s.routine,
        shown,
        s.name .. overload.shown(signature(session, was), #signature(session, was)),
        x.component and "give its parameters' types" or "CAST the arguments",
        x.label
      )
    end
  end
  return 0
end

---The routine a <specific routine designator> names (9075-2 10.6): x { schema?, name, types?
---(their texts), specific? (the name is a specific name) } of a kind (function, procedure or
---routine), or a method of a type (of). Without a database: the current one's, then temp's. Nil
---without one, and what it was looked for as.
---@param session table
---@param x table
---@param kind string
---@return table? r
---@return string shown
function M.designated(session, x, kind)
  if x.of then
    return require("flatql.method").designated(session, x)
  end
  local dbs = session.dbs
  local at = x.schema and dbs:need_database(x.schema)
  local list = {}
  for _, a in ipairs(at and { at } or { dbs.current, "temp" }) do
    local _, d, sc = pcall(dbs.unit_of, dbs, a)
    for _, row in ipairs(x.specific and d.catalog and d.catalog.rows.routines or {}) do
      if row[1] == sc and lower(M.specific(row)) == lower(x.name) then
        list[1] = { schema = a, d = d, sc = sc, row = row }
      end
    end
    list = x.specific and list or all_in(session, a, x.name)
    if #list > 0 then
      break
    end
  end
  local mine = {}
  for _, r in ipairs(list) do
    mine[#mine + 1] = (kind == "routine" or r.row[3] == kind) and r or nil
  end
  if #list > 0 and #mine == 0 then
    E.raise("ERROR", "%s is not a %s", x.name, kind)
  end
  local shown = x.name
  if x.types then
    local r1 = mine[1] or {}
    local types = {}
    for k, t in ipairs(x.types) do
      types[k] = overload.parameter(session, t, r1.d, r1.sc)
    end
    shown = shown .. overload.shown(types, #types)
    local key, full, inputs = table.concat(types, "\0"), {}, {}
    for _, r in ipairs(mine) do
      local sig, ins = signature(session, r), {}
      for k, p in ipairs(definition(r.row, r.schema).params) do
        ins[#ins + 1] = p.mode ~= "out" and sig[k] or nil
      end
      full[#full + 1] = table.concat(sig, "\0") == key and r or nil
      inputs[#inputs + 1] = table.concat(ins, "\0") == key and r or nil
    end
    mine = #full > 0 and full or inputs -- (OUT parameters may be left out, as in PostgreSQL)
  end
  if #mine > 1 then
    E.raise("ERROR", "%s name %s is not unique: give its parameters' types", kind, x.name)
  end
  return mine[1], shown
end

-- The routine a DROP names, or nil.
local function dropped(session, s, x)
  local dbs = session.dbs
  local found, shown = M.designated(session, x, s.routine)
  if not found then
    if not s.if_exists then
      E.raise("ERROR", "%s %s does not exist", s.routine, shown)
    end
    local declare = require("flatql.declare")
    shown = (x.types or x.of) and shown or shown .. "()"
    declare.notify(session, "notice", "%s %s does not exist, skipping", s.routine, shown)
    return nil
  elseif dbs:readonly_schema(found.schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  return found
end

---DROP FUNCTION (parser drop_routine): RESTRICT while something calls it (callers.lua) that
---is not dropped with it; CASCADE drops that too, by run(statement) (the executor's).
---@param session table
---@param s table
---@param run fun(s: table)
function M.drop(session, s, run)
  local callers = require("flatql.callers")
  local outer = session.dropping
  local dropping = setmetatable({}, { __index = outer })
  local list = {}
  for _, x in ipairs(s.names) do
    local found = dropped(session, s, x)
    if found and not dropping[found.row] then
      dropping[found.row] = true
      list[#list + 1] = found
    end
  end
  session.dropping = dropping
  local ok, err = pcall(function()
    for _, found in ipairs(list) do
      local row = found.row
      local deps = callers.of(session, row)
      if #deps > 0 and not s.cascade then
        E.raise("ERROR", "cannot drop %s %s because other objects depend on it", row[3], row[2])
      elseif #deps > 0 then
        local what = #deps == 1 and deps[1].label or #deps .. " other objects"
        require("flatql.declare").notify(session, "notice", "drop cascades to %s", what)
        callers.drop(session, function()
          return callers.of(session, row)[1]
        end, run)
      end
      session.journal:push(found.d.catalog:edit({ "routines" }, function(_, r)
        if r == row then
          return false
        end
        return nil
      end))
    end
  end)
  session.dropping = outer
  if not ok then
    error(err, 0)
  end
  return 0
end

-- Compiling bodies ----------------------------------------------------------------------

-- The frames of the calls running: each the values of a call's arguments, the innermost
-- last. A statement starts with none (executor M.run): a call an error left is gone.
local function frames(session)
  local st = session.routine_frames
  if not st then
    st = {}
    session.routine_frames = st
  end
  return st
end
M.frames = frames

-- The compiled bodies, per routine row, for the catalogs' and realm's generation.
local function cache(session)
  local gen = tostring(session.dbs:generation()) .. "/" .. tostring(session.realm.generation)
  local c = session.routine_cache
  if not c or c.gen ~= gen then
    c = { gen = gen, entries = setmetatable({}, { __mode = "k" }) }
    session.routine_cache = c
  end
  return c.entries
end

-- Whether a type is JSON, or a domain of it.
local function is_json(session, typename, home)
  local dom = require("flatql.domain").of_cast(session, typename, home)
  typename = dom and dom.base or typename
  return T.affinity(typename) == "JSON"
end

---How the planner reads a routine's parameters and variables in its body (planner
---routine_param), by name: read(k) gives the value of the kth of M.locals. A variable hides the
---parameter of its name, which name.p still is (own); name.v is a variable that hides none.
---@param session table
---@param name string the routine's
---@param s table its statement, or parameters
---@param read fun(k: integer): flatql.Value
---@return table
function M.scope(session, name, s, read)
  local params = s.params and M.locals(s) or s
  local names, own = {}, {}
  for k, p in ipairs(params) do
    if p.name and p.mode ~= "out" then -- (an OUT one has no value to read)
      names[lower(p.name)] = k
      if p.mode ~= "variable" or not own[lower(p.name)] then
        own[lower(p.name)] = k
      end
    elseif p.name then
      names[lower(p.name)] = nil
    end
  end
  return {
    names = names,
    own = own,
    name = name,
    locals = params,
    fname = lower(name),
    ref = function(k)
      local p = params[k]
      local dom = p and p.type and require("flatql.domain").of_cast(session, p.type, p.home)
      return {
        json = p and p.type and is_json(session, p.type, p.home) or nil, -- (planner accessor)
        type = p and p.type or nil,
        distinct = dom and dom.key and dom or nil,
        aff = dom and dom.structured and "object" or nil, -- (its attributes and methods)
        f = function()
          return read(k)
        end,
      }
    end,
  }
end

-- A value converted to a type a routine names (a parameter's, its result's): a domain is one
-- of the routine's database (home; nil: temp's). by: XML's passing mechanism, of which BY REF is
-- implicit.
local function converted(home, e, typename, by)
  local c = { kind = "cast", expr = e, type = typename, assign = true, home = home }
  if by ~= "value" then
    return c
  end
  return { kind = "call", name = "xmlpass", std = "xmlpass", args = { c }, opts = {}, syntax = true }
end

-- The last query of a function that returns a table: its rows, each value converted to its
-- column's type.
local function table_body(session, entry, st, root)
  local planner = require("flatql.planner")
  local list = entry.s.returns_table
  local plan = planner.select(session, st, root.param, root)
  if #plan.names ~= #list then
    E.raise(
      "ERROR",
      "return type mismatch in function %s: its query gives %d columns, not %d",
      entry.name,
      #plan.names,
      #list
    )
  end
  local cell
  local cx = planner.context(session, nil, root.param)
  cx.routine = M.scope(session, entry.name, { {} }, function()
    return cell
  end)
  local casts, convs = {}, {}
  for i, c in ipairs(list) do
    convs[i] = distinct.pass(session, c, entry.home, plan.last[i])
    local value = { kind = "routine_param", n = 1 }
    casts[i] = planner.compile(converted(entry.home, value, c.type), cx).f
  end
  return function()
    local out = {}
    for k, row in ipairs(plan.run()) do
      local to = {}
      for i, f in ipairs(casts) do
        cell = distinct.put(convs[i], row[i])
        to[i] = f(nil)
      end
      out[k] = to
    end
    return out
  end
end

-- A routine's compiled form: { s (its statement), params, nreq (how many have no
-- default), strict, deterministic, body = { f } once compiled }. Its body is compiled
-- here, or being compiled (a recursive call): entry.body is set when done.
function entry_of(session, r)
  local entries = cache(session)
  local row = r.row
  local entry = entries[row]
  if entry then
    return entry
  end
  local s = definition(row, r.schema)
  local nreq = 0
  for k, p in ipairs(s.params) do
    if not p.default then
      nreq = k
    end
  end
  entry = {
    s = s,
    name = row[2],
    params = s.params,
    nreq = nreq,
    strict = row[7] == false,
    deterministic = row[6] == true,
    returns = s.returns,
    procedure = row[3] == "procedure",
    r = r,
    home = r.schema ~= "temp" and r.schema or nil,
  }
  if row[3] == "method" then -- (its own runs for a value of the type it was planned for)
    local m, like = require("flatql.method").of_row(session, r)
    entry.instance, entry.preserving, entry.targets = m.kind == "instance", like.result, {}
  end
  entries[row] = entry
  entry.locals, entry.compiled = M.locals(s), {}
  entry.scope = M.scope(session, row[2], s, function(k)
    local st = session.routine_frames
    return st[#st][k] -- the innermost frame's
  end)
  if entry.procedure or s.ptf then
    return entry -- its statements are planned as they run (M.run)
  end
  local planner = require("flatql.planner")
  local root = planner.context(session, nil, function()
    return NULL -- (the parser made a body's $n its parameters)
  end)
  root.routine = entry.scope
  -- The body sees none of the caller's: WITH clauses, a trigger's NEW / OLD, ALTER's
  -- notes of names (its text is not the caller's).
  local ctes, trigger, renaming, body = session.ctes, session.trigger, session.renaming, nil
  local outer_body = session.routine_body
  session.ctes, session.trigger, session.renaming = nil, nil, nil
  session.routine_body = root.routine
  local ok, err = pcall(function()
    local steps = {}
    for k, st in ipairs(s.body) do
      local e
      if k == #s.body and s.returns_table then
        steps[k] = table_body(session, entry, st, root)
        break
      end
      if st.kind == "return" then
        e = st.expr
      else
        e = { kind = "subquery", select = st, line = st.line, col = st.col }
      end
      if k == #s.body then
        e = converted(entry.home, e, s.returns, s.returns_by)
      end
      steps[k] = planner.compile(e, root).f
    end
    local n = #steps
    body = function()
      for k = 1, n - 1 do
        steps[k](nil)
      end
      return steps[n](nil)
    end
  end)
  session.ctes, session.trigger, session.renaming = ctes, trigger, renaming
  session.routine_body = outer_body
  if not ok then
    entries[row] = nil
    error(err, 0)
  end
  entry.body = body
  return entry
end

-- A call's arguments by the parameters they are for: { [parameter] = expression }, those
-- left out their defaults' (nil). The first are by place, then those named (name => value,
-- the standard's T521 and T524).
local function matched(entry, e)
  local params, names = entry.params, e.arg_names
  local n, what = #e.args, entry.procedure and "procedure" or "function"
  if not names then
    if n < entry.nreq or n > #params then
      E.raise("ERROR", "wrong number of arguments to %s %s()", what, e.name)
    end
    return e.args
  end
  local args = {}
  for k, a in ipairs(e.args) do
    local at = names[k] and 0 or k
    for j, p in ipairs(params) do
      if names[k] and p.name and lower(p.name) == lower(names[k]) then
        at = j
      end
    end
    if at == 0 then
      E.raise("ERROR", '%s %s has no parameter "%s"', what, e.name, names[k])
    elseif at > #params then
      E.raise("ERROR", "wrong number of arguments to %s %s()", what, e.name)
    elseif args[at] then
      E.raise("ERROR", 'parameter "%s" of %s %s is given twice', names[k], what, e.name)
    end
    args[at] = a
  end
  for k, p in ipairs(params) do
    if not args[k] and not p.default then
      E.raise(
        "ERROR",
        "%s %s needs a value for its parameter %s",
        what,
        e.name,
        p.name and ('"' .. p.name .. '"') or ("$" .. k)
      )
    end
  end
  return args
end

-- A function's arguments for a call (e: args, arg_names?), each a function of the row,
-- converted to their parameters' types; the defaults of those left out.
local function arguments(entry, e, cx, compile)
  local args = matched(entry, e)
  if cx.index_in and not entry.deterministic then
    E.raise("ERROR", "non-deterministic functions prohibited in %s", cx.index_in)
  end
  local fs = {}
  for k, p in ipairs(entry.params) do
    if args[k] then
      fs[k] = compile(converted(p.home, args[k], p.type, p.by), cx).f
    else
      local dcx = require("flatql.planner").context(cx.session, nil, function()
        return NULL
      end)
      fs[k] = compile(converted(p.home, p.default, p.type, p.by), dcx).f
    end
  end
  return fs
end

-- What runs for a value of the type key where an instance method was planned: that, or one that
-- overrides it.
local function overriding(session, entry, key)
  local to = entry.targets[key]
  if not to then
    to = entry_of(session, require("flatql.method").target(session, entry.r, key))
    entry.targets[key] = to
  end
  return to
end

-- The function of a row that calls a routine: none is what RETURNS NULL ON NULL INPUT gives. as:
-- the type an instance method is of, in the place of its value's own ((x AS t).m()).
local function invoker(session, planned, fs, none, as)
  local np, no_nulls, max = #planned.params, planned.strict, M.MAX_DEPTH
  local instance, preserving = planned.instance, planned.preserving
  return function(row)
    local vals = {}
    for k = 1, np do
      local v = fs[k](row)
      if (no_nulls or instance and k == 1) and v == NULL then
        return none
      end
      vals[k] = v
    end
    local entry = instance and overriding(session, planned, as or vals[1].ty.key) or planned
    local st = frames(session)
    local depth = #st
    if depth >= max then
      E.raise("ERROR", "stack depth limit exceeded")
    end
    if not entry.body then -- (called while it is planned: by a table it reads)
      E.raise("ERROR", "function %s is called by a table it reads", entry.name)
    end
    st[depth + 1] = vals
    local v = entry.body()
    st[depth + 1] = nil
    if preserving and v ~= NULL and v.ty ~= vals[1].ty then -- (10.4 GR 9 a)
      local a, b = v.ty.title, vals[1].ty.title
      E.raise(
        "ERROR",
        "most specific type mismatch: method %s gives a %s, not a %s",
        entry.name,
        a,
        b
      )
    end
    return v
  end
end

---A function in a FROM (T326; planner routine_def): its columns, and open(fs), which gives
---its rows for a row of FROM; fs are M.arguments'.
---@param session table
---@param r table M.find's
---@param f table the FROM's item
---@return table[] columns { name, type }
---@return function open
function M.table_function(session, r, f)
  local entry = entry_of(session, r)
  local list = entry.s.returns_table
  if not list then
    local how = entry.procedure and "is a procedure: run it with CALL" or "does not return a table"
    E.raise("ERROR", "%s %s", f.name, how)
  end
  f.routine = entry
  local columns = {}
  for i, c in ipairs(list) do
    columns[i] = { name = c.name, type = c.type }
  end
  return columns,
    function(fs)
      local rows = invoker(session, entry, fs, {})
      if not f.ordinality then
        return rows
      end
      return function(row)
        local out = rows(row)
        for i, x in ipairs(out) do
          x[#list + 1] = i
        end
        return out
      end
    end
end

---A FROM item's arguments (M.table_function's).
---@param f table
---@param cx table
---@param compile function
---@return function[]
function M.arguments(f, cx, compile)
  return arguments(f.routine, f, cx, compile)
end

---A call of a function in an expression (planner call): its arguments compiled in cx,
---converted to the parameters' types; missing ones their defaults; its result converted
---to the type it returns.
---@param e table the call
---@param cx table
---@param r table M.find's
---@param compile function the planner's
---@return table compiled
function M.call(e, cx, r, compile)
  local session = cx.session
  local entry = entry_of(session, r)
  local name = e.name
  if entry.procedure then
    E.raise("ERROR", "%s is a procedure: run it with CALL", name)
  elseif e.star or e.distinct or e.filter or e.order_by or e.over then
    E.raise("ERROR", "%s is not an aggregate or window function", name)
  end
  if entry.s.returns_table then
    E.raise("ERROR", "%s returns a table: use it in FROM", name)
  end
  local fs = arguments(entry, e, cx, compile)
  -- What the result is (affinity, collation, data type): a NULL cast to its type.
  local shape =
    compile(converted(entry.home, { kind = "literal", value = NULL }, entry.returns), cx)
  return {
    f = invoker(session, entry, fs, NULL, e.as),
    aff = shape.aff,
    coll = shape.coll,
    xtype = shape.xtype,
  }
end

---The parameters of a routine as a call's parameter markers have their types from them, while a
---text is prepared (paramtype.lua).
---@param session table
---@param e table the call
---@param r table find's
---@return table[]? params
---@return integer[]? at the parameter of each argument
function M.typing(session, e, r)
  if not session.typing then
    return nil
  end
  local entry = entry_of(session, r)
  local at = overload.places(entry.params, e) or {}
  for k, a in ipairs(at[1] and e.args or {}) do
    local p = entry.params[at[k]]
    require("flatql.paramtype").stored(session, a, p.type, p.home)
  end
  return entry.params, at
end

---A CALL of a prepared text: its routine's parameters, and which one each argument is for.
---@param session table
---@param s table
---@return table[]? params
---@return integer[]? at
---@return table? r the routine (M.find's)
function M.typing_call(session, s)
  local planner = require("flatql.planner")
  local null = function()
    return NULL
  end
  local cx = planner.context(session, nil, null)
  for _, a in ipairs(s.args) do
    planner.compile(a, cx)
  end
  local r = M.choose(cx, s, s.home, "procedure", planner.compile)
  if not r then
    E.raise("ERROR", "procedure %s does not exist", s.name)
  end
  ---@cast r table
  local params, at = M.typing(session, s, r)
  return params, at, r
end

-- The row a CALL gives: the OUT and INOUT parameters' values, the first row of the body's
-- last statement (res), each converted to its parameter's type; those the parameters have
-- (vals) when it gives none (res nil).
local function output_row(session, s, params, res, vals)
  local names, row = {}, {}
  local given = {} -- (the parameters, whose types transform.lua asks for)
  if not res then
    for k, p in ipairs(params) do
      if p.mode then
        given[#given + 1] = p
        names[#names + 1] = p.name or ("column" .. #names + 1)
        row[#names] = vals[k]
      end
    end
    return { changes = 0, names = names, rows = { row }, given = given }
  end
  local got = res.names or {}
  local rows = res.rows or {}
  local want = outputs(params)
  if #got ~= want then
    E.raise(
      "ERROR",
      "procedure %s gives %d values for its %d OUT and INOUT parameters",
      s.name,
      #got,
      want
    )
  end
  local first = rows[1]
  if not first then
    E.raise("ERROR", "procedure %s gives no row for its OUT and INOUT parameters", s.name)
  end
  local planner = require("flatql.planner")
  local cx = planner.context(session, nil, function()
    return NULL
  end)
  for _, p in ipairs(params) do
    if p.mode then
      local n = #names + 1
      given[n] = p
      names[n] = p.name or ("column" .. n)
      local conv = distinct.pass(session, p, p.home, (res.last or {})[n])
      local value = { kind = "literal", value = distinct.put(conv, first[n]) }
      row[n] = planner.compile(converted(p.home, value, p.type), cx).f(nil)
    end
  end
  return { changes = 0, names = names, rows = { row }, given = given }
end

-- A copy of a statement, for a schema statement to work on (it runs at each CALL).
local function copy(node, made)
  if type(node) ~= "table" then
    return node
  elseif made[node] then
    return made[node]
  end
  local new = setmetatable({}, getmetatable(node))
  made[node] = new
  for k, v in pairs(node) do
    new[k] = copy(v, made)
  end
  return new
end

-- A schema statement of a body: what it makes sees none of the procedure's parameters, but
-- the query of a CREATE TABLE AS does.
local function run_schema(session, st, exec)
  if (session.trig_depth or 0) > 0 then
    local what = st.kind:gsub("_", " "):upper()
    E.raise("ERROR", "%s cannot be used in a procedure called by a trigger", what)
  end
  local scope = session.routine_body
  if not st.as_select then
    session.routine_body = nil
  end
  local res = sqlpath.without(session, function()
    return exec(copy(st, {}))
  end)
  session.routine_body = scope
  return res
end

-- The subscript of a target p[i] of FETCH ... INTO.
local function index_of(session, e)
  local planner = require("flatql.planner")
  local v = planner
    .compile(
      e,
      planner.context(session, nil, function()
        return NULL
      end)
    )
    .f(nil)
  local n = v ~= NULL and T.coerce(v, "INTEGER") or nil
  if v ~= NULL and not n then
    E.raise("ERROR", "an array's subscript must be an integer, not type %s", T.type_name(v))
  end
  return n or NULL
end

-- An array parameter's value with v as its at-th element.
local function put_element(session, p, array, at, v)
  local dom = require("flatql.domain").of_cast(session, p.type, p.home)
  local typename = dom and dom.base or p.type
  if not T.collection_type(typename) or dom and dom.distinct then
    E.raise("ERROR", "cannot subscript type %s: it is no array", p.type:lower())
  elseif array == NULL then
    E.raise("ERROR", 'null value in array target "%s"', p.name)
  end
  local out = require("flatql.array").assign(array, at, v, typename)
  if dom then
    require("flatql.domain").check(session, dom, out)
  end
  return out
end

local function user_defined(session, p, home)
  local dom = require("flatql.domain").of_cast(session, p.type, home)
  return dom and dom.key and not dom.ref and not dom.composite
end

-- FETCH ... INTO, EXECUTE ... INTO and GET DESCRIPTOR in a body: the values of the row they give
-- (res) into the parameters; without a row these stay.
local function put_into(session, st, name, params, vals, res)
  local what, list = assigning(st), st.into or st.items
  local n = #(res.names or {})
  if n ~= #list and st.kind == "fetch" then
    E.raise("ERROR", "FETCH ... INTO has %d targets for %d columns", #list, n)
  elseif n ~= #list then
    local message = "using clause does not match target specifications: %d targets for %d columns"
    E.raise("ERROR", message, #list, n)
  elseif res.rows and #res.rows > 1 then
    E.raise(
      "ERROR",
      what == "FETCH" and "FETCH ... INTO takes one row" or "EXECUTE ... INTO takes one row"
    )
  end
  local row, got = res.rows and res.rows[1], {}
  for i, x in ipairs(row and list or {}) do
    local k = diagnostics.target(name, params, x, what)
    local p = params[k]
    local to = x.index and { name = p.name, type = T.collection_type(p.type) or p.type } or p
    local m, v = (res.last or {})[i], row[i]
    if res.transforms and not user_defined(session, to, p.home) then
      -- Dynamic SQL: a value of a user-defined type for a parameter of a predefined one leaves it
      -- by a FROM SQL function (20.11 GR 6 d iii).
      local transform = require("flatql.transform")
      local from_sql, t =
        transform.output(session, res.transforms, transform.given(session, res, i))
      if from_sql then
        v, m = from_sql(v), { type = overload.name(t) }
      end
    end
    v = distinct.put(distinct.pass(session, to, p.home, m), v)
    if x.by then
      v = require("flatql.sqlxml").passed_by(v, x.by)
    end
    if x.index then
      got[i] = { k, index_of(session, x.index), v }
    else
      got[i] = { k, nil, diagnostics.assigned(session, p, v) }
    end
  end
  for _, g in ipairs(got) do
    local k, at, v = g[1], g[2], g[3]
    if at then -- (the standard's <target array element specification>)
      v = put_element(session, params[k], vals[k], at, v)
    end
    vals[k] = v
  end
  return res
end

-- EXECUTE and EXECUTE IMMEDIATE in a body: the text's statement run as one of the body's, but
-- that sees no parameter of the procedure. Gives its result, and the statement.
local function run_text(session, st, exec, put)
  local res, prepared
  require("flatql.dynamic").execute(session, st, null_param, function(x, param, plans, into, groups)
    prepared = x
    if session.in_ptf then
      require("flatql.sqlptf").reads_only(x.kind)
    end
    if not IN_PROCEDURE[x.kind] and not SCHEMA_STATEMENTS[x.kind] then
      E.raise("ERROR", "%s is not allowed in a procedure's body", assigning(x))
    elseif not st.into and not into and (x.kind == "select" or x.returning or x.outputs) then
      E.raise("ERROR", "using clause required for result fields")
    end
    local scope = session.routine_body
    session.routine_body = nil
    if SCHEMA_STATEMENTS[x.kind] then
      res = run_schema(session, x, function(y)
        return exec(y, param)
      end)
    else
      res = exec(x, param, plans)
    end
    res.transforms = groups
    session.routine_body = scope
    if st.into then
      put(res)
    elseif into then
      into(res)
    end
    return res
  end)
  return res, prepared
end

-- GET DESCRIPTOR in a body: a parameter for DATA has the item's type (20.4 GR 4).
local function get_descriptor(session, st, name, params)
  local descriptor = require("flatql.descriptor")
  local names, row, item = descriptor.get(session, st, null_param)
  for _, x in ipairs(row and st.items or {}) do
    local p = params[diagnostics.target(name, params, x, "GET DESCRIPTOR")]
    if item and x.item == "DATA" and not descriptor.matches(session, item, p.type, p.home) then
      E.raise("ERROR", "error in assignment: %s has not the type of the descriptor's item", p.name)
    end
  end
  return { names = names, rows = { row } }
end

---What a SET or a DECLARE of variables puts into them (9075-4 14.4, 14.5: store assignment): the
---expression, converted to the target's type or its element's.
---@param r table a body's scope (M.scope)
---@param st table
---@return table[] list of { k: which of M.locals, expr, index? }
function M.assignments(r, st)
  local out = {}
  if st.kind == "set_variable" then
    local x = st.into[1]
    local k = diagnostics.target(r.name, r.locals, x, "SET")
    local p = r.locals[k]
    local to = p.type
    if x.index then
      to = T.collection_type(p.type)
    end
    local e = to and converted(p.home, st.expr, to, p.by) or st.expr
    return { { k = k, expr = e, index = x.index } }
  end
  for k, p in ipairs(r.locals) do
    for _, v in ipairs(st.vars) do
      if v == p then
        local e = st.default or { kind = "literal", value = NULL }
        out[#out + 1] = { k = k, expr = converted(p.home, e, p.type) }
      end
    end
  end
  return out
end

-- A SET or a DECLARE of a body run: compiled once per entry.
local function assign(session, entry, st, vals)
  local list = entry.compiled[st]
  if not list then
    local planner = require("flatql.planner")
    list = M.assignments(entry.scope, st)
    for _, a in ipairs(list) do
      a.f = planner.compile(a.expr, planner.context(session, nil, null_param)).f
    end
    entry.compiled[st] = list
  end
  for _, a in ipairs(list) do
    local at = a.index and index_of(session, a.index)
    local v = a.f(nil)
    if at then
      v = put_element(session, entry.locals[a.k], vals[a.k], at, v)
    end
    vals[a.k] = v
  end
  return { changes = 0 }
end

-- What the result sets of a procedure are kept by.
local function sets_key(schema, row)
  return schema .. "." .. lower(M.specific(row))
end

---ALLOCATE name CURSOR FOR PROCEDURE p (parser allocate_cursor): the result sets of p's last
---CALL here.
---@param session table
---@param s table
---@return table result
function M.allocate(session, s)
  local x = { schema = s.schema, name = s.procedure, types = s.types, specific = s.specific }
  local r, shown
  if s.schema or s.specific then
    r, shown = M.designated(session, x, "procedure")
  else -- (found along the path)
    for _, at in ipairs(sqlpath.current(session)) do
      x.schema = at
      if session.dbs:database(at) and not r then
        r, shown = M.designated(session, x, "procedure")
      end
    end
  end
  if not r then
    E.raise("ERROR", "procedure %s does not exist", shown or s.procedure)
  end
  ---@cast r -nil
  return cursor.allocate(session, s, sets_key(r.schema, r.row))
end

---CALL (parser call): the procedure's statements run in order with its arguments, each by
---exec(statement) (the executor's), as one statement: one that fails undoes them all. With
---OUT or INOUT parameters it gives a row, their values.
---@param session table
---@param s table
---@param param function the CALL's parameters
---@param exec fun(st: table, param: function?, cache: table?): table
---@return table result
function M.run(session, s, param, exec)
  local planner = require("flatql.planner")
  if s.schema then
    session.dbs:need_database(s.schema)
  end
  -- (home: of the trigger with the CALL)
  local r, node = s.designated, s -- (a component procedure: sqlptf.lua)
  if not r then
    r, node =
      M.choose(planner.context(session, nil, param), s, s.home, "procedure", planner.compile)
  end
  if not r then
    E.raise("ERROR", "procedure %s does not exist", s.name)
  end
  ---@cast r -nil
  local entry = entry_of(session, r)
  if not entry.procedure then
    E.raise("ERROR", "%s is not a procedure: call it in an expression", s.name)
  end
  local params, args = entry.params, matched(entry, node)
  -- Its arguments, computed where the CALL is (a procedure's: its parameters readable).
  local vals = {}
  for k, p in ipairs(params) do
    local cx = planner.context(session, nil, args[k] and param or function()
      return NULL
    end)
    local e = converted(p.home, args[k] or p.default, p.type, p.by)
    local f = planner.compile(e, cx).f
    if p.mode == "out" then
      vals[k] = NULL -- its argument only holds its place: not computed (PostgreSQL's)
    else
      vals[k] = f(nil)
    end
  end
  local locals = entry.locals
  for k = #params + 1, #locals do
    vals[k] = NULL
  end
  local st = frames(session)
  local depth = #st
  if depth >= M.MAX_DEPTH then
    E.raise("ERROR", "stack depth limit exceeded")
  end
  -- (An error leaves the frame and the scope: the statement fails, and the next starts
  -- without them: executor M.run.)
  st[depth + 1] = vals
  local scope = session.routine_body
  session.routine_body = entry.scope
  diagnostics.enter(session, {
    name = entry.name,
    specific = M.specific(r.row),
    schema = r.schema,
  })
  local last ---@type table?
  local cursors = session.body_cursors
  local key, kept = sets_key(r.schema, r.row), not session.trigger
  if kept then
    cursor.called(session, key)
  end
  session.body_cursors = { list = {}, up = cursors }
  local runs = session.runs
  local new_level = entry.s.savepoint_level == "new"
  local compiled = entry.compiled
  local block = entry.s.atomic or entry.s.text_body ~= nil
  local savepoints = M.savepoints.enter(session, new_level, block)
  local function run(x)
    session.runs = {} -- a run of its own (planner rows_of), as a trigger's statement
    if session.in_ptf then
      require("flatql.sqlptf").reads_only(x.kind)
    end
    if x.kind == "get_diagnostics" then
      diagnostics.get(session, x, entry.name, locals, vals)
      last = nil
    elseif x.kind == "declare_variable" then
      assign(session, entry, x, vals)
    else
      diagnostics.begin(session)
      local res, prepared
      local function put(out)
        return put_into(session, x, entry.name, locals, vals, out)
      end
      if x.kind == "fetch" and x.into then
        res = put(cursor.fetch(session, x, null_param))
      elseif x.into_descriptor and x.kind == "fetch" then
        local into = require("flatql.descriptor").into(session, x.into_descriptor, null_param)
        res = cursor.fetch(session, x, null_param)
        into(res)
      elseif x.kind == "get_descriptor" then
        res = put(get_descriptor(session, x, entry.name, locals))
      elseif x.kind == "set_variable" then
        res = assign(session, entry, x, vals)
      elseif x.kind == "execute" or x.kind == "execute_immediate" then
        -- (its schema statements run as the body's: run_schema)
        res, prepared = run_text(session, x, exec, put)
      elseif SCHEMA_STATEMENTS[x.kind] then
        res = run_schema(session, x, exec)
      else
        compiled[x] = compiled[x] or {}
        res = exec(x, nil, compiled[x])
      end
      last = gives_rows(x) and res or nil
      if session.diagnostics.warnings[1] then
        compiled[x] = nil -- (a warning may be of its planning: again the next time)
      end
      diagnostics.done(session, x, res, prepared or res.prepared, cursor.is_dynamic(session, x))
    end
  end
  local list
  local function holds(cond)
    session.runs = {}
    local f = compiled[cond]
    if not f then
      f = planner.compile(cond.expr, planner.context(session, nil, null_param)).f
      compiled[cond] = f
    end
    return T.truth(f(nil)) == true
  end
  local function control(x)
    diagnostics.emptied(session)
    if x.kind == "while" then
      while holds(x.cond) do
        diagnostics.emptied(session)
        list(x.body)
      end
    else
      local body = x.otherwise
      for _, c in ipairs(x.cases) do
        if holds(c.cond) then
          body = c.body
          break
        end
      end
      list(body or {})
    end
    last = nil -- (its rows are none of the body's last statement)
    diagnostics.begin(session)
    diagnostics.done(session, x, { changes = 0 })
  end
  function list(body)
    for _, x in ipairs(body) do
      if x.kind == "if" or x.kind == "while" then
        control(x)
      else
        run(x)
      end
    end
  end
  list(entry.s.body)
  local max = entry.s.result_sets or 0
  local sets, more = cursor.returned(session, max)
  if savepoints then
    M.savepoints.leave(session, savepoints)
  end
  diagnostics.leave(session)
  session.body_cursors = cursors
  if kept then -- (a trigger's CALL: no one can read them)
    cursor.returning(session, key, sets)
  end
  if more then
    local declare = require("flatql.declare")
    local too_many = "attempt to return too many result sets: procedure %s returns %d at most"
    declare.notify(session, "warning", too_many, entry.name, max)
  end
  session.routine_body, session.runs = scope, runs
  st[depth + 1] = nil
  if outputs(params) > 0 then
    return output_row(session, s, params, last, vals)
  end
  return { changes = 0 }
end

return M
