-- SQL/MED (ISO/IEC 9075-9) as PostgreSQL has it (commands/foreigncmds.c): foreign-data
-- wrappers, servers and user mappings, rows of the system tables foreign_data_wrappers,
-- foreign_servers and user_mappings of the current database's unit. A wrapper names its
-- handler and validator: modules of the kind fdw (realm:fdw_routine), built in or an enabled
-- extension's. Options are { { name, value } } in order, stored as a JSON object.
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local declare = require("flatql.declare")
local jsonvalue = require("flatql.jsonvalue")

local NULL = T.NULL
local lower = catalog.lower

local M = {}

-- Options ----------------------------------------------------------------------------

---Options from their stored text (a JSON object; NULL: none).
---@param text any
---@return table[]
function M.decode(text)
  local out = {}
  if text == NULL or text == nil then
    return out
  end
  local tree = jsonvalue.parse(tostring(text))
  if not (tree and tree.t == "o") then
    return out
  end
  for _, k in ipairs(tree.keys) do
    local v = tree.map[k]
    out[#out + 1] = { k, v.t == "s" and v.v or jsonvalue.encode(v) }
  end
  return out
end

---Options as stored: a JSON object in their order, NULL when there are none.
---@param list table[]
---@return any
function M.encode(list)
  if #list == 0 then
    return NULL
  end
  local parts = {}
  for i, o in ipairs(list) do
    parts[i] = jsonvalue.quote(o[1]) .. ": " .. jsonvalue.quote(o[2])
  end
  return "{" .. table.concat(parts, ", ") .. "}"
end

---Options as a Lua table, name -> value (a wrapper's ctx).
---@param list table[]
---@return table<string, string>
function M.map(list)
  local out = {}
  for _, o in ipairs(list) do
    out[o[1]] = o[2]
  end
  return out
end

-- A statement's options applied to a list (foreigncmds.c transformGenericOptions): ADD
-- (also CREATE's) of one there is `provided more than once`, SET or DROP of one not there
-- `not found`.
local function apply(list, given)
  local out = {}
  for i, o in ipairs(list) do
    out[i] = o
  end
  for _, g in ipairs(given or {}) do
    local at
    for i, o in ipairs(out) do
      if o[1] == g.name then
        at = i
        break
      end
    end
    local op = g.op or "add"
    if op == "drop" then
      if not at then
        E.raise("ERROR", 'option "%s" not found', g.name)
      end
      table.remove(out, at)
    elseif op == "set" then
      if not at then
        E.raise("ERROR", 'option "%s" not found', g.name)
      end
      out[at] = { g.name, g.value }
    else
      if at then
        E.raise("ERROR", 'option "%s" provided more than once', g.name)
      end
      out[#out + 1] = { g.name, g.value }
    end
  end
  return out
end
M.apply = apply

-- Levenshtein distance (varlena.c varstr_levenshtein, each edit costing 1).
local function distance(a, b)
  local prev = {}
  for j = 0, #b do
    prev[j] = j
  end
  for i = 1, #a do
    local cur = { [0] = i }
    for j = 1, #b do
      local cost = a:byte(i) == b:byte(j) and 0 or 1
      cur[j] = math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
    end
    prev = cur
  end
  return prev[#b]
end

---PostgreSQL's error for an option a context does not have (file_fdw.c:225): `invalid
---option "x"`, with its hint appended: the closest valid name (varlena.c
---updateClosestMatch: at most 4 edits and half the name's length), or that there are none.
---@param name string
---@param valid string[]
function M.invalid(name, valid)
  if #valid == 0 then
    E.raise("ERROR", 'invalid option "%s"; there are no valid options in this context', name)
  end
  local best, min_d
  for _, v in ipairs(valid) do
    if name ~= "" and v ~= "" then
      local d = distance(name, v)
      if d <= 4 and d <= math.floor(#name / 2) and (not min_d or d < min_d) then
        best, min_d = v, d
      end
    end
  end
  if best then
    E.raise("ERROR", 'invalid option "%s"; perhaps you meant the option "%s"', name, best)
  end
  E.raise("ERROR", 'invalid option "%s"', name)
end

---PostgreSQL's boolean option (defGetBoolean): true, false, on, off, 1, 0, yes, no.
---@param name string
---@param value string
---@return boolean
function M.boolean(name, value)
  local v = lower(value)
  if v == "true" or v == "on" or v == "1" or v == "yes" or v == "t" or v == "y" then
    return true
  elseif v == "false" or v == "off" or v == "0" or v == "no" or v == "f" or v == "n" then
    return false
  end
  E.raise("ERROR", "%s requires a Boolean value", name)
  return false
end

-- The fdw module a wrapper names, or PG's errors (foreigncmds.c lookup_fdw_handler_func,
-- lookup_fdw_validator_func): a handler has scan, a validator validate.
local function fdw_module(realm, name, what)
  local d = realm:fdw_routine(name)
  if not d then
    E.raise("ERROR", "function %s() does not exist", name)
  elseif what == "handler" and type(d.scan) ~= "function" then
    E.raise("ERROR", "function %s must return type fdw_handler", name)
  elseif what == "validator" and type(d.validate) ~= "function" then
    E.raise("ERROR", "function %s is not a foreign-data wrapper validator", name)
  end
  return d
end

---Check options with a wrapper's validator (none: any option is taken, as in PG).
---@param realm table
---@param validator any the wrapper's validator's name, or NULL
---@param list table[]
---@param context string wrapper, server, user mapping, foreign table or column
function M.validate(realm, validator, list, context)
  if validator == NULL or validator == nil then
    return
  end
  local d = fdw_module(realm, tostring(validator), "validator")
  d.validate(list, context, {
    realm = realm,
    invalid = M.invalid,
    boolean = M.boolean,
    map = M.map(list),
  })
end

-- The catalog ----------------------------------------------------------------------------

-- The unit the statements act on: the current database's (as CREATE EXTENSION's).
local function unit(session)
  local dbs = session.dbs
  if dbs.readonly or dbs:readonly_schema(dbs.current) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  return (dbs:unit_of(dbs.current))
end
M.unit = unit

local function find(rows, col, name, col2, name2)
  for i, r in ipairs(rows) do
    if
      type(r[col]) == "string"
      and lower(r[col]) == lower(name)
      and (not col2 or type(r[col2]) == "string" and lower(r[col2]) == lower(name2))
    then
      return r, i
    end
  end
  return nil
end

local function copy_rows(rows)
  local out = {}
  for i, r in ipairs(rows) do
    out[i] = r
  end
  return out
end

-- Replace a system table's rows, undone with the transaction.
local function set_rows(session, d, t, rows)
  session.journal:push(d.catalog:set_rows(t, rows))
end

---A wrapper's row by name: { fdwname, fdwhandler, fdwvalidator, fdwoptions }, or nil.
---@param d table the unit's databases
---@param name string
---@return table?
function M.wrapper(d, name)
  return (find(d.catalog:rows_of("foreign_data_wrappers"), 1, name))
end

---A server's row by name: { srvname, srvfdw, srvtype, srvversion, srvoptions }, or nil.
---@param d table
---@param name string
---@return table?
function M.server(d, name)
  return (find(d.catalog:rows_of("foreign_servers"), 1, name))
end

---The user mapping that applies to the handle's user on a server: its own
---(current_user), else PUBLIC's (foreign.c GetUserMapping), or nil.
---@param d table
---@param server string
---@return table?
function M.user_mapping(d, server)
  local rows = d.catalog:rows_of("user_mappings")
  return find(rows, 1, "current_user", 2, server) or find(rows, 1, "public", 2, server)
end

local function wrapper_of(d, name)
  local w = M.wrapper(d, name)
  if not w then
    E.raise("ERROR", 'foreign-data wrapper "%s" does not exist', name)
  end
  return w
end

local function server_of(d, name)
  local s = M.server(d, name)
  if not s then
    E.raise("ERROR", 'server "%s" does not exist', name)
  end
  return s
end

-- How PG names a user mapping's user in its messages.
local function user_label(user)
  return user == "current_user" and "current_user" or user
end

-- A role named: flatql has one user, the handle's (acl.c get_role_oid's error).
local function check_user(user)
  if user ~= "public" and user ~= "current_user" then
    E.raise("ERROR", 'role "%s" does not exist', user)
  end
end

-- The objects that depend on a wrapper or a server (dependency.c), for DROP: servers,
-- user mappings, foreign tables (by the hook M.tables_of, set by the foreign tables).
local function dependents(d, kind, name)
  local out = {}
  local function server_deps(srv)
    for _, um in ipairs(d.catalog:rows_of("user_mappings")) do
      if type(um[2]) == "string" and lower(um[2]) == lower(srv) then
        out[#out + 1] = {
          kind = "user_mapping",
          row = um,
          label = ("user mapping for %s on server %s"):format(user_label(um[1]), um[2]),
        }
      end
    end
    for _, t in ipairs(M.tables_of and M.tables_of(d, srv) or {}) do
      out[#out + 1] = t
    end
  end
  if kind == "wrapper" then
    for _, s in ipairs(d.catalog:rows_of("foreign_servers")) do
      if type(s[2]) == "string" and lower(s[2]) == lower(name) then
        out[#out + 1] = { kind = "server", row = s, label = "server " .. s[1] }
        server_deps(s[1])
      end
    end
  else
    server_deps(name)
  end
  return out
end

-- DROP of what has dependents: PG's error without CASCADE; with it, its notice and the
-- dependents dropped (dependency.c reportDependentObjects).
local function cascade(session, d, what, deps, s)
  if #deps == 0 then
    return
  end
  if not s.cascade then
    E.raise("ERROR", "cannot drop %s because other objects depend on it", what)
  end
  if #deps == 1 then
    declare.notify(session, "notice", "drop cascades to %s", deps[1].label)
  else
    declare.notify(session, "notice", "drop cascades to %d other objects", #deps)
  end
  local gone = {}
  for _, x in ipairs(deps) do
    if x.drop then
      x.drop(session)
    else
      gone[x.row] = true
    end
  end
  for _, t in ipairs({ "foreign_servers", "user_mappings" }) do
    local kept = {}
    for _, r in ipairs(d.catalog:rows_of(t)) do
      if not gone[r] then
        kept[#kept + 1] = r
      end
    end
    if #kept ~= #d.catalog:rows_of(t) then
      set_rows(session, d, t, kept)
    end
  end
end

---Check the rows of hand-edited .flatql/ files (databases.lua M.validate): names, a
---server's wrapper, a mapping's server and user, options a JSON object of strings.
---fail(table, row, fmt, ...) raises.
---@param r table<string, table[]> the catalog's rows
---@param fail function
function M.check(r, fail)
  local function options(t, row, v, what)
    if v == NULL or v == nil then
      return
    end
    local tree = type(v) == "string" and jsonvalue.parse(v) or nil
    local ok = tree ~= nil and tree.t == "o"
    if tree and ok then
      for _, k in ipairs(tree.keys) do
        local node = tree.map[k]
        ok = ok and node ~= nil and node.t == "s"
      end
    end
    if not ok then
      fail(t, row, "the options of %s are not a JSON object of strings", what)
    end
  end
  local function names(t, label)
    local seen = {}
    for _, row in ipairs(r[t]) do
      if type(row[1]) ~= "string" or row[1] == "" then
        fail(t, row, "a %s needs its name", label)
      elseif seen[lower(row[1])] then
        fail(t, row, "%s %s is recorded twice", label, row[1])
      end
      seen[lower(row[1])] = true
    end
    return seen
  end
  local wrappers = names("foreign_data_wrappers", "foreign-data wrapper")
  for _, row in ipairs(r.foreign_data_wrappers) do
    for i = 2, 3 do
      if row[i] ~= NULL and type(row[i]) ~= "string" then
        fail("foreign_data_wrappers", row, "the handler and validator of %s are names", row[1])
      end
    end
    options("foreign_data_wrappers", row, row[4], row[1])
  end
  local servers = names("foreign_servers", "server")
  for _, row in ipairs(r.foreign_servers) do
    if type(row[2]) ~= "string" or not wrappers[lower(row[2])] then
      fail(
        "foreign_servers",
        row,
        "server %s needs a wrapper foreign_data_wrappers.json records",
        row[1]
      )
    end
    options("foreign_servers", row, row[5], row[1])
  end
  local seen = {}
  for _, row in ipairs(r.user_mappings) do
    local user, srv = row[1], row[2]
    if user ~= "public" and user ~= "current_user" then
      fail("user_mappings", row, "the user of a user mapping is public or current_user")
    elseif type(srv) ~= "string" or not servers[lower(srv)] then
      fail("user_mappings", row, "a user mapping needs a server foreign_servers.json records")
    end
    local key = user .. "\0" .. lower(srv)
    if seen[key] then
      fail("user_mappings", row, "the user mapping for %s on %s is recorded twice", user, srv)
    end
    seen[key] = true
    options("user_mappings", row, row[3], "a user mapping")
  end
end

-- Statements --------------------------------------------------------------------------

local function create_fdw(session, s)
  local d = unit(session)
  if M.wrapper(d, s.name) then
    E.raise("ERROR", 'foreign-data wrapper "%s" already exists', s.name)
  end
  local realm = d.realm
  if s.handler then
    fdw_module(realm, s.handler, "handler")
  end
  if s.validator then
    fdw_module(realm, s.validator, "validator")
  end
  local list = apply({}, s.options)
  M.validate(realm, s.validator or NULL, list, "wrapper")
  local rows = copy_rows(d.catalog:rows_of("foreign_data_wrappers"))
  rows[#rows + 1] = { s.name, s.handler or NULL, s.validator or NULL, M.encode(list) }
  set_rows(session, d, "foreign_data_wrappers", rows)
end

local function alter_fdw(session, s)
  local d = unit(session)
  local w = wrapper_of(d, s.name)
  local new = { w[1], w[2], w[3], w[4] }
  if s.rename then
    if M.wrapper(d, s.rename) then
      E.raise("ERROR", 'foreign-data wrapper "%s" already exists', s.rename)
    end
    new[1] = s.rename
    for _, srv in ipairs(d.catalog:rows_of("foreign_servers")) do
      if type(srv[2]) == "string" and lower(srv[2]) == lower(w[1]) then
        local rows = copy_rows(d.catalog:rows_of("foreign_servers"))
        for i, r in ipairs(rows) do
          if r == srv then
            rows[i] = { r[1], s.rename, r[3], r[4], r[5] }
          end
        end
        set_rows(session, d, "foreign_servers", rows)
      end
    end
  else
    local realm = d.realm
    if s.handler ~= nil then
      if s.handler then
        fdw_module(realm, s.handler, "handler")
      end
      new[2] = s.handler or NULL
      declare.notify(
        session,
        "warning",
        "changing the foreign-data wrapper handler can change behavior of existing foreign "
          .. "tables"
      )
    end
    if s.validator ~= nil then
      if s.validator then
        fdw_module(realm, s.validator, "validator")
        declare.notify(
          session,
          "warning",
          "changing the foreign-data wrapper validator can cause the options for dependent "
            .. "objects to become invalid"
        )
      end
      new[3] = s.validator or NULL
    end
    if s.options then
      local list = apply(M.decode(w[4]), s.options)
      M.validate(realm, new[3], list, "wrapper")
      new[4] = M.encode(list)
    end
  end
  local rows = copy_rows(d.catalog:rows_of("foreign_data_wrappers"))
  for i, r in ipairs(rows) do
    if r == w then
      rows[i] = new
    end
  end
  set_rows(session, d, "foreign_data_wrappers", rows)
end

local function drop_fdw(session, s)
  local d = unit(session)
  for _, name in ipairs(s.names) do
    local w = M.wrapper(d, name)
    if not w then
      if not s.if_exists then
        E.raise("ERROR", 'foreign-data wrapper "%s" does not exist', name)
      end
      declare.notify(session, "notice", 'foreign-data wrapper "%s" does not exist, skipping', name)
    else
      cascade(session, d, "foreign-data wrapper " .. w[1], dependents(d, "wrapper", w[1]), s)
      local rows = {}
      for _, r in ipairs(d.catalog:rows_of("foreign_data_wrappers")) do
        if r ~= w then
          rows[#rows + 1] = r
        end
      end
      set_rows(session, d, "foreign_data_wrappers", rows)
    end
  end
end

local function create_server(session, s)
  local d = unit(session)
  if M.server(d, s.name) then
    if s.if_not_exists then
      declare.notify(session, "notice", 'server "%s" already exists, skipping', s.name)
      return
    end
    E.raise("ERROR", 'server "%s" already exists', s.name)
  end
  local w = wrapper_of(d, s.fdw)
  local list = apply({}, s.options)
  M.validate(d.realm, w[3], list, "server")
  local rows = copy_rows(d.catalog:rows_of("foreign_servers"))
  rows[#rows + 1] = { s.name, w[1], s.type or NULL, s.version or NULL, M.encode(list) }
  set_rows(session, d, "foreign_servers", rows)
end

local function alter_server(session, s)
  local d = unit(session)
  local srv = server_of(d, s.name)
  local new = { srv[1], srv[2], srv[3], srv[4], srv[5] }
  if s.rename then
    if M.server(d, s.rename) then
      E.raise("ERROR", 'server "%s" already exists', s.rename)
    end
    new[1] = s.rename
    local ums = copy_rows(d.catalog:rows_of("user_mappings"))
    local changed = false
    for i, r in ipairs(ums) do
      if type(r[2]) == "string" and lower(r[2]) == lower(srv[1]) then
        ums[i] = { r[1], s.rename, r[3] }
        changed = true
      end
    end
    if changed then
      set_rows(session, d, "user_mappings", ums)
    end
    if M.rename_server then
      M.rename_server(session, d, srv[1], s.rename)
    end
  else
    if s.version ~= nil then
      new[4] = s.version or NULL
    end
    if s.options then
      local w = wrapper_of(d, srv[2])
      local list = apply(M.decode(srv[5]), s.options)
      M.validate(d.realm, w[3], list, "server")
      new[5] = M.encode(list)
    end
  end
  local rows = copy_rows(d.catalog:rows_of("foreign_servers"))
  for i, r in ipairs(rows) do
    if r == srv then
      rows[i] = new
    end
  end
  set_rows(session, d, "foreign_servers", rows)
end

local function drop_server(session, s)
  local d = unit(session)
  for _, name in ipairs(s.names) do
    local srv = M.server(d, name)
    if not srv then
      if not s.if_exists then
        E.raise("ERROR", 'server "%s" does not exist', name)
      end
      declare.notify(session, "notice", 'server "%s" does not exist, skipping', name)
    else
      cascade(session, d, "server " .. srv[1], dependents(d, "server", srv[1]), s)
      local rows = {}
      for _, r in ipairs(d.catalog:rows_of("foreign_servers")) do
        if r ~= srv then
          rows[#rows + 1] = r
        end
      end
      set_rows(session, d, "foreign_servers", rows)
    end
  end
end

local function create_user_mapping(session, s)
  local d = unit(session)
  check_user(s.user)
  local srv = server_of(d, s.server)
  local rows = copy_rows(d.catalog:rows_of("user_mappings"))
  if find(rows, 1, s.user, 2, srv[1]) then
    if s.if_not_exists then
      declare.notify(
        session,
        "notice",
        'user mapping for "%s" already exists for server "%s", skipping',
        user_label(s.user),
        srv[1]
      )
      return
    end
    E.raise(
      "ERROR",
      'user mapping for "%s" already exists for server "%s"',
      user_label(s.user),
      srv[1]
    )
  end
  local w = wrapper_of(d, srv[2])
  local list = apply({}, s.options)
  M.validate(d.realm, w[3], list, "user mapping")
  rows[#rows + 1] = { s.user, srv[1], M.encode(list) }
  set_rows(session, d, "user_mappings", rows)
end

local function alter_user_mapping(session, s)
  local d = unit(session)
  check_user(s.user)
  local srv = server_of(d, s.server)
  local rows = copy_rows(d.catalog:rows_of("user_mappings"))
  local um, at = find(rows, 1, s.user, 2, srv[1])
  if not um then
    E.raise(
      "ERROR",
      'user mapping for "%s" does not exist for server "%s"',
      user_label(s.user),
      srv[1]
    )
  end
  ---@cast um -nil
  ---@cast at -nil
  local w = wrapper_of(d, srv[2])
  local list = apply(M.decode(um[3]), s.options)
  M.validate(d.realm, w[3], list, "user mapping")
  rows[at] = { um[1], um[2], M.encode(list) }
  set_rows(session, d, "user_mappings", rows)
end

local function drop_user_mapping(session, s)
  local d = unit(session)
  check_user(s.user)
  local srv = M.server(d, s.server)
  if not srv then
    if not s.if_exists then
      E.raise("ERROR", 'server "%s" does not exist', s.server)
    end
    declare.notify(session, "notice", 'server "%s" does not exist, skipping', s.server)
    return
  end
  local rows = copy_rows(d.catalog:rows_of("user_mappings"))
  local um, at = find(rows, 1, s.user, 2, srv[1])
  if not um then
    if not s.if_exists then
      E.raise(
        "ERROR",
        'user mapping for "%s" does not exist for server "%s"',
        user_label(s.user),
        srv[1]
      )
    end
    declare.notify(
      session,
      "notice",
      'user mapping for "%s" does not exist for server "%s", skipping',
      user_label(s.user),
      srv[1]
    )
    return
  end
  table.remove(rows, at)
  set_rows(session, d, "user_mappings", rows)
end

local RUN = {
  create_fdw = create_fdw,
  alter_fdw = alter_fdw,
  drop_fdw = drop_fdw,
  create_server = create_server,
  alter_server = alter_server,
  drop_server = drop_server,
  create_user_mapping = create_user_mapping,
  alter_user_mapping = alter_user_mapping,
  drop_user_mapping = drop_user_mapping,
}
M.KINDS = RUN

---Run a statement of SQL/MED's catalog.
---@param session table
---@param s table
---@return integer changes (0)
function M.run(session, s)
  RUN[s.kind](session, s)
  return 0
end

return M
