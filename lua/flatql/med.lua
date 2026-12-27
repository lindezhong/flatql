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

-- An error a wrapper's code raised: a flatql error as it is, else named after the
-- wrapper (as an extension's function's, realm.lua rethrow).
local function rethrow(wrapper, err)
  if E.is(err) then
    error(err, 0)
  end
  local msg = tostring(err):gsub("^[^:\n]*:%d+: ", "")
  E.raise("ERROR", "%s: %s", wrapper, msg)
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
  local ok, err = pcall(d.validate, list, context, {
    realm = realm,
    invalid = M.invalid,
    boolean = M.boolean,
    map = M.map(list),
  })
  if not ok then
    rethrow(tostring(validator), err)
  end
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
      elseif t == "foreign_servers" then
        session.journal:push(d.catalog:move_comment("server", r[1], nil))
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
  for _, row in ipairs(r.tables) do
    if row[3] == "foreign" then
      if not (type(row[8]) == "string" and servers[lower(row[8])]) then
        fail("tables", row, "foreign table %s needs a server foreign_servers.json records", row[2])
      end
      options("tables", row, row[9], row[2])
    end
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
  -- A comment a version without comments left (catalog.lua drop_table_comments).
  session.journal:push(d.catalog:move_comment("foreign data wrapper", s.name, nil))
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
    session.journal:push(d.catalog:move_comment("foreign data wrapper", w[1], s.rename))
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
      session.journal:push(d.catalog:move_comment("foreign data wrapper", w[1], nil))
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
  session.journal:push(d.catalog:move_comment("server", s.name, nil))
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
    session.journal:push(d.catalog:move_comment("server", srv[1], s.rename))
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
      session.journal:push(d.catalog:move_comment("server", srv[1], nil))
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

-- Foreign tables ----------------------------------------------------------------------

-- PG's texts for a write the wrapper cannot do (execMain.c:1137).
local CANNOT = {
  insert = 'cannot insert into foreign table "%s"',
  update = 'cannot update foreign table "%s"',
  delete = 'cannot delete from foreign table "%s"',
}

-- Call a handler's function.
local function call(h, wrapper, fn, ...)
  local ok, a, b = pcall(h[fn], ...)
  if not ok then
    rethrow(wrapper, a)
  end
  return a, b
end

---The tables of a server, for DROP SERVER ... CASCADE and RENAME (dependents above).
---@param d table
---@param server string
---@return table[]
function M.tables_of(d, server)
  local out = {}
  for _, row in ipairs(d.catalog.rows.tables) do
    if row[3] == "foreign" and type(row[8]) == "string" and lower(row[8]) == lower(server) then
      local sc, name = row[1], row[2]
      out[#out + 1] = {
        kind = "foreign table",
        row = row,
        label = "foreign table " .. name,
        drop = function(session)
          M.drop_one(session, d, sc, name)
        end,
      }
    end
  end
  return out
end

---A server renamed: its tables follow (ALTER SERVER ... RENAME TO).
function M.rename_server(session, d, old, new)
  session.journal:push(d.catalog:update(function(t, row)
    if t == "tables" and row[3] == "foreign" and lower(tostring(row[8])) == lower(old) then
      local r = {}
      for i = 1, #catalog.SYSTEM.tables do
        r[i] = row[i] == nil and NULL or row[i]
      end
      r[8] = new
      return r
    end
    return nil
  end))
end

---CREATE FOREIGN TABLE's checks before it is recorded: its server, the options of the
---table and of each column (the wrapper's validator), no file of that name.
---@param session table
---@param d table the unit's databases
---@param schema string
---@param s table the create_table statement
function M.create_check(session, d, schema, s)
  local srv = server_of(d, s.server)
  local w = wrapper_of(d, srv[2])
  s.server = srv[1]
  local list = apply({}, s.options)
  M.validate(d.realm, w[3], list, "foreign table")
  for _, c in ipairs(s.columns) do
    M.validate(d.realm, w[3], apply({}, c.fdw_options), "column")
  end
  local file = session.dbs:data_file(schema, s.name)
  if file then
    E.raise("ERROR", "the file %s already exists: a foreign table has no file", file.file)
  end
end

---ALTER FOREIGN TABLE ... OPTIONS, ALTER COLUMN c OPTIONS: the options changed, checked
---by the wrapper's validator.
---@param session table
---@param d table
---@param sc string
---@param def table
---@param s table the alter_table statement
function M.alter_options(session, d, sc, def, s)
  local srv = server_of(d, def.foreign.server)
  local w = wrapper_of(d, srv[2])
  local cid
  if s.action == "column_options" then
    cid = def.by_name[lower(s.column)]
    if not cid then
      E.raise("ERROR", 'column "%s" of relation "%s" does not exist', s.column, def.name)
    end
  end
  local before = cid and def.columns[cid].fdw_options or def.foreign.options
  local list = apply(before, s.options)
  M.validate(d.realm, w[3], list, cid and "column" or "foreign table")
  local text = M.encode(list)
  local lname = lower(def.name)
  session.journal:push(d.catalog:update(function(t, row)
    if row[1] ~= sc or lower(tostring(row[2])) ~= lname then
      return nil
    end
    if not cid and t == "tables" and row[3] == "foreign" then
      local r = {}
      for i = 1, #catalog.SYSTEM.tables do
        r[i] = row[i] == nil and NULL or row[i]
      end
      r[9] = text
      return r
    elseif cid and t == "columns" and row[3] == cid - 1 then
      local r = {}
      for i = 1, #catalog.SYSTEM.columns do
        r[i] = row[i] == nil and NULL or row[i]
      end
      r[15] = text
      return r
    end
    return nil
  end))
end

-- A file a wrapper reads (ctx.read_file): a relative name is the database's directory's
-- (the working directory's in memory). Returns its text and path; PostgreSQL's COPY error
-- (copyfrom.c:1907) when it cannot.
local function read_file(d, dir, name)
  local absolute = name:match("^[/\\]") or name:match("^%a:[/\\]")
  local path = (absolute or not dir) and name or (dir .. "/" .. name)
  local o = d.attach_opts
  local fs = d.fs or (o and o.fs and o.fs()) -- a :memory: handle's, opened when first needed
  if not fs then
    E.raise("ERROR", 'could not open file "%s" for reading: no file system backend', name)
  end
  local text, err = fs.read(path)
  if not text then
    local why = tostring(err)
    if why:sub(1, #path + 2) == path .. ": " then
      why = why:sub(#path + 3) -- the system's message, as %m
    end
    E.raise("IOERR", 'could not open file "%s" for reading: %s', name, why)
  end
  return text, path
end

---A server's handler and the context its functions get (a foreign table's adds its own:
---M.handler); raises PG's error when its wrapper has none.
---@param session table
---@param schema string the database (as the session names it) whose server it is
---@param server string
---@return table handler, table ctx
function M.server_handler(session, schema, server)
  local d, sc = session.dbs:unit_of(schema)
  local srv = server_of(d, server)
  local w = wrapper_of(d, srv[2])
  if w[2] == NULL or w[2] == nil then
    E.raise("ERROR", 'foreign-data wrapper "%s" has no handler', w[1])
  end
  local h = fdw_module(d.realm, tostring(w[2]), "handler")
  local um = M.user_mapping(d, srv[1])
  -- The table's database's directory: a subdirectory database's own, temp's main's (nil in
  -- memory).
  local info = d.dirs and (d.dirs[sc] or (sc == "temp" and d.dirs.main))
  local dir = info and info.path or nil
  local ctx = {
    types = T,
    realm = d.realm,
    dir = dir,
    read_file = function(name)
      return read_file(d, dir, name)
    end,
    wrapper = w[1],
    server = srv[1],
    schema = schema,
    options = {
      wrapper = M.map(M.decode(w[4])),
      server = M.map(M.decode(srv[5])),
      user_mapping = um and M.map(M.decode(um[3])) or nil,
    },
    -- For the built-in flatql_fdw only: the session, the unit the server belongs to.
    _session = session,
    _unit = d,
  }
  return h, ctx
end

---A foreign table's handler and the context its functions get; raises PG's error when
---its wrapper has none.
---@param session table
---@param schema string the table's database (as the session names it)
---@param def table
---@return table handler, table ctx
function M.handler(session, schema, def)
  local h, ctx = M.server_handler(session, schema, def.foreign.server)
  local columns, names = {}, {}
  for i, c in ipairs(def.columns) do
    columns[i] = { name = c.name, type = c.type, options = M.map(c.fdw_options or {}) }
    names[i] = c.name
  end
  ctx.table, ctx.columns, ctx.names = def.name, columns, names
  ctx._def = def
  ctx.options.table = M.map(def.foreign.options)
  return h, ctx
end

-- Transactions: a wrapper used in a transaction is in it (PG's xact callbacks,
-- postgres_fdw connection.c): begin when it is first used, pre_commit before flatql's
-- files are written, commit after, abort when the transaction (or the statement that
-- wrote through it) is undone; savepoint, release and rollback_to with SQL's. One entry
-- per server and handler, its ctx the server's (no table).

local function entry_ctx(ctx)
  return {
    types = ctx.types,
    realm = ctx.realm,
    wrapper = ctx.wrapper,
    server = ctx.server,
    options = {
      wrapper = ctx.options.wrapper,
      server = ctx.options.server,
      user_mapping = ctx.options.user_mapping,
    },
  }
end

-- A hook called; an error of commit or abort is a warning (PG's callbacks at those points
-- cannot fail the transaction).
local function hook(session, e, fn, quiet, ...)
  if not e.h[fn] then
    return
  end
  local ok, err = pcall(e.h[fn], e.ctx, ...)
  if not ok then
    if quiet then
      declare.notify(
        session,
        "warning",
        "%s: %s",
        e.ctx.wrapper,
        E.is(err) and err.message or tostring(err)
      )
    else
      rethrow(e.ctx.wrapper, err)
    end
  end
end

local function abort_entry(session, e)
  local x = session.fdw_xact
  if x and x.by_key[e.key] == e then
    x.by_key[e.key] = nil
    for i, o in ipairs(x.list) do
      if o == e then
        table.remove(x.list, i)
        break
      end
    end
    hook(session, e, "abort", true)
  end
end

-- The wrapper joins the transaction (begin) if it is not in it; the journal undoes it
-- with the statement that joined.
local function join(session, h, ctx)
  local x = session.fdw_xact
  if not x then
    x = { list = {}, by_key = {} }
    session.fdw_xact = x
  end
  local key = ctx.wrapper .. "\0" .. ctx.server
  local e = x.by_key[key]
  if not e then
    e = { key = key, h = h, ctx = entry_ctx(ctx) }
    x.by_key[key] = e
    x.list[#x.list + 1] = e
    session.journal:push(function()
      if not session.fdw_rolling_to then
        abort_entry(session, e)
      end
    end)
    hook(session, e, "begin", false)
    -- The savepoints already open, so that ROLLBACK TO one has one to go back to
    -- (postgres_fdw's begin_remote_xact, connection.c:1026).
    for _, sp in ipairs(session.savepoints or {}) do
      if sp.name then
        hook(session, e, "savepoint", false, sp.name)
      end
    end
  end
  return e
end

---Before flatql's commit: each wrapper's pre_commit (an error fails the commit).
function M.pre_commit(session)
  local x = session.fdw_xact
  for _, e in ipairs(x and x.list or {}) do
    hook(session, e, "pre_commit", false)
  end
end

---After flatql's commit: each wrapper's commit; the transaction is over for them.
function M.committed(session)
  local x = session.fdw_xact
  session.fdw_xact = nil
  for _, e in ipairs(x and x.list or {}) do
    hook(session, e, "commit", true)
  end
end

---The transaction is undone: each wrapper still in it gets abort.
function M.aborted(session)
  local x = session.fdw_xact
  if not x then
    return
  end
  for i = #x.list, 1, -1 do
    abort_entry(session, x.list[i])
  end
  session.fdw_xact = nil
end

---SAVEPOINT, RELEASE, ROLLBACK TO: each wrapper in the transaction is told.
---@param session table
---@param fn string savepoint, release or rollback_to
---@param name string
function M.savepoint(session, fn, name)
  local x = session.fdw_xact
  for _, e in ipairs(x and x.list or {}) do
    hook(session, e, fn, false, name)
  end
end

-- A value from a wrapper as its column stores it (executor's store_value, without the
-- widening of inferred types): MISMATCH when it does not convert without loss.
local function stored(def, cid, v)
  local col = def.columns[cid]
  local c = T.store(v, col, true)
  if c ~= nil and col.xtype and col.xtype.input then
    local ok, x = pcall(col.xtype.input, c)
    c = ok and x or nil
  end
  if c == nil then
    E.raise(
      "MISMATCH",
      "cannot store %s value in %s column %s.%s",
      T.typeof(v):upper(),
      col.type or col.affinity,
      def.name,
      col.name
    )
  end
  return c
end

-- A row a wrapper gave: a list of values by column, or a table of them by column name;
-- Lua values read as bound parameters are, converted to the columns' types.
local function read_row(def, r, wrapper)
  if type(r) ~= "table" then
    E.raise("ERROR", "%s: a row is a table: its values in order, or by column name", wrapper)
  end
  local keyed = type(next(r)) == "string"
  local out = {}
  for cid, col in ipairs(def.columns) do
    local v
    if keyed then
      v = r[col.name]
    else
      v = r[cid]
    end
    v = v == nil and NULL or T.fromlua(v)
    out[cid] = col.generated and NULL or stored(def, cid, v)
  end
  return out
end

-- Generated columns computed in rows read (as a file's are: databases.lua load's fill).
local function generate(session, def, rows)
  local gen = def.has_generated and require("flatql.planner").generated(session, def)
  if gen then
    for _, row in ipairs(rows) do
      gen(row, true)
    end
  end
end

---A foreign table's rows: its wrapper's scan with quals ({ column, op, value }: WHERE's
---comparisons of a column with a value; WHERE still checks every row). Also the row the
---wrapper gave for each, by row (what update and delete get back).
---@param session table
---@param schema string
---@param def table
---@param quals table[]
---@return table[] rows, table origs
function M.scan(session, schema, def, quals)
  local h, ctx = M.handler(session, schema, def)
  join(session, h, ctx)
  local r = call(h, ctx.wrapper, "scan", ctx, quals or {})
  local rows, origs = {}, {}
  local function add(x)
    local row = read_row(def, x, ctx.wrapper)
    rows[#rows + 1] = row
    origs[row] = x
  end
  if type(r) == "table" then
    for _, x in ipairs(r) do
      add(x)
    end
  elseif type(r) == "function" then
    while true do
      local ok, x = pcall(r)
      if not ok then
        rethrow(ctx.wrapper, x)
      elseif x == nil then
        break
      end
      add(x)
    end
  else
    E.raise("ERROR", "%s: scan returns a list or an iterator of rows", ctx.wrapper)
  end
  generate(session, def, rows)
  return rows, origs
end

---A foreign table's store made ready for a write statement: its rows scanned (all of
---them: the statement's WHERE is checked here).
---@param session table
---@param schema string
---@param def table
---@param st table
function M.fill(session, schema, def, st)
  st.rows, st.origs = M.scan(session, schema, def, {})
end

---Run f(...) (its one result), a statement writing the foreign table of st: the statements
---writing it now (a trigger's within one that fires it) counted, so that only the outermost
---reads its rows (M.outermost), and its store emptied when the outermost ends. The count is
---restored when f fails as when it returns.
---@param session table
---@param st table
---@param f function
function M.statement(session, st, f, ...)
  local busy = session.fdw_busy
  if not busy then
    busy = {}
    session.fdw_busy = busy
  end
  busy[st] = (busy[st] or 0) + 1
  local ok, res = pcall(f, ...)
  local n = busy[st] - 1
  busy[st] = n > 0 and n or nil
  if n == 0 then
    st.rows, st.origs = {}, {} -- read again by the next: none left for ALTER's checks
  end
  if not ok then
    error(res, 0)
  end
  return res
end

---Whether the statement writing st is the only one: an outer one's rows (which it is
---going through) are the ones a trigger's statement on the same table writes.
---@param session table
---@param st table
---@return boolean
function M.outermost(session, st)
  return (session.fdw_busy and session.fdw_busy[st] or 0) <= 1
end

---Refuse a write the wrapper cannot do (PG's texts), before any row.
---@param session table
---@param schema string
---@param def table
---@param op string insert, update or delete
function M.writable(session, schema, def, op)
  local h, ctx = M.handler(session, schema, def)
  -- PostgreSQL's IsForeignRelUpdatable: what the wrapper has, and says (updatable).
  if type(h[op]) ~= "function" or (h.updatable and not call(h, ctx.wrapper, "updatable", ctx)) then
    E.raise("ERROR", CANNOT[op], def.name)
  end
end

---A row written through the wrapper: insert (new), update (old, new), delete (old). A row
---insert or update returns is the row as stored: its values replace new's (RETURNING
---sees them). old is given as the wrapper's scan gave it.
---@param session table
---@param schema string
---@param def table
---@param st table
---@param op string
---@param old table?
---@param new table?
function M.write(session, schema, def, st, op, old, new)
  local h, ctx = M.handler(session, schema, def)
  local e = join(session, h, ctx)
  -- A statement that fails after this undoes nothing the wrapper did: it is aborted.
  session.journal:push(function()
    if not session.fdw_rolling_to then
      abort_entry(session, e)
    end
  end)
  local given = old and st.origs and st.origs[old] or old
  local back
  if op == "insert" then
    back = call(h, ctx.wrapper, "insert", ctx, new)
  elseif op == "update" then
    back = call(h, ctx.wrapper, "update", ctx, given, new)
  else
    call(h, ctx.wrapper, "delete", ctx, given)
  end
  if new and type(back) == "table" then
    local row = read_row(def, back, ctx.wrapper)
    generate(session, def, { row })
    for cid = 1, #def.columns do
      new[cid] = row[cid]
    end
  end
  if new and st.origs then
    st.origs[new] = back or new
  end
end

---EXPLAIN QUERY PLAN's text of a foreign table's scan: SCAN t FOREIGN TABLE, with what
---the wrapper's explain says.
---@param session table
---@param schema string
---@param def table
---@param name string
---@return string
function M.explain(session, schema, def, name)
  local h, ctx = M.handler(session, schema, def)
  local text = h.explain and call(h, ctx.wrapper, "explain", ctx)
  return "SCAN " .. name .. " FOREIGN TABLE" .. (text and (" (" .. tostring(text) .. ")") or "")
end

---Drop one foreign table: its triggers, its rows of the catalog, its store.
function M.drop_one(session, d, sc, name)
  local dbs = session.dbs
  local schema = d == dbs and sc or nil
  if not schema then
    for _, n in ipairs(dbs.names) do
      local u, inner = dbs:unit_of(n)
      if u == d and inner == sc then
        schema = n
      end
    end
  end
  local def = assert(d.catalog:def(sc, name))
  M.drop_triggers(session, schema, def)
  session.journal:push(dbs:forget_store(schema, def.name))
  session.journal:push(d.catalog:remove_table(sc, def.name))
end

---DROP FOREIGN TABLE [IF EXISTS] t, ... [CASCADE | RESTRICT] (PG's texts,
---tablecmds.c:302).
function M.drop_tables(session, s)
  local dbs = session.dbs
  for _, t in ipairs(s.tables) do
    local ok, schema, def = pcall(dbs.find, dbs, t.schema, t.name)
    if not ok or def.system then
      if not s.if_exists then
        E.raise("ERROR", 'foreign table "%s" does not exist', t.name)
      end
      declare.notify(session, "notice", 'foreign table "%s" does not exist, skipping', t.name)
    elseif not def.foreign then
      E.raise(
        "ERROR",
        '"%s" is not a foreign table; use DROP %s to remove a %s',
        def.name,
        def.view and "VIEW" or def.matview and "MATERIALIZED VIEW" or "TABLE",
        def.view and "view" or def.matview and "materialized view" or "table"
      )
    else
      if dbs:readonly_schema(schema) then
        E.raise("READONLY", "attempt to write a readonly database")
      end
      local d, sc = dbs:unit_of(schema)
      local drop = require("flatql.executor").with_dependents
      drop(session, schema, def, s, "foreign table", function()
        M.drop_one(session, d, sc, def.name)
      end)
    end
  end
  return 0
end

-- IMPORT FOREIGN SCHEMA (foreigncmds.c ImportForeignSchema): the wrapper's import gives
-- CREATE FOREIGN TABLE texts, run here into the local database, the tables LIMIT TO or
-- EXCEPT leaves out skipped (foreign.c IsImportableForeignTable; flatql's names, case
-- ignored).
local function import_schema(session, s)
  local into = session.dbs:database(s.into)
  if not into then
    E.raise("ERROR", 'schema "%s" does not exist', s.into)
  end
  local h, ctx = M.server_handler(session, into, s.server)
  if type(h.import) ~= "function" then
    E.raise(
      "ERROR",
      'foreign-data wrapper "%s" does not support IMPORT FOREIGN SCHEMA',
      ctx.wrapper
    )
  end
  local wanted
  if s.list_type then
    wanted = {}
    for _, t in ipairs(s.tables) do
      wanted[lower(t)] = true -- names are flatql's: case ignored
    end
  end
  local cmds = call(h, ctx.wrapper, "import", ctx, {
    remote_schema = s.remote,
    options = M.map(apply({}, s.options)),
    list_type = s.list_type,
    tables = s.tables,
  })
  local parser = require("flatql.parser")
  for _, cmd in ipairs(cmds or {}) do
    local ok, list = pcall(parser.parse, cmd)
    if not ok then
      rethrow(ctx.wrapper, list)
    end
    for _, st in ipairs(list) do
      if st.kind ~= "create_table" or not st.foreign then
        E.raise(
          "ERROR",
          'foreign-data wrapper "%s" returned incorrect statement type %s',
          ctx.wrapper,
          tostring(st.kind)
        )
      end
      local listed = wanted and wanted[lower(st.name)]
      if
        not wanted
        or (s.list_type == "limit" and listed)
        or (s.list_type == "except" and not listed)
      then
        st.schema = into ~= "main" and into or nil
        M.create_table(session, st)
      end
    end
  end
end

local RUN = {
  import_foreign_schema = import_schema,
  create_fdw = create_fdw,
  alter_fdw = alter_fdw,
  drop_fdw = drop_fdw,
  create_server = create_server,
  alter_server = alter_server,
  drop_server = drop_server,
  create_user_mapping = create_user_mapping,
  alter_user_mapping = alter_user_mapping,
  drop_user_mapping = drop_user_mapping,
  drop_foreign_table = M.drop_tables,
}
M.KINDS = RUN

---Set by the executor: run a parsed CREATE FOREIGN TABLE (IMPORT FOREIGN SCHEMA's).
---@type fun(session: table, s: table)
M.create_table = nil

---Run a statement of SQL/MED's catalog.
---@param session table
---@param s table
---@return integer changes (0)
function M.run(session, s)
  RUN[s.kind](session, s)
  return 0
end

return M
