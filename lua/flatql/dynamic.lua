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

-- The key of a name (parser.lua: { name } or { value, scope? }) and what messages call it.
local function key_of(x, param, run)
  if x.name then
    return "=" .. x.name:lower(), x.name
  end
  local v = values({ x.value }, param, run)[1]
  local text = type(v) == "string" and v:match("^ *(.-) *$") or ""
  local quoted = text:match('^"(.+)"$')
  if quoted and not quoted:gsub('""', ""):find('"', 1, true) then
    text = quoted:gsub('""', '"')
  elseif not text:find("^[%a_\128-\255][%w_$\128-\255]*$") then
    E.raise("ERROR", 'invalid SQL statement identifier "%s"', text)
  end
  return (x.scope or "local") .. " " .. text:lower(), text
end

local function prepared(session)
  session.prepared = session.prepared or {}
  return session.prepared
end

local function find(session, x, param, run)
  local key, name = key_of(x, param, run)
  local p = prepared(session)[key]
  if not p then
    E.raise("ERROR", 'prepared statement "%s" does not exist', name)
  end
  return p, key, name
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
local function parse(text)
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
  return list[1]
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
-- given: the types PostgreSQL's PREPARE writes.
local function prepare(session, st, given)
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

local function bind(session, p, name, list, s, param, run)
  if s.args then
    if #list ~= p.n then
      E.raise("ERROR", 'wrong number of parameters for prepared statement "%s"', name)
    end
  elseif p.n > 0 and #list == 0 then
    E.raise("ERROR", "using clause required for dynamic parameters")
  elseif #list ~= p.n then
    E.raise(
      "ERROR",
      "using clause does not match dynamic parameter specifications: %d values for %d",
      #list,
      p.n
    )
  end
  local vals = values(list, param, run)
  for k, v in ipairs(vals) do
    vals[k] = converted(session, v, p.types[k])
  end
  return vals
end

---EXECUTE and EXECUTE IMMEDIATE: the statement they name, run by run(statement, param, cache).
---@param session table
---@param s table
---@param param function
---@param run fun(st: table, param: function, cache: table?): table
---@return table result
function M.execute(session, s, param, run)
  if s.kind == "execute_immediate" then
    local st = parse(values({ s.text }, param, run)[1])
    if st.kind == "select" then
      E.raise("SYNTAX", "EXECUTE IMMEDIATE does not run a query: PREPARE it")
    elseif st.nparams > 0 then
      E.raise("SYNTAX", "EXECUTE IMMEDIATE takes no parameters: PREPARE the statement")
    end
    return run(st, null_param)
  end
  local p, _, name = find(session, s.name, param, run)
  local vals = bind(session, p, name, s.args or s.using or {}, s, param, run)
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
    local key, name = key_of(s.name, param, run)
    if s.statement then
      if list[key] then
        E.raise("ERROR", 'prepared statement "%s" already exists', name)
      end
      list[key] = prepare(session, s.statement, s.types)
    else
      list[key] = prepare(session, parse(values({ s.text }, param, run)[1]))
    end
  elseif s.all then
    session.prepared = nil
  else
    local _, key = find(session, s.name, param, run)
    list[key] = nil
  end
  return { changes = 0 }
end

return M
