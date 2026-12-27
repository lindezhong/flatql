-- Dynamic SQL (the standard's B030 to B036; ISO/IEC 9075-2 chapter 20): PREPARE keeps the
-- statement in a text under a name, EXECUTE runs it with values for its ?, EXECUTE IMMEDIATE
-- runs a text once, DEALLOCATE PREPARE forgets one. PostgreSQL's PREPARE name AS statement,
-- EXECUTE name (values) and DEALLOCATE name are of the same statements.
--
-- The statements are the session's (session.prepared) and stay after a ROLLBACK. There are
-- three spaces of names (4.25.2): identifiers, and the values of LOCAL and of GLOBAL extended
-- names. A procedure's body (routine.lua) has those of its own, but GLOBAL ones, in
-- session.body_cursors, and descriptor areas too: they end with its CALL and hide those around it.
--
-- PREPARE plans the statement without running it: its names must be there, and its parameters
-- get their types (paramtype.lua). EXECUTE is replaced by the statement it names before that
-- starts (executor.lua run), which so runs as if it had been written there.
local E = require("flatql.error")
local T = require("flatql.types")
local overload = require("flatql.overload")
local paramtype = require("flatql.paramtype")
local parser = require("flatql.parser")
local planner = require("flatql.planner")

local NULL = T.NULL
local M = {}

local function null_param()
  return NULL
end

---The expressions of a statement of dynamic SQL or about a cursor: what it is planned by, as
---part of a procedure's body (alter.lua).
---@param s table
---@return table[]
function M.expressions(s)
  local out = {}
  local function walk(node)
    for k, v in pairs(node) do
      if type(v) == "table" and k ~= "select" then
        if v.kind then
          out[#out + 1] = { expr = v }
        else
          walk(v)
        end
      end
    end
  end
  walk(s)
  return out
end

-- Names ---------------------------------------------------------------------------------

-- Values of expressions, computed as a statement of their own: run(statement, param).
-- In a procedure's body they are of the CALL's.
local function values(session, list, param, run)
  local out, others = {}, {}
  if session.body_cursors then
    for k, e in ipairs(list) do
      out[k] = M.eval(session, e, param)
    end
    return out
  end
  for k, e in ipairs(list) do
    if e.kind == "literal" then
      out[k] = e.value
    else
      others[#others + 1] = { expr = e, k = k }
    end
  end
  if others[1] then
    local row = run({ kind = "select", distinct = false, columns = others }, param).rows[1]
    for n, x in ipairs(others) do
      out[x.k] = row[n]
    end
  end
  return out
end

---The identifier an extended name's value is (5.4 GR: its blanks trimmed), folded; nil when it
---is none.
---@param v flatql.Value
---@return string?
function M.identifier(v)
  local text = type(v) == "string" and v:match("^ *(.-) *$") or ""
  local quoted = text:match('^"(.+)"$')
  if quoted and not quoted:gsub('""', ""):find('"', 1, true) then
    return (quoted:gsub('""', '"'):lower())
  end
  return text:find("^[%a_\128-\255][%w_$\128-\255]*$") and text:lower() or nil
end

-- The key of a name (parsedynamic.lua: { name } or { value, scope? }) whose value is v.
local function key_with(x, v)
  if x.name then
    return "=" .. x.name:lower()
  end
  local name = M.identifier(v)
  if not name then
    E.raise("ERROR", 'invalid SQL statement identifier "%s"', tostring(v))
  end
  return (x.scope or "local") .. "=" .. name
end

local function key_of(session, x, param, run)
  return key_with(x, x.value and values(session, { x.value }, param, run)[1])
end

---A value by a CAST to a type.
---@param session table
---@param v flatql.Value
---@param name string
---@return flatql.Value
function M.cast(session, v, name)
  local e = { kind = "cast", expr = { kind = "literal", value = v }, type = name }
  local ok, res = pcall(function()
    return planner.compile(e, planner.context(session, nil, null_param)).f(nil)
  end)
  if ok then
    return res
  elseif E.is(res) and res.message:find("^cannot cast type ") then
    E.raise("ERROR", "restricted data type attribute violation: %s", res.message)
  end
  error(res, 0)
end

---What casts values to a type as M.cast does, compiled once: for many of them.
---@param session table
---@param name string
---@return fun(v: flatql.Value): flatql.Value
function M.caster(session, name)
  local cell
  local cx = planner.context(session, nil, null_param)
  cx.routine = require("flatql.routine").scope(session, "", { {} }, function()
    return cell
  end)
  local e = { kind = "cast", expr = { kind = "routine_param", n = 1 }, type = name }
  local f = planner.compile(e, cx).f
  return function(v)
    cell = v
    local ok, res = pcall(f, nil)
    return ok and res or M.cast(session, v, name) -- (its error)
  end
end

-- What messages call the statement of a key.
local function shown(key)
  return key:match("^%a*=(.*)$")
end

---The value of an expression without columns, in a statement that runs.
---@param session table
---@param e table
---@param param fun(e: table): flatql.Value
---@return flatql.Value
function M.eval(session, e, param)
  if e.kind == "literal" then
    return e.value
  end
  local body = session.routine_body
  local k = body and e.kind == "column" and not e.table and body.names[e.name:lower()]
  if k then -- a parameter or a variable of the procedure, the most there are
    return session.routine_frames[#session.routine_frames][k]
  end
  return planner.compile(e, planner.context(session, nil, param)).f(nil)
end

---The key of a statement's name, in a statement that runs (cursor.lua).
---@param session table
---@param x table
---@param param fun(e: table): flatql.Value
---@return string
function M.key(session, x, param)
  return key_with(x, x.value and M.eval(session, x.value, param))
end

---Where the names of a kind (what: "prepared", "descriptors") are kept that a statement makes:
---the body running, for a GLOBAL one or outside a body the session.
---@param session table
---@param what string
---@param key string
---@return table by key
function M.own(session, what, key)
  local owner = not key:find("^global=") and session.body_cursors or session
  owner[what] = owner[what] or {}
  return owner[what]
end

---What a name is of: the body running's, else one's around it, else the session's.
---@param session table
---@param what string
---@param key string
---@return any thing nil without one
---@return table list it is in
function M.lookup(session, what, key)
  local body = session.body_cursors
  while body do
    if body[what] and body[what][key] then
      return body[what][key], body[what]
    end
    body = body.up
  end
  local list = session[what] or {}
  return list[key], list
end

local function find(session, key)
  local p, list = M.lookup(session, "prepared", key)
  if not p then
    E.raise("ERROR", 'prepared statement "%s" does not exist', shown(key))
  end
  return p, list
end

---The prepared query of a dynamic cursor, by its key.
---@param session table
---@param key string
---@return table prepare's
function M.query(session, key)
  local p = find(session, key)
  if p.stmt.kind ~= "select" then
    E.raise("ERROR", 'prepared statement "%s" is not a cursor specification', shown(key))
  end
  return p
end

-- A prepared statement of list goes, and those written for the cursors of it.
local function forget(session, list, key)
  if not list[key] then
    return
  end
  require("flatql.cursor").unused(session, list[key])
  local names = require("flatql.cursor").forget(session, key, list[key])
  list[key] = nil
  for k, p in pairs(list) do
    if p.stmt.where and names[p.stmt.where.name] and p.stmt.where.kind == "current_of" then
      list[k] = nil
    end
  end
end

-- Preparing -----------------------------------------------------------------------------

-- The statements that are no <preparable statement>.
local NOT_PREPARABLE = {
  prepare = "PREPARE",
  execute = "EXECUTE",
  execute_immediate = "EXECUTE IMMEDIATE",
  deallocate = "DEALLOCATE PREPARE",
  declare_cursor = "DECLARE CURSOR",
  allocate_cursor = "ALLOCATE",
  open_cursor = "OPEN",
  fetch = "FETCH",
  close_cursor = "CLOSE",
  get_diagnostics = "GET DIAGNOSTICS",
  allocate_descriptor = "ALLOCATE DESCRIPTOR",
  deallocate_descriptor = "DEALLOCATE DESCRIPTOR",
  get_descriptor = "GET DESCRIPTOR",
  set_descriptor = "SET DESCRIPTOR",
  describe = "DESCRIBE",
  copy_descriptor = "COPY DESCRIPTOR",
  pipe_row = "PIPE ROW",
}

-- The one statement of a text (20.6 GR 6).
local function parse(session, text)
  if type(text) ~= "string" then
    E.raise("ERROR", "the text of a statement must be a character string")
  end
  local list = parser.parse(text, nil, true)
  if #list ~= 1 then
    E.raise("SYNTAX", "a prepared text has one statement, not %d", #list)
  elseif parser.simple_comment(text) then
    E.raise("SYNTAX", "a prepared text has no -- comment: use /* */")
  elseif NOT_PREPARABLE[list[1].kind] then
    E.raise("SYNTAX", "%s cannot be prepared", NOT_PREPARABLE[list[1].kind])
  end
  local st = list[1]
  if st.where and st.where.kind == "current_of" then
    require("flatql.cursor").positioned(session, st)
  end
  return st
end

-- The <cursor attributes> of a text (20.7): each once.
local ATTRIBUTES = {
  { "^NO%s+SCROLL%f[%W]%s*", "scroll", false },
  { "^SCROLL%f[%W]%s*", "scroll", true },
  { "^WITH%s+HOLD%f[%W]%s*", "hold", true },
  { "^WITHOUT%s+HOLD%f[%W]%s*", "hold", false },
  { "^WITH%s+RETURN%f[%W]%s*", "with_return", true },
  { "^WITHOUT%s+RETURN%f[%W]%s*", "with_return", false },
  { "^SENSITIVE%f[%W]%s*", "sensitivity", "sensitive" },
  { "^INSENSITIVE%f[%W]%s*", "sensitivity", "insensitive" },
  { "^ASENSITIVE%f[%W]%s*", "sensitivity", "asensitive" },
}

local function attributes(text)
  if type(text) ~= "string" then
    E.raise("ERROR", "the text of ATTRIBUTES must be a character string")
  end
  local rest, out = text:upper():gsub("^%s+", ""), {}
  while rest ~= "" do
    local found
    for _, a in ipairs(ATTRIBUTES) do
      local _, stop = rest:find(a[1])
      if stop and out[a[2]] == nil then
        out[a[2]], rest, found = a[3], rest:sub(stop + 1), true
        break
      end
    end
    if not found then
      E.raise("SYNTAX", 'near "%s": a cursor attribute, each once, is expected', rest)
    end
  end
  if out.sensitivity then
    out[out.sensitivity] = true
  end
  return out
end

local WRITES = { insert = true, update = true, delete = true, merge = true }

-- The statement planned, and nothing of it run.
local function plan(session, st)
  local k = st.kind
  if k == "call" then
    return nil, require("flatql.routine").typing_call(session, st)
  elseif k ~= "select" and not WRITES[k] then
    return nil
  end
  return require("flatql.alter").plan_step(session, st)
end

-- The parameters of a statement that take a value (20.6 GR 7): all of them, but one that is an
-- OUT argument of a CALL. Each { index, and of a CALL mode, position, schema, specific: its
-- routine's parameter }.
local function inputs(st, n, params, at, r)
  local out, of = {}, {}
  for k, a in ipairs(params and st.args or {}) do
    local place = at and at[k] or k
    local p = params[place]
    require("flatql.callers").each_node(a, function(node)
      if node.kind == "param" and not of[node.index] then
        of[node.index] = {
          mode = p.mode or "in",
          position = place,
          schema = r.schema,
          specific = require("flatql.routine").specific(r.row),
        }
      end
    end)
  end
  for k = 1, n do
    local x = of[k] or {}
    x.index = k
    if x.mode ~= "out" then
      out[#out + 1] = x
    end
    st.outputs = st.outputs or x.mode == "out" or x.mode == "inout" or nil -- (20.12 GR 6)
  end
  return out
end

-- What PREPARE keeps: { stmt, n = its parameters, types, inputs, box = the values of a run,
-- cache }.
-- given: the types PostgreSQL's PREPARE writes; attributes: a cursor's of it.
local function prepare(session, st, given, attrs)
  local typing = {} ---@type table
  for k, name in ipairs(given or {}) do
    local key = overload.designator(session, name)
    if not key then
      E.raise("ERROR", 'type "%s" does not exist', name)
    end
    typing[k] = { type = name, key = key }
  end
  local outer = session.typing
  session.typing = typing
  paramtype.clauses(session, st)
  if session.collation then
    require("flatql.collation").mark(session, st)
  end
  if session.charset then
    require("flatql.charset").mark(session, st)
  end
  local ok, res, params, at, r = pcall(plan, session, st)
  session.typing = outer
  if not ok then
    error(res, 0)
  end
  local n = math.max(st.nparams or 0, #(given or {}))
  local known = st.kind == "select" or WRITES[st.kind] or st.kind == "call"
  local types = {}
  for k = 1, n do
    types[k] = typing[k] or (known and paramtype.TEXT or paramtype.ANY)
  end
  require("flatql.callers").each_node(st, function(node)
    if node.kind == "param" then
      node.ptype = types[node.index]
    end
  end)
  local box = { vals = {} }
  return {
    stmt = st,
    n = n,
    types = types,
    inputs = inputs(st, n, params, at, r),
    box = box,
    cache = {},
    transforms = session.transforms,
    attributes = attrs or {},
    param = function(e)
      return box.vals[e.index] or NULL
    end,
  }
end

-- Running -------------------------------------------------------------------------------

-- A value as a parameter of a type has it (20.10 GR 6): by a CAST, but a character string of
-- any length, which the place it goes to checks. One of a predefined type becomes one of a
-- user-defined type by its TO SQL function in the group used (transform.lua). from: the designator
-- of the value's type, where it is known.
local function converted(session, v, t, from, transforms)
  local to_sql = transforms
    and not (overload.distinct(from) or T.is_row(v))
    and require("flatql.transform").input(session, transforms, t.key)
  if to_sql then
    return to_sql(v)
  end
  local key = v ~= NULL and overload.plain(session, t.key)
  return key and M.cast(session, v, paramtype.named(key)) or v
end

local function count(p, n)
  local want = #p.inputs
  if want > 0 and n == 0 then
    E.raise("ERROR", "using clause required for dynamic parameters")
  elseif n ~= want then
    E.raise(
      "ERROR",
      "using clause does not match dynamic parameter specifications: %d values for %d",
      n,
      want
    )
  end
end

-- The values as the parameters of a statement have them, by their numbers. types: the designators
-- of the values' types, where they are known.
local function convert(session, p, vals, types)
  local out = {}
  for k, v in ipairs(vals) do
    local index = p.inputs[k].index
    out[index] = converted(session, v, p.types[index], types and types[k], p.transforms)
  end
  return out
end

-- The designators of the types of USING's values, which only a transform asks for.
local function value_types(session, p, list)
  local out = {}
  for k, e in ipairs(p.transforms and list or {}) do
    local ok, t = pcall(overload.type_of, e, planner.context(session, nil, null_param))
    out[k] = ok and t or nil
  end
  return out
end

---The values of USING, a list or an SQL descriptor area's.
---@param session table
---@param p table M.query's
---@param s table the statement
---@param param fun(e: table): flatql.Value
---@return flatql.Value[]
---@return table types the designators of their types, where they are known
function M.given(session, p, s, param)
  if s.using_descriptor then
    return require("flatql.descriptor").values(session, s.using_descriptor, #p.inputs, param)
  end
  local vals = {}
  for k, e in ipairs(s.using or {}) do
    vals[k] = M.eval(session, e, param)
  end
  return vals, value_types(session, p, s.using)
end

---The types of a statement's parameters, by their numbers (paramtype.lua's), where its places tell
---them.
---@param session table
---@param st table
---@return table
function M.types_of(session, st)
  local outer, typing = session.typing, {}
  session.typing = typing
  paramtype.clauses(session, st)
  local ok = pcall(plan, session, st)
  session.typing = outer
  return ok and typing or {} -- (what it fails by it fails by when it runs)
end

---What DESCRIBE tells of a prepared statement, as the tables are now: { stmt, plan (of the rows
---it gives), inputs (with the type of each one, paramtype.lua's), outputs (the parameters a CALL
---gives) }.
---@param session table
---@param key string
---@return table
function M.described(session, key)
  local p = find(session, key)
  local outer = session.typing
  session.typing = {}
  local ok, res, params, at, r = pcall(plan, session, p.stmt)
  session.typing = outer
  if not ok then
    error(res, 0)
  end
  local out = { stmt = p.stmt, plan = res, inputs = {}, outputs = {} }
  for k, x in ipairs(inputs(p.stmt, p.n, params, at, r)) do
    x.type = p.types[x.index]
    out.inputs[k] = x
  end
  for k, x in ipairs(params or {}) do
    if x.mode and r then
      out.outputs[#out.outputs + 1] = {
        name = x.name or ("column" .. #out.outputs + 1),
        type = x.type,
        home = x.home,
        mode = x.mode,
        position = k,
        schema = r.schema,
        specific = require("flatql.routine").specific(r.row),
      }
    end
  end
  return out
end

---The parameters of a prepared query for one OPEN of its cursor.
---@param session table
---@param p table M.query's
---@param vals flatql.Value[] USING's
---@param types table? those of M.given
---@return fun(e: table): flatql.Value param
function M.bound(session, p, vals, types)
  count(p, #vals)
  vals = convert(session, p, vals, types)
  return function(e)
    return vals[e.index] or NULL
  end
end

---EXECUTE and EXECUTE IMMEDIATE: the statement they name, run by run(statement, param, cache).
---@param session table
---@param s table
---@param param function
---@param run fun(st: table, param: function, cache: table?, into: function?, groups: any): table
---@return table result
function M.execute(session, s, param, run)
  local text = s.kind == "execute_immediate" and values(session, { s.text }, param, run)[1]
  if text then
    local st = parse(session, text)
    if st.kind == "select" then
      E.raise("SYNTAX", "EXECUTE IMMEDIATE does not run a query: PREPARE it")
    elseif st.nparams > 0 then
      E.raise("SYNTAX", "EXECUTE IMMEDIATE takes no parameters: PREPARE the statement")
    end
    return run(st, null_param, nil, nil, session.transforms or false)
  end
  local key = key_of(session, s.name, param, run)
  local p, list = find(session, key), s.args or s.using or {}
  if s.using_descriptor then
    list = nil
  elseif not s.args then
    count(p, #list)
  elseif #list ~= p.n then
    E.raise("ERROR", 'wrong number of parameters for prepared statement "%s"', shown(key))
  end
  local given, from
  if list then
    given, from = values(session, list, param, run), value_types(session, p, list)
  else
    given, from = require("flatql.descriptor").values(session, s.using_descriptor, #p.inputs, param)
  end
  local vals = convert(session, p, given, from)
  local into ---@type function?
  if s.into_descriptor then
    local put = require("flatql.descriptor").into(session, s.into_descriptor, param)
    into = function(res)
      res.transforms = p.transforms
      return put(res)
    end
  end
  local saved = p.box.vals
  p.box.vals = vals
  local ok, res = pcall(run, p.stmt, p.param, p.cache, into, p.transforms or false)
  p.box.vals = saved
  if not ok then
    error(res, 0)
  end
  return res
end

---PREPARE and DEALLOCATE.
---@param session table
---@param s table
---@param param function
---@param run fun(st: table, param: function): table
---@return table result
function M.run(session, s, param, run)
  if s.kind == "prepare" then
    local key = key_of(session, s.name, param, run)
    local list = M.own(session, "prepared", key)
    local p
    if s.statement then
      if list[key] then
        E.raise("ERROR", 'prepared statement "%s" already exists', shown(key))
      end
      p = prepare(session, s.statement, s.types)
    else
      local attrs = s.attributes and attributes(values(session, { s.attributes }, param, run)[1])
      p = prepare(session, parse(session, values(session, { s.text }, param, run)[1]), nil, attrs)
    end
    forget(session, list, key)
    list[key] = p
    return { changes = 0, prepared = p.stmt }
  elseif s.all then
    require("flatql.cursor").unused(session)
    local list, keys = session.prepared or {}, {}
    for key in pairs(list) do
      keys[#keys + 1] = key
    end
    for _, key in ipairs(keys) do
      forget(session, list, key)
    end
  else
    local key = key_of(session, s.name, param, run)
    local _, list = find(session, key)
    forget(session, list, key)
  end
  return { changes = 0 }
end

return M
