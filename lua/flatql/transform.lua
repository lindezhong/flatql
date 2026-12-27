-- Transforms of user-defined types (the standard's S241, S242; 9075-2 4.7.6, 11.67 to 11.71,
-- 19.9): CREATE TRANSFORM FOR a type gives it groups of up to two functions, by which its values
-- leave SQL as values of a predefined type (FROM SQL) and come in from one (TO SQL).
--
-- SQL ends where a program's variables begin: the rows a statement gives to Lua or to the command
-- line, the parameters it takes, and dynamic SQL's USING and INTO (20.10, 20.11). Between SQL and
-- SQL nothing is transformed.
--
-- The session says which group is used, for a type and its subtypes or for all (SET TRANSFORM
-- GROUP): session.transforms, a list of { key = the type's designator, group }, the last said the
-- first, and default. It is never changed but replaced, so that a prepared statement keeps the one
-- it was made with (19.9 NOTE 536). At first it is nil: the group "flatql", which every type has,
-- whose values are tables in Lua and JSON as text.
--
-- The groups are in the type's row of flatql.types: transforms, a JSON array of { group, to_sql,
-- from_sql }, the two by their specific names.
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local overload = require("flatql.overload")

local NULL = T.NULL
local lower = catalog.lower
local M = {}

local TRANSFORMS = 14 -- the place in a row of flatql.types
local OWN = "flatql" -- the group every type has

-- Descriptors ---------------------------------------------------------------------------------

local decoded = setmetatable({}, { __mode = "k" })

---The transform groups a row of flatql.types has: { group, to_sql?, from_sql? }...; false when it
---is written wrong.
---@param row table
---@return table[]|false
function M.groups(row)
  local text = row[TRANSFORMS]
  if text == nil or text == NULL then
    return {}
  elseif type(text) ~= "string" then
    return false
  elseif decoded[row] then
    return decoded[row]
  end
  local tree = require("flatql.jsonvalue").parse(text, true)
  if not tree or tree.t ~= "a" then
    return false
  end
  local list = require("flatql.jsonvalue").to_lua(tree, NULL) --[[@as table]]
  local out, seen = {}, {}
  for k, x in ipairs(list) do
    if type(x) ~= "table" or type(x.group) ~= "string" or seen[lower(x.group)] then
      return false
    end
    for _, way in ipairs({ "to_sql", "from_sql" }) do
      if x[way] ~= nil and type(x[way]) ~= "string" then
        return false
      end
    end
    seen[lower(x.group)] = true
    out[k] = { group = x.group, to_sql = x.to_sql, from_sql = x.from_sql }
  end
  decoded[row] = out
  return out
end

local function encoded(list)
  if not list[1] then
    return NULL
  end
  local quote, out = require("flatql.jsonvalue").quote, {}
  for k, x in ipairs(list) do
    out[k] = '{"group":'
      .. quote(x.group)
      .. (x.to_sql and ',"to_sql":' .. quote(x.to_sql) or "")
      .. (x.from_sql and ',"from_sql":' .. quote(x.from_sql) or "")
      .. "}"
  end
  return "[" .. table.concat(out, ",") .. "]"
end

local function group_of(row, name)
  for k, x in ipairs(M.groups(row) or {}) do
    if lower(x.group) == lower(name) then
      return x, k
    end
  end
  return nil
end

-- The type a statement is for: { d = its unit, sc = its database there, row, dom, schema = the
-- session's name of that }.
local function type_of(session, dom)
  for _, d in ipairs(require("flatql.distinct").units(session)) do
    local found = d.catalog:domain(dom.schema, dom.name)
    if found and found.key == dom.key then
      local row = d.catalog:domain_row(dom.schema, dom.name)
      local schema = session.dbs:name_of(d, dom.schema)
      return { d = d, sc = dom.schema, row = row, dom = dom, schema = schema }
    end
  end
  error("a type of no database")
end

local function type_named(session, name, home)
  local dom = require("flatql.domain").of_cast(session, name, home)
  if not dom or not dom.key or dom.ref or dom.composite then
    E.raise("ERROR", 'type "%s" does not exist', name)
  end
  ---@cast dom table
  return type_of(session, dom)
end

local function routine_of(x, specific)
  for _, r in ipairs(x.d.catalog.rows.routines) do
    if r[1] == x.sc and lower(tostring(r[12])) == lower(specific) then
      return { schema = x.schema, d = x.d, sc = x.sc, row = r }
    end
  end
  return nil
end

local function put(session, x, list)
  session.journal:push(x.d.catalog:edit({ "types" }, function(_, r)
    if r ~= x.row then
      return nil
    end
    local copy = {}
    for k = 1, #catalog.SYSTEM.types do
      copy[k] = r[k] == nil and NULL or r[k]
    end
    copy[TRANSFORMS] = encoded(list)
    return copy
  end))
  session.dbs.gen = (session.dbs.gen or 0) + 1 -- (statements that use one plan again)
end

-- The functions -------------------------------------------------------------------------------

local function predefined(t)
  return t
    and t ~= "ANY"
    and not overload.distinct_in(t)
    and not T.row_type(t)
    and not overload.element_type(t)
end

-- What a function's parameters and result are, by designators; whether it is a method that gives
-- its own type (SELF AS RESULT).
local function described(session, x, r)
  local s = require("flatql.routine").definition(r.row, r.schema)
  local types = overload.signature(session, r, s.params)
  local gives = r.row[3] ~= "procedure"
    and not s.returns_table
    and overload.parameter(session, r.row[5], r.d, r.sc)
  local own = false
  for _, m in ipairs(r.row[3] == "method" and require("flatql.method").specs(x.row) or {}) do
    own = own or lower(m.specific) == lower(tostring(r.row[12])) and m.result == true
  end
  return types, gives, own
end

-- The type a function has on the side that is not the user-defined one.
---@return string
local function outside(session, x, r, way)
  local types, gives = described(session, x, r)
  if way == "from_sql" then
    return gives --[[@as string]]
  end
  return types[#types]
end

-- What the function of a transform must be (11.67 SR 4 c, f, g).
local function check_function(session, x, r, way)
  local name, dom = r.row[2], x.dom
  local types, gives, own = described(session, x, r)
  local method = r.row[3] == "method"
  local key = overload.key(dom)
  if r.row[6] ~= true then
    E.raise("ERROR", "transform function %s must be DETERMINISTIC", name)
  elseif r.row[8] == "MODIFIES SQL DATA" then
    E.raise("ERROR", "transform function %s must not be declared %s", name, r.row[8])
  elseif way == "from_sql" then
    if #types ~= 1 or types[1] ~= key then
      E.raise("ERROR", "transform function %s must have one parameter, of type %s", name, dom.name)
    elseif not predefined(gives) then
      E.raise("ERROR", "transform function %s must return a predefined type", name)
    end
    return
  end
  if #types ~= (method and 2 or 1) or not predefined(types[#types]) then
    E.raise("ERROR", "transform function %s must have one parameter, of a predefined type", name)
  elseif gives ~= key then
    E.raise("ERROR", "transform function %s must return type %s", name, dom.name)
  elseif method and not own then
    E.raise("ERROR", "transform function %s must be SELF AS RESULT", name)
  end
end

-- The two of a group are of compatible types (SR 4 h).
local function check_group(session, x, g)
  local to = g.to_sql and routine_of(x, g.to_sql)
  local from = g.from_sql and routine_of(x, g.from_sql)
  if not to or not from then
    return
  end
  local a = outside(session, x, to, "to_sql")
  local b = outside(session, x, from, "from_sql")
  if a ~= b and not overload.precedence(a, b) and not overload.precedence(b, a) then
    local text = "transform functions of the group %s are of types %s and %s"
    E.raise("ERROR", text, g.group, overload.name(a), overload.name(b))
  end
end

-- The function an element names; its specific name.
local function function_of(session, x, f, way)
  local routine = require("flatql.routine")
  local at = f.schema and session.dbs:need_database(f.schema) or x.schema
  local want = { schema = at, name = f.name, types = f.types, specific = f.specific }
  want.of, want.method_kind = f.of, f.method_kind
  local r, shown = routine.designated(session, want, f.kind)
  if not r then
    local text = f.kind == "method" and "method %s does not exist" or "function %s does not exist"
    E.raise("ERROR", text, shown)
  end
  ---@cast r table
  if r.d ~= x.d or r.sc ~= x.sc then
    E.raise("ERROR", "a transform is by functions of its type's database")
  end
  check_function(session, x, r, way)
  return routine.specific(r.row)
end

-- CREATE, ALTER and DROP TRANSFORM ------------------------------------------------------------

-- No type it is under, nor a subtype, has a group of the name (SR 4 d, e).
local function check_name(x, name)
  local function has(row)
    if lower(name) == OWN or group_of(row, name) then
      E.raise("ERROR", 'transform group "%s" for type %s already exists', name, row[2])
    end
  end
  has(x.row)
  local cat = x.d.catalog
  for _, r in ipairs(cat.rows.types) do
    local a, b = r, x.row
    while type(a[9]) == "string" and a ~= x.row do
      a = cat:domain_row(a[1], a[9])
    end
    while type(b[9]) == "string" and b ~= r do
      b = cat:domain_row(b[1], b[9])
    end
    if a == x.row or b == r then
      has(r)
    end
  end
end

local function copied(row)
  local out = {}
  for k, g in ipairs(M.groups(row) or {}) do
    out[k] = { group = g.group, to_sql = g.to_sql, from_sql = g.from_sql }
  end
  return out
end

---CREATE TRANSFORM FOR t g (TO SQL WITH f, FROM SQL WITH f) ... (11.67).
---@param session table
---@param s table parsetype.lua's
---@return integer
function M.create(session, s)
  local x = type_named(session, s.type, s.schema)
  require("flatql.distinct").writable(session, x.schema)
  local list, seen = copied(x.row), {}
  for _, g in ipairs(s.groups) do
    if seen[lower(g.name)] then
      E.raise("ERROR", 'transform group "%s" is specified more than once', g.name)
    end
    seen[lower(g.name)] = true
    check_name(x, g.name)
    local new = { group = g.name }
    for _, e in ipairs(g.elements) do
      new[e.way] = function_of(session, x, e.routine, e.way)
    end
    check_group(session, x, new)
    list[#list + 1] = new
  end
  put(session, x, list)
  return 0
end

local WAYS = { to_sql = "TO SQL", from_sql = "FROM SQL" }

---ALTER TRANSFORM FOR t g (ADD (...), DROP (...)) ... (11.68 to 11.70).
---@param session table
---@param s table
---@return integer
function M.alter(session, s)
  local x = type_named(session, s.type)
  require("flatql.distinct").writable(session, x.schema)
  local list = copied(x.row)
  for _, g in ipairs(s.groups) do
    local _, at = group_of(x.row, g.name)
    if not at then
      E.raise("ERROR", 'transform group "%s" for type %s does not exist', g.name, x.dom.name)
    end
    local now = list[at]
    for _, a in ipairs(g.actions) do
      for _, e in ipairs(a.elements) do
        if a.add and now[e.way] then
          local text = 'transform group "%s" already has a %s function'
          E.raise("ERROR", text, now.group, WAYS[e.way])
        elseif not a.add and not now[e.way] then
          E.raise("ERROR", 'transform group "%s" has no %s function', now.group, WAYS[e.way])
        end
        now[e.way] = a.add and function_of(session, x, e.routine, e.way) or nil
      end
      check_group(session, x, now)
    end
  end
  put(session, x, list)
  return 0
end

---DROP TRANSFORM ALL | g FOR t (11.71): no external routine uses one, so nothing depends on it.
---@param session table
---@param s table
---@return integer
function M.drop(session, s)
  local x = type_named(session, s.type)
  require("flatql.distinct").writable(session, x.schema)
  local list = {}
  if s.group then
    local _, at = group_of(x.row, s.group)
    if not at then
      E.raise("ERROR", 'transform group "%s" for type %s does not exist', s.group, x.dom.name)
    end
    list = copied(x.row)
    table.remove(list, at)
  end
  put(session, x, list)
  return 0
end

-- fn(x, group) for the groups that a routine's row is a function of.
local function each_of(session, row, fn)
  for _, d in ipairs(require("flatql.distinct").units(session)) do
    for _, t in ipairs(d.catalog.rows.types) do
      for _, g in ipairs(t[1] == row[1] and M.groups(t) or {}) do
        local x = { d = d, sc = t[1], row = t }
        for way in pairs(WAYS) do
          local r = g[way] and routine_of(x, g[way])
          if r and r.row == row then
            x.schema, x.dom = session.dbs:name_of(d, t[1]), d.catalog:domain(t[1], t[2])
            fn(x, g, way)
            break
          end
        end
      end
    end
  end
end

---The transform groups a routine is a function of, for callers.drop: they go whole (11.62 GR).
---@param session table
---@param row table of flatql.routines
---@return table[]
function M.of_routine(session, row)
  local out = {}
  each_of(session, row, function(x, g)
    local quote = catalog.quote_name
    out[#out + 1] = {
      unit = x.d,
      row = x.row,
      schema = x.schema,
      label = ("transform group %s of type %s"):format(g.group, x.row[2]),
      drop = {
        kind = "drop_transform",
        type = quote(x.schema) .. "." .. quote(x.row[2]),
        group = g.group,
        cascade = true,
      },
    }
  end)
  return out
end

---After CREATE OR REPLACE FUNCTION: a transform's function is still one.
---@param session table
---@param r table routine.lua's
function M.replaced(session, r)
  each_of(session, r.row, function(x, g)
    for way in pairs(WAYS) do
      local now = g[way] and routine_of(x, g[way])
      if now and now.row == r.row then
        check_function(session, x, r, way)
      end
    end
    check_group(session, x, g)
  end)
end

-- The session's groups --------------------------------------------------------------------------

---SET DEFAULT TRANSFORM GROUP v and SET TRANSFORM GROUP FOR TYPE t v (19.9).
---@param session table
---@param v flatql.Value
---@param typename string?
function M.set(session, v, typename)
  local key = typename and overload.key(type_named(session, typename).dom)
  local name = require("flatql.dynamic").identifier(v)
  if not name then
    local shown = v == NULL and "NULL" or tostring(v)
    E.raise("ERROR", "invalid transform group name specification: %s", shown)
  end
  local old = session.transforms or { default = OWN } ---@type table
  local new = { default = key and old.default or name } ---@type table
  if key then
    new[1] = { key = key, group = name }
  end
  local plain = name == OWN and (not key or old.default == OWN)
  for k = 1, #old do
    if old[k].key ~= key then
      new[#new + 1] = old[k]
      plain = plain and old[k].group == OWN
    end
  end
  session.transforms = not plain and new or nil
  session.dbs.gen = (session.dbs.gen or 0) + 1 -- statements plan again
end

---The group used for a type: the one said last for it or a type it is under, else the default.
---@param transforms table? session.transforms
---@param dom table?
---@return string
function M.group(transforms, dom)
  if not transforms then
    return OWN
  end
  local keys = {}
  if dom then
    keys[overload.key(dom)] = true
    for _, t in ipairs(dom.structured and dom.ty.path or {}) do
      keys[t.key] = true
    end
  end
  for _, x in ipairs(transforms) do
    if keys[x.key] then
      return x.group
    end
  end
  return transforms.default
end

---CURRENT_TRANSFORM_GROUP_FOR_TYPE t (6.4), a call node with subtype.
---@param e table
---@param cx table
---@return table
function M.current(e, cx)
  local session = cx.session
  local dom = type_named(session, e.type, e.home or cx.home).dom
  return {
    f = function()
      return M.group(session.transforms, dom)
    end,
    aff = "text",
  }
end

-- Transforming ------------------------------------------------------------------------------------

-- The user-defined type of a designator: no reference's (4.9), nor of what only has one within.
local function user_defined(t)
  local dom = t and overload.distinct(t)
  return dom and not dom.ref and not dom.composite and dom or nil
end

-- The function of a type for one way in the group that is used, the type's or that of one it is
-- under (9.21, 9.23); nil in the group every type has.
local function applicable(session, transforms, dom, way)
  local name = M.group(transforms, dom)
  if name == OWN then
    return nil
  end
  local x = type_of(session, dom)
  local row = x.row
  while row do
    local g = group_of(row, name)
    local r = g and g[way] and routine_of(x, g[way])
    if r then
      if row ~= x.row then
        x = { d = x.d, sc = x.sc, row = row, schema = x.schema }
        x.dom = x.d.catalog:domain(row[1], row[2])
      end
      return r, x
    end
    row = type(row[9]) == "string" and x.d.catalog:domain_row(row[1], row[9]) or nil
  end
  local text = "data type transform function violation: type %s has no %s function in the group %s"
  E.raise("ERROR", text, dom.name, WAYS[way], name)
end

-- What calls a function with a value, args(node) the nodes of its arguments from the value's.
local function caller(session, r, x, args)
  local planner = require("flatql.planner")
  local cx = planner.context(session, nil, function()
    return NULL
  end)
  local value
  x.f = function()
    return value
  end
  local call = { kind = "call", name = r.row[2], args = args({ kind = "compiled", x = x }) }
  local compiled = require("flatql.routine").call(call, cx, r, planner.compile)
  return function(v)
    value = v
    return compiled.f({})
  end
end

---What makes of a value of a type the one that leaves SQL; its type. Nil when it leaves as it is.
---@param session table
---@param transforms table?
---@param t string? the designator of the value's type
---@return (fun(v: any): any)?
---@return string?
function M.output(session, transforms, t)
  local dom = transforms and user_defined(t)
  local r, x = nil, nil
  if dom then
    r, x = applicable(session, transforms, dom, "from_sql")
  end
  if not dom or not r then
    return nil
  end
  ---@cast x table
  local node = { aff = dom.structured and "object" or nil, t = overload.key(x.dom) }
  local fn = caller(session, r, node, function(v)
    return { v }
  end)
  return fn, outside(session, x, r, "from_sql")
end

local TEXTS = { CHAR = "text", VARCHAR = "text", CLOB = "text", TEXT = "text" }
local NUMBERS = { integer = true, real = true, decimal = true, decfloat = true }
-- (Lua and a program have no other values for these than their texts.)
local OF_TEXT = {
  DATE = true,
  TIME = true,
  TIMETZ = true,
  TIMESTAMP = true,
  TIMESTAMPTZ = true,
  JSON = true,
  XML = true,
}

-- Whether a value may be given to a parameter of a predefined type (20.10 GR 6 c iii).
local function compatible(v, t)
  local is = T.typeof(v)
  if TEXTS[t] then
    return is == "text"
  elseif t == "BOOLEAN" then
    return is == "boolean"
  elseif t == "BLOB" or t == "BINARY" or t == "VARBINARY" then
    return is == "blob"
  elseif OF_TEXT[t] or t:find("^INTERVAL") then
    return is == "text" or is == t:lower() or is == "interval"
  end
  return NUMBERS[is] == true
end

---What makes of a value of a predefined type one of a user-defined type, for a parameter of that
---type; nil when it is taken as it is.
---@param session table
---@param transforms table?
---@param t string? the designator of the parameter's type
---@return (fun(v: any): any)?
function M.input(session, transforms, t)
  local dom = transforms and user_defined(t)
  local r, x = nil, nil
  if dom then
    r, x = applicable(session, transforms, dom, "to_sql")
  end
  if not dom or not r then
    return nil
  end
  ---@cast x table
  local of = outside(session, x, r, "to_sql")
  local fn = caller(session, r, {}, function(v)
    local value = { kind = "cast", expr = v, type = require("flatql.paramtype").named(of) }
    if r.row[3] ~= "method" then
      return { value }
    end
    local quote = catalog.quote_name
    local new = ("SELECT NEW %s.%s()"):format(quote(x.schema), quote(x.dom.name))
    return { require("flatql.parser").parse(new)[1].columns[1].expr, value }
  end)
  return function(v)
    if v ~= NULL and not compatible(v, of) then
      local text = "restricted data type attribute violation: %s value for type %s of function %s"
      E.raise("ERROR", text, T.typeof(v), overload.name(of), r.row[2])
    end
    return fn(v)
  end
end

---The designator of the type of a result's column, nil where it is not known.
---@param session table
---@param res table
---@param i integer
---@return string?
function M.given(session, res, i)
  local p, m = (res.given or {})[i], (res.last or {})[i]
  if p then -- (a CALL's parameter)
    return overload.designator(session, p.type, nil, nil, p.home)
  end
  return m and overload.of_column(session, m)
end

---The rows of a statement as they leave SQL.
---@param session table
---@param transforms table?
---@param res table
---@return table res
function M.rows(session, transforms, res)
  if not transforms or not res.rows then
    return res
  end
  local convs
  for i in ipairs(res.names or {}) do
    local fn = M.output(session, transforms, M.given(session, res, i))
    if fn then
      convs = convs or {}
      convs[i] = fn
    end
  end
  if not convs then
    return res
  end
  local out = {}
  for k, row in ipairs(res.rows) do
    local copy = {}
    for i = 1, #res.names do
      copy[i] = row[i]
      if convs[i] then
        copy[i] = convs[i](row[i])
      end
    end
    out[k] = copy
  end
  res.rows = out
  return res
end

-- The statements whose parameters have types.
local TYPED =
  { select = true, insert = true, update = true, delete = true, merge = true, call = true }

---What reads the parameters a program gives a statement: those of a user-defined type by its TO
---SQL function. It stays the same in the statement's cache, as its plan does.
---@param session table
---@param transforms table?
---@param s table the statement
---@param param fun(e: table): flatql.Value
---@param cache table
---@return fun(e: table): flatql.Value
function M.param(session, transforms, s, param, cache)
  if not transforms or not TYPED[s.kind] or (s.nparams or 0) == 0 then
    return param
  end
  local x = cache.transformed
  if not x then
    x = {}
    x.param = function(e)
      local v = x.vals[e.index]
      if v ~= nil then
        return v
      end
      local gen = session.dbs:generation()
      if x.gen ~= gen then
        x.gen, x.convs = gen, {}
        for k, t in pairs(require("flatql.dynamic").types_of(session, s)) do
          x.convs[k] = M.input(session, x.transforms, t.key)
        end
      end
      v = x.given(e)
      if x.convs[e.index] and not T.is_row(v) then
        v = x.convs[e.index](v)
      end
      x.vals[e.index] = v
      return v
    end
    cache.transformed = x
  end
  if x.transforms ~= transforms then
    x.transforms, x.gen = transforms, nil
  end
  x.given, x.vals = param, {}
  return x.param
end

return M
