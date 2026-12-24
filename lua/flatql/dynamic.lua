-- Dynamic SQL (the standard's B030 to B036; ISO/IEC 9075-2 chapter 20): PREPARE keeps the
-- statement in a text under a name, EXECUTE runs it with values for its ?, EXECUTE IMMEDIATE
-- runs a text once, DEALLOCATE PREPARE forgets one. PostgreSQL's PREPARE name AS statement,
-- EXECUTE name (values) and DEALLOCATE name are of the same statements.
--
-- The statements are the session's (session.prepared) and stay after a ROLLBACK. There are
-- three spaces of names (4.25.2): identifiers, and the values of LOCAL and of GLOBAL extended
-- names.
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

-- Names ---------------------------------------------------------------------------------

-- Values of expressions, computed as a statement of their own: run(statement, param).
local function values(list, param, run)
  local out, others = {}, {}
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

local function key_of(x, param, run)
  return key_with(x, x.value and values({ x.value }, param, run)[1])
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

local function prepared(session)
  session.prepared = session.prepared or {}
  return session.prepared
end

local function find(session, key)
  local p = prepared(session)[key]
  if not p then
    E.raise("ERROR", 'prepared statement "%s" does not exist', shown(key))
  end
  return p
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

-- A prepared statement goes, and those written for the cursors of it.
local function forget(session, key)
  local list = prepared(session)
  if not list[key] then
    return
  end
  require("flatql.cursor").unused(session, key)
  local names = require("flatql.cursor").forget(session, key)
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

-- What PREPARE keeps: { stmt, n = its parameters, types, box = the values of a run, cache }.
-- given: the types PostgreSQL's PREPARE writes; attributes: a cursor's of it.
local function prepare(session, st, given, attrs)
  local typing = {}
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
  local ok, err = pcall(plan, session, st)
  session.typing = outer
  if not ok then
    error(err, 0)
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
    box = box,
    cache = {},
    attributes = attrs or {},
    param = function(e)
      return box.vals[e.index] or NULL
    end,
  }
end

-- Running -------------------------------------------------------------------------------

-- A value as a parameter of a type has it (20.10 GR 6): by a CAST, but a character string of
-- any length, which the place it goes to checks.
local function converted(session, v, t)
  local key = v ~= NULL and overload.plain(session, t.key)
  if not key then
    return v
  end
  local name = paramtype.named(key)
  local e = { kind = "cast", expr = { kind = "literal", value = v }, type = name }
  return planner.compile(e, planner.context(session, nil, null_param)).f(nil)
end

local function count(p, n)
  if p.n > 0 and n == 0 then
    E.raise("ERROR", "using clause required for dynamic parameters")
  elseif n ~= p.n then
    E.raise(
      "ERROR",
      "using clause does not match dynamic parameter specifications: %d values for %d",
      n,
      p.n
    )
  end
end

local function convert(session, p, vals)
  for k, v in ipairs(vals) do
    vals[k] = converted(session, v, p.types[k])
  end
  return vals
end

---The parameters of a prepared query for one OPEN of its cursor.
---@param session table
---@param p table M.query's
---@param vals flatql.Value[] USING's
---@return fun(e: table): flatql.Value param
function M.bound(session, p, vals)
  count(p, #vals)
  convert(session, p, vals)
  return function(e)
    return vals[e.index] or NULL
  end
end

---EXECUTE and EXECUTE IMMEDIATE: the statement they name, run by run(statement, param, cache).
---@param session table
---@param s table
---@param param function
---@param run fun(st: table, param: function, cache: table?): table
---@return table result
function M.execute(session, s, param, run)
  if s.kind == "execute_immediate" then
    local st = parse(session, values({ s.text }, param, run)[1])
    if st.kind == "select" then
      E.raise("SYNTAX", "EXECUTE IMMEDIATE does not run a query: PREPARE it")
    elseif st.nparams > 0 then
      E.raise("SYNTAX", "EXECUTE IMMEDIATE takes no parameters: PREPARE the statement")
    end
    return run(st, null_param)
  end
  local key = key_of(s.name, param, run)
  local p, list = find(session, key), s.args or s.using or {}
  if not s.args then
    count(p, #list)
  elseif #list ~= p.n then
    E.raise("ERROR", 'wrong number of parameters for prepared statement "%s"', shown(key))
  end
  local vals = convert(session, p, values(list, param, run))
  local saved = p.box.vals
  p.box.vals = vals
  local ok, res = pcall(run, p.stmt, p.param, p.cache)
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
  local list = prepared(session)
  if s.kind == "prepare" then
    local key = key_of(s.name, param, run)
    local p
    if s.statement then
      if list[key] then
        E.raise("ERROR", 'prepared statement "%s" already exists', shown(key))
      end
      p = prepare(session, s.statement, s.types)
    else
      local attrs = s.attributes and attributes(values({ s.attributes }, param, run)[1])
      p = prepare(session, parse(session, values({ s.text }, param, run)[1]), nil, attrs)
    end
    forget(session, key)
    list[key] = p
  elseif s.all then
    require("flatql.cursor").unused(session)
    local keys = {}
    for key in pairs(list) do
      keys[#keys + 1] = key
    end
    for _, key in ipairs(keys) do
      forget(session, key)
    end
  else
    local key = key_of(s.name, param, run)
    find(session, key)
    forget(session, key)
  end
  return { changes = 0 }
end

return M
