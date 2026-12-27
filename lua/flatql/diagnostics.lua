-- GET DIAGNOSTICS (the standard's F120 to F124, T511; ISO/IEC 9075-2 4.31, 23.1): what the
-- last statement of a procedure's body did, into its OUT and INOUT parameters.
--
-- A CALL has a diagnostics area (session.diagnostics, the innermost CALL's; outer: the one it
-- is in), which routine.lua run fills after each statement but GET DIAGNOSTICS. There are no
-- exception handlers, so the statement succeeded: its conditions are "no data", warnings, or
-- else success, and the items about errors are empty. Outside a CALL nothing is kept.
local E = require("flatql.error")
local T = require("flatql.types")
local U8 = require("flatql.utf8util")

local lower = string.lower
local NULL = T.NULL

local M = {}

-- The conditions an area keeps of a statement without DIAGNOSTICS SIZE (the standard leaves
-- the number open).
M.SIZE = 100

-- Table 30's items and Table 31's, in the standard's order (ALL's here).
local STATEMENT_ITEMS = [[NUMBER MORE COMMAND_FUNCTION COMMAND_FUNCTION_CODE DYNAMIC_FUNCTION
  DYNAMIC_FUNCTION_CODE ROW_COUNT TRANSACTIONS_COMMITTED TRANSACTIONS_ROLLED_BACK
  TRANSACTION_ACTIVE]]
local CONDITION_ITEMS = [[CATALOG_NAME CLASS_ORIGIN COLUMN_NAME CONDITION_NUMBER CONNECTION_NAME
  CONSTRAINT_CATALOG CONSTRAINT_NAME CONSTRAINT_SCHEMA CURSOR_NAME MESSAGE_LENGTH
  MESSAGE_OCTET_LENGTH MESSAGE_TEXT PARAMETER_MODE PARAMETER_NAME
  PARAMETER_ORDINAL_POSITION RETURNED_SQLSTATE ROUTINE_CATALOG ROUTINE_NAME ROUTINE_SCHEMA
  SCHEMA_NAME SERVER_NAME SPECIFIC_NAME SUBCLASS_ORIGIN TABLE_NAME TRIGGER_CATALOG
  TRIGGER_NAME TRIGGER_SCHEMA]]

local function items(text)
  local list = {}
  for name in text:gmatch("%S+") do
    list[#list + 1], list[name] = name, true
  end
  return list
end
local STATEMENT, CONDITION = items(STATEMENT_ITEMS), items(CONDITION_ITEMS)

---Whether a word names an item (the parser's): of a condition, else of the statement.
---@param word string in upper case
---@param condition boolean
---@return boolean
function M.is_item(word, condition)
  return (condition and CONDITION or STATEMENT)[word] == true
end

-- Table 32: COMMAND_FUNCTION and its code, by the statement's kind.
local COMMANDS = {
  insert = { "INSERT", 50 },
  update = { "UPDATE WHERE", 82 },
  delete = { "DELETE WHERE", 19 },
  merge = { "MERGE", 128 },
  select = { "SELECT", 21 },
  set_variable = { "ASSIGNMENT", 5 },
  ["if"] = { "IF", 88 },
  ["while"] = { "WHILE", 97 },
  call = { "CALL", 7 },
  open_cursor = { "OPEN", 53 },
  fetch = { "FETCH", 45 },
  close_cursor = { "CLOSE CURSOR", 9 },
  savepoint = { "SAVEPOINT", 63 },
  release = { "RELEASE SAVEPOINT", 57 },
  rollback_to = { "ROLLBACK WORK", 62 },
  allocate_cursor = { "ALLOCATE CURSOR", 1 },
  prepare = { "PREPARE", 56 },
  execute = { "EXECUTE", 44 },
  execute_immediate = { "EXECUTE IMMEDIATE", 43 },
  deallocate = { "DEALLOCATE PREPARE", 16 },
  allocate_descriptor = { "ALLOCATE DESCRIPTOR", 2 },
  deallocate_descriptor = { "DEALLOCATE DESCRIPTOR", 15 },
  get_descriptor = { "GET DESCRIPTOR", 47 },
  set_descriptor = { "SET DESCRIPTOR", 70 },
  describe = { "DESCRIBE", 20 },
  copy_descriptor = { "COPY DESCRIPTOR", 0 }, -- (the standard's codes of these are not known here)
  pipe_row = { "PIPE ROW", 0 },
}
-- The same of a cursor of a prepared statement.
local DYNAMIC = {
  open_cursor = { "DYNAMIC OPEN", 40 },
  fetch = { "DYNAMIC FETCH", 39 },
  close_cursor = { "DYNAMIC CLOSE", 37 },
  update = { "DYNAMIC UPDATE CURSOR", 42 },
  delete = { "DYNAMIC DELETE CURSOR", 38 },
}
local WRITES = { insert = true, update = true, delete = true, merge = true }
local POSITIONED = { update = { "UPDATE CURSOR", 81 }, delete = { "DELETE CURSOR", 18 } }

-- The rest of Table 32's, for a prepared statement (DESCRIBE's DYNAMIC_FUNCTION, 20.9 GR 6 c).
local OTHERS = {
  alter_domain = { "ALTER DOMAIN", 3 },
  alter_sequence = { "ALTER SEQUENCE", 134 },
  alter_table = { "ALTER TABLE", 4 },
  create_assertion = { "CREATE ASSERTION", 6 },
  create_charset = { "CREATE CHARACTER SET", 8 },
  create_collation = { "CREATE COLLATION", 10 },
  commit = { "COMMIT WORK", 11 },
  create_domain = { "CREATE DOMAIN", 23 },
  drop_assertion = { "DROP ASSERTION", 24 },
  drop_charset = { "DROP CHARACTER SET", 25 },
  create_translation = { "CREATE TRANSLATION", 79 },
  drop_translation = { "DROP TRANSLATION", 33 },
  drop_collation = { "DROP COLLATION", 26 },
  alter_type = { "ALTER TYPE", 60 },
  drop_type = { "DROP TYPE", 35 },
  drop_domain = { "DROP DOMAIN", 27 },
  drop_routine = { "DROP ROUTINE", 30 },
  drop_schema = { "DROP SCHEMA", 31 },
  drop_sequence = { "DROP SEQUENCE", 135 },
  drop_table = { "DROP TABLE", 32 },
  drop_trigger = { "DROP TRIGGER", 34 },
  drop_cast = { "DROP CAST", 78 },
  drop_ordering = { "DROP ORDERING", 115 },
  drop_transform = { "DROP TRANSFORM", 116 },
  alter_transform = { "ALTER TRANSFORM", 127 },
  drop_view = { "DROP VIEW", 36 },
  rollback = { "ROLLBACK WORK", 62 },
  create_schema = { "CREATE SCHEMA", 64 },
  create_routine = { "CREATE ROUTINE", 14 },
  create_sequence = { "CREATE SEQUENCE", 133 },
  set_constraints = { "SET CONSTRAINT", 68 },
  begin = { "START TRANSACTION", 111 },
  create_table = { "CREATE TABLE", 77 },
  create_trigger = { "CREATE TRIGGER", 80 },
  truncate = { "TRUNCATE TABLE", 139 },
  create_cast = { "CREATE CAST", 52 },
  create_ordering = { "CREATE ORDERING", 114 },
  create_transform = { "CREATE TRANSFORM", 117 },
  create_type = { "CREATE TYPE", 83 },
  create_view = { "CREATE VIEW", 84 },
}

---What Table 32 calls a prepared statement, and its code: none ("", 0) for one it has not.
---@param st table
---@return table { identifier, code }
function M.prepared(st)
  local k = st.kind
  if st.where and st.where.kind == "current_of" then
    local update = k == "update"
    return { "PREPARABLE DYNAMIC " .. k:upper() .. " CURSOR", update and 55 or 54 }
  elseif k == "select" then
    return { "SELECT CURSOR", 85 } -- (a <dynamic select statement>)
  end
  return COMMANDS[k] or OTHERS[k] or { "", 0 }
end

---A CALL begins: its area, empty.
---@param session table
---@param routine table { name, specific, schema }
function M.enter(session, routine)
  session.diagnostics = { outer = session.diagnostics, routine = routine, warnings = {} }
end

---A CALL ends.
---@param session table
function M.leave(session)
  session.diagnostics = session.diagnostics.outer
end

---A warning event (declare.notify): a condition of the statement that runs in each CALL it
---is in, raised by the innermost's.
---@param session table
---@param message string
function M.warned(session, message)
  local area = session.diagnostics
  local too_many = message:find("^attempt to return too many result sets")
  local few_items = message:find("^insufficient item descriptor areas")
  local unmapped = message:find("^column cannot be mapped to XML")
  local state = too_many and "0100E" or few_items and "01005" or unmapped and "01010" or "01000"
  local condition = { state = state, message = message, routine = area.routine }
  while area do
    area.warnings[#area.warnings + 1] = condition
    area = area.outer
  end
end

---A statement of the body begins: the area is emptied.
---@param session table
function M.begin(session)
  session.diagnostics.warnings = {}
end

---An IF or a WHILE starts, or a turn of one: what ran before it is no longer known (9075-2 13.4
---GR 5; PostgreSQL's keep it).
---@param session table
function M.emptied(session)
  local area = session.diagnostics
  M.begin(session)
  area.command, area.dynamic, area.rows, area.conditions, area.more = nil, nil, 0, {}, false
end

---It has ended, successfully.
---@param session table
---@param st table
---@param res table its result
---@param prepared table? the statement it prepared or executed
---@param dynamic boolean? it is of a prepared statement's cursor
function M.done(session, st, res, prepared, dynamic)
  local area = session.diagnostics
  local k = st.kind
  local positioned = st.where and st.where.kind == "current_of"
  area.command = dynamic and DYNAMIC[k] or positioned and POSITIONED[k] or COMMANDS[k]
  area.dynamic = prepared and M.prepared(prepared) or nil
  if prepared and k ~= "prepare" then
    k = prepared.kind
    if k == "select" then -- (a <dynamic single row select statement>)
      area.dynamic = COMMANDS.select
    end
  end
  local reads = k == "select" or k == "fetch" or k == "get_descriptor"
  area.rows = reads and #(res.rows or {}) or k ~= "call" and res.changes or 0
  -- The first condition is the SQLSTATE's: "no data" goes before a warning (4.30.2).
  local all = {}
  if area.rows == 0 and (reads or WRITES[k]) then
    all[1] = { state = "02000", message = "no data" }
  end
  for _, c in ipairs(area.warnings) do
    all[#all + 1] = c
  end
  if not all[1] then
    all[1] = { state = "00000", message = "successful completion" }
  end
  area.conditions, area.more = all, false
  for n = #all, (session.diagnostics_size or M.SIZE) + 1, -1 do
    all[n], area.more = nil, true
  end
end

local function statement_values(area)
  local command, dynamic = area.command or { "", 0 }, area.dynamic or { "", 0 }
  return {
    NUMBER = #(area.conditions or {}),
    MORE = area.more and "Y" or "N",
    COMMAND_FUNCTION = command[1],
    COMMAND_FUNCTION_CODE = command[2],
    DYNAMIC_FUNCTION = dynamic[1],
    DYNAMIC_FUNCTION_CODE = dynamic[2],
    ROW_COUNT = area.rows or 0,
    -- A body has no COMMIT, and a CALL is in a transaction.
    TRANSACTIONS_COMMITTED = 0,
    TRANSACTIONS_ROLLED_BACK = 0,
    TRANSACTION_ACTIVE = 1,
  }
end

local function condition_values(area, n)
  local c = type(n) == "number" and (area.conditions or {})[n] or nil
  if not c then
    E.raise("ERROR", "invalid condition number")
  end
  ---@cast c table
  local r = c.routine
  return {
    CLASS_ORIGIN = "ISO 9075",
    SUBCLASS_ORIGIN = "ISO 9075",
    CONDITION_NUMBER = n,
    RETURNED_SQLSTATE = c.state,
    MESSAGE_TEXT = c.message,
    MESSAGE_LENGTH = U8.length(c.message),
    MESSAGE_OCTET_LENGTH = #c.message,
    PARAMETER_ORDINAL_POSITION = 0,
    ROUTINE_CATALOG = r and "flatql",
    ROUTINE_SCHEMA = r and r.schema,
    ROUTINE_NAME = r and r.name,
    SPECIFIC_NAME = r and r.specific,
  }
end

-- ALL's text (23.1 GR 6): NAME = value;NAME = value, without the empty ones.
local function all_text(area, what, n)
  local out = {}
  local function add(list, values, but)
    for _, name in ipairs(list) do
      local v = values[name]
      if v and v ~= "" and name ~= but then
        out[#out + 1] = name .. " = " .. (type(v) == "number" and ("%d"):format(v) or v)
      end
    end
  end
  if what ~= "condition" then
    add(STATEMENT, statement_values(area))
  end
  if n then
    add(CONDITION, condition_values(area, n), "CONDITION_NUMBER")
  elseif what ~= "statement" then
    for k in ipairs(area.conditions or {}) do
      out[#out + 1] = "CONDITION_NUMBER = " .. k
      add(CONDITION, condition_values(area, k), "CONDITION_NUMBER")
    end
  end
  return table.concat(out, ";")
end

-- The parameter, or the variable, a target names (what: the statement assigning to it): its
-- number. The last of a name is the variable, which hides the parameter but as name.p.
local function target(name, params, x, what)
  if x.qualifier and lower(x.qualifier) ~= lower(name) then
    E.raise("ERROR", "no such parameter: %s.%s", x.qualifier, x.target)
  end
  local from, to, step = #params, 1, -1
  if x.qualifier then
    from, to, step = 1, #params, 1
  end
  for k = from, to, step do
    local p = params[k]
    if p.name and lower(p.name) == lower(x.target) then
      if not p.mode then
        E.raise("ERROR", "%s cannot assign to %s: it is an IN parameter", what, p.name)
      end
      return k
    end
  end
  E.raise("ERROR", "no such parameter: %s", x.target)
end

M.target = target

---Check a statement's targets (CREATE PROCEDURE).
---@param st table parser get_diagnostics
---@param name string the procedure's
---@param params table[]
function M.check(st, name, params)
  for _, x in ipairs(st.items) do
    local p = params[target(name, params, x, "GET DIAGNOSTICS")]
    if x.item == "ALL" and T.affinity(p.type) ~= "TEXT" then
      E.raise("ERROR", "the target of ALL must be of a character type")
    end
  end
end

-- A value as a parameter has it (9.1, retrieval assignment): a text too long is cut,
-- with a warning; another value that does not fit is an error.
local function assigned(session, p, v)
  local planner = require("flatql.planner")
  local cx = planner.context(session, nil, function()
    return NULL
  end)
  local function cast(assign)
    local e = { kind = "cast", expr = { kind = "literal", value = v }, type = p.type }
    e.assign, e.home = assign, p.home
    return planner.compile(e, cx).f(nil)
  end
  if type(v) ~= "string" then
    return cast(true)
  end
  local out = cast(nil)
  if type(out) == "string" and U8.length(out) < U8.length(v) then
    local declare = require("flatql.declare")
    declare.notify(session, "warning", "string data, right truncation: parameter %s", p.name)
  end
  return out
end

M.assigned = assigned

---Run GET DIAGNOSTICS in the innermost CALL.
---@param session table
---@param st table
---@param name string the procedure's
---@param params table[]
---@param vals table their values, in the CALL's frame
function M.get(session, st, name, params, vals)
  local area = session.diagnostics
  local n
  if st.number then
    local planner = require("flatql.planner")
    local cx = planner.context(session, nil, function()
      return NULL
    end)
    n = planner.compile(st.number, cx).f(nil)
  end
  local values
  if st.what == "condition" and st.items[1].item ~= "ALL" then
    values = condition_values(area, n)
  else
    values = statement_values(area)
  end
  local got = {}
  for i, x in ipairs(st.items) do
    local v = x.item == "ALL" and all_text(area, st.what, st.number and (n or 0))
      or values[x.item]
      or ""
    local k = target(name, params, x, "GET DIAGNOSTICS")
    got[i] = { k, assigned(session, params[k], v) }
  end
  for _, g in ipairs(got) do
    vals[g[1]] = g[2]
  end
end

return M
