-- Methods of structured types (the standard's S023, S027; 9075-2 4.7.4, 6.17 to 6.19, 10.4,
-- 11.51, 11.60): CREATE TYPE has their specifications, CREATE METHOD makes one's body, DROP METHOD
-- takes it away again.
--
-- The specifications are a JSON array in the type's row of flatql.types. A method made is a row of
-- flatql.routines of the kind method, with its type and the specific name of its specification; to
-- routine.lua it is a function whose first parameter, but for a static one, is SELF. Its CREATE
-- text may leave out what the specification says, so that the parameters and the type of the result
-- are the row's (complete).
--
-- x.m(...) is planned as the method m of the declared type of x that fits, its own or the nearest
-- supertype's (10.4 SR 10, 9.6); each value then has the one its most specific type has, which
-- overrides that (10.4 GR 2: target). A type's observers and mutators, structured.lua's, count as
-- methods where two are not to be alike.
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local overload = require("flatql.overload")

local NULL = T.NULL
local lower = catalog.lower
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")
local M = {}

-- The places in a row of flatql.types and of flatql.routines.
local SPECS, TYPE, SPECIFIC = 10, 13, 12

-- Specifications --------------------------------------------------------------------------

local TEXTS = { "name", "kind", "returns", "specific", "data_access" }
local FLAGS = { "overriding", "result", "deterministic", "null_call" }

local function encoded(specs)
  local tree = { t = "a", n = #specs }
  local function object(from, texts, flags)
    local o = { t = "o", keys = {}, map = {} }
    for _, k in ipairs(texts) do
      if from[k] then
        o.keys[#o.keys + 1], o.map[k] = k, { t = "s", v = from[k] }
      end
    end
    for _, k in ipairs(flags) do
      if from[k] ~= nil then
        o.keys[#o.keys + 1], o.map[k] = k, { t = "b", v = from[k] }
      end
    end
    return o
  end
  for i, m in ipairs(specs) do
    local o, params = object(m, TEXTS, FLAGS), { t = "a", n = #m.params }
    for k, p in ipairs(m.params) do
      params[k] = object(p, { "name", "type" }, {})
    end
    table.insert(o.keys, 3, "params")
    o.map.params = params
    tree[i] = o
  end
  return require("flatql.jsonvalue").encode(tree, true)
end

-- A JSON array of objects as a list of tables; nil when it is none.
local function list_of(tree)
  if not tree or tree.t ~= "a" then
    return nil
  end
  local out = {}
  for i = 1, tree.n or #tree do
    if tree[i].t ~= "o" then
      return nil
    end
    local x = {}
    for _, k in ipairs(tree[i].keys) do
      local v = tree[i].map[k]
      if v.t == "a" then
        x[k] = list_of(v)
      else
        x[k] = v.v
      end
    end
    out[i] = x
  end
  return out
end

local decoded = setmetatable({}, { __mode = "k" })

---The specifications a row of flatql.types has: { name, kind (instance, static or constructor),
---params = { name, type }..., returns, specific, overriding?, result? (SELF AS RESULT),
---deterministic?, null_call?, data_access? }...; nil when what it has is no such list.
---@param row table
---@return table[]?
function M.specs(row)
  if type(row[SPECS]) ~= "string" then
    return {}
  end
  if not decoded[row] then
    local list = list_of(require("flatql.jsonvalue").parse(row[SPECS], true))
    for _, m in ipairs(list or {}) do
      local ok = type(m.name) == "string"
        and type(m.returns) == "string"
        and type(m.specific) == "string"
        and (m.kind == "instance" or m.kind == "static" or m.kind == "constructor")
        and type(m.params) == "table"
      for _, p in ipairs(ok and m.params or {}) do
        ok = ok and type(p) == "table" and type(p.name) == "string" and type(p.type) == "string"
      end
      if not ok then
        return nil
      end
    end
    decoded[row] = list
  end
  return decoded[row]
end

---Whether a type's row has the specification of a method's row of flatql.routines.
---@param types table[] the rows of flatql.types
---@param row table
---@return boolean
function M.specified_by(types, row)
  for _, t in ipairs(types) do
    if t[1] == row[1] and lower(tostring(t[2])) == lower(tostring(row[TYPE])) then
      for _, m in ipairs(M.specs(t) or {}) do
        if type(row[SPECIFIC]) == "string" and lower(m.specific) == lower(row[SPECIFIC]) then
          return lower(m.name) == lower(row[2]) and type(row[4]) == "string" and row[5] ~= NULL
        end
      end
    end
  end
  return false
end

---The specifications of a row of flatql.types, as it has them, their types changed by fn; NULL
---without any. name: the constructor methods' name from now on, the type's.
---@param row table
---@param fn fun(typename: string): string
---@param name string?
---@return any
function M.retyped(row, fn, name)
  if type(row[SPECS]) ~= "string" then
    return NULL
  end
  local out = {}
  for i, m in ipairs(M.specs(row) or {}) do
    local params = {}
    for k, p in ipairs(m.params) do
      params[k] = { name = p.name, type = fn(p.type) }
    end
    out[i] = setmetatable({ params = params, returns = fn(m.returns) }, { __index = m })
    out[i].name = m.kind == "constructor" and name or nil
  end
  return encoded(out)
end

---What a method's row of flatql.routines says of its parameters and its result, their types changed
---by fn: { [column] = value }.
---@param row table
---@param fn fun(typename: string): string
---@return table
function M.retyped_row(row, fn)
  local params = list_of(require("flatql.jsonvalue").parse(row[4], true)) or {}
  for _, p in ipairs(params) do
    p.type = fn(p.type)
  end
  return {
    [4] = require("flatql.routine").params_json(params),
    [5] = fn(row[5]),
    [TYPE] = fn(row[TYPE]),
  }
end

---The types a type's row of flatql.types names in its methods' specifications.
---@param row table
---@return string[]
function M.types_of(row)
  local out = {}
  for _, m in ipairs(M.specs(row) or {}) do
    out[#out + 1] = m.returns
    for _, p in ipairs(m.params) do
      out[#out + 1] = p.type
    end
  end
  return out
end

---The types a method's row of flatql.routines names, its own the last; none of another routine's.
---@param row table
---@return string[]
function M.types_in(row)
  local out = {}
  if row[3] == "method" then
    for _, p in ipairs(list_of(require("flatql.jsonvalue").parse(row[4], true)) or {}) do
      out[#out + 1] = p.type
    end
    out[#out + 1], out[#out + 2] = row[5], row[TYPE]
  end
  return out
end

---The statement of a method's row (its CREATE text parsed), with the parameters, SELF among them,
---and the type of the result its row has.
---@param s table
---@param row table of flatql.routines
---@return table s
function M.complete(s, row)
  if row[3] == "method" then
    s.params = list_of(require("flatql.jsonvalue").parse(row[4], true)) or {}
    s.returns, s.name = row[5], row[2]
  end
  return s
end

-- The unit of a type and its database there: { d, sc, schema (the session's name), row, dom }.
local function place(session, dom)
  for _, d in ipairs(require("flatql.distinct").units(session)) do
    local found = d.catalog:domain(dom.schema, dom.name)
    if found and found.key == dom.key then
      return {
        d = d,
        sc = dom.schema,
        schema = session.dbs:name_of(d, dom.schema),
        row = d.catalog:domain_row(dom.schema, dom.name),
        dom = found,
      }
    end
  end
  error("a structured type of no database")
end

-- The types' designators of parameters.
local function signature(session, x, params)
  local out = {}
  for k, p in ipairs(params) do
    out[k] = overload.parameter(session, p.type, x.d, x.sc)
  end
  return out
end

local function same(a, b)
  return #a == #b and table.concat(a, "\0") == table.concat(b, "\0")
end

-- Whether values of two types may go to one parameter (4.1: compatible).
local function compatible(a, b)
  if #a ~= #b then
    return false
  end
  for k, t in ipairs(a) do
    if t ~= b[k] and not overload.precedence(t, b[k]) and not overload.precedence(b[k], t) then
      return false
    end
  end
  return true
end

local function shown(x, name, types)
  return x.dom.name .. "." .. name .. overload.shown(types, #types)
end

-- The specifications of a type of a name, each { m, types }, its attributes' two functions among
-- them (m without specific).
local function named(session, x, name)
  local out = {}
  for _, m in ipairs(M.specs(x.row) or {}) do
    if lower(m.name) == lower(name) then
      out[#out + 1] = { m = m, types = signature(session, x, m.params) }
    end
  end
  for _, a in ipairs(require("flatql.structured").attributes(x.row) or {}) do
    if lower(a.name) == lower(name) then
      local of = signature(session, x, { a })
      out[#out + 1] = { m = { name = a.name, kind = "instance", returns = a.type }, types = {} }
      out[#out + 1] = { m = { name = a.name, kind = "instance", result = true }, types = of }
    end
  end
  return out
end

-- The types a type is under, the nearest first.
local function above(x)
  local out, dom = {}, x.dom.super
  while dom do
    local row = x.d.catalog:domain_row(dom.schema, dom.name)
    out[#out + 1] = { d = x.d, sc = x.sc, schema = x.schema, row = row, dom = dom }
    dom = dom.super
  end
  return out
end

---The specific names methods of a database's types have, in lower case, into taken.
---@param d table
---@param sc string
---@param taken table<string, boolean>
function M.specific_names(d, sc, taken)
  for _, row in ipairs(d.catalog.rows.types) do
    for _, m in ipairs(row[1] == sc and M.specs(row) or {}) do
      taken[lower(m.specific)] = true
    end
  end
end

---What flatql.types keeps of the methods CREATE TYPE specifies, each with its specific name. row:
---the one of the type that ALTER TYPE adds one to, whose others it has.
---@param s table parsetype.lua's
---@param d table
---@param sc string
---@param schema string
---@param session table
---@param row table?
---@return any
function M.specified(s, d, sc, schema, session, row)
  if not s.methods then
    return NULL
  end
  local taken = require("flatql.routine").specific_names(d, sc)
  local out = {}
  for i, m in ipairs(row and M.specs(row) or {}) do
    out[i] = m
  end
  for _, m in ipairs(s.methods) do
    if m.specific_schema and session.dbs:need_database(m.specific_schema) ~= schema then
      E.raise("ERROR", "the specific name of a method is of its type's database")
    elseif m.specific and taken[lower(m.specific)] then
      E.raise("ERROR", "specific name %s already exists", m.specific)
    end
    taken[lower(m.specific or "")] = true
  end
  for _, m in ipairs(s.methods) do
    local name, n = m.specific or m.name, 1
    while not m.specific and taken[lower(name)] do
      n = n + 1
      name = m.name .. "_" .. n
    end
    taken[lower(name)] = true
    out[#out + 1] = setmetatable({ kind = m.method_kind, specific = name }, { __index = m })
  end
  return encoded(out)
end

-- What an overriding method (types its parameters') overrides (11.51 SR 9 b xv): checked, given.
local function overridden(session, x, m, types)
  local found
  local of = shown(x, m.name, types)
  local result = signature(session, x, { { type = m.returns } })[1]
  for _, up in ipairs(above(x)) do
    for _, o in ipairs(named(session, up, m.name)) do
      if o.m.kind == "instance" and o.m.specific and same(o.types, types) then
        local theirs = signature(session, up, { { type = o.m.returns } })[1]
        if overload.supertype(result, theirs) ~= theirs and result ~= theirs then
          local a, b = overload.name(result), overload.name(theirs)
          E.raise("ERROR", "method %s returns type %s, the one it overrides %s", of, a, b)
        end
        for k, p in ipairs(o.m.params) do
          if lower(p.name) ~= lower(m.params[k].name) then
            E.raise(
              "ERROR",
              "method %s names its parameter %s, not %s",
              of,
              p.name,
              m.params[k].name
            )
          end
        end
        found = not o.m.overriding and o.m or found
      end
    end
  end
  if not found then
    E.raise("ERROR", "method %s overrides no method of a supertype", of)
  end
  return found
end

-- The function of a name whose first parameter is of a supertype of a type, or of it, and the
-- others of types compatible with some, or nil: a method may not be like one (SR 9 b xiv 10, 11).
local function like_function(session, x, name, types)
  for _, r in ipairs(require("flatql.routine").of_name(session, x.schema, name)) do
    local list = r.row[3] == "function" and require("flatql.routine").types_of(session, r) or {}
    if list[1] and overload.supertype(x.dom.key, list[1]) == list[1] then
      if compatible({ unpack(list, 2) }, types) then
        return list
      end
    end
  end
  return nil
end

-- The method made of a specification, a row of flatql.routines, or nil.
local function made(x, m)
  for _, row in ipairs(x.d.catalog.rows.routines) do
    if
      row[3] == "method"
      and row[1] == x.sc
      and lower(tostring(row[SPECIFIC])) == lower(m.specific)
    then
      return row
    end
  end
  return nil
end

-- An attribute and a method, not a constructor, are not alike: what named gives of the methods of a
-- type, for an attribute of its family (types: its own type's designator).
local function refuse_alike(x, name, list, types)
  for _, o in ipairs(list) do
    if o.m.specific and o.m.kind ~= "constructor" then
      if #o.types == 0 or compatible(o.types, types) then
        E.raise("ERROR", "method %s already exists", shown(x, name, o.types))
      end
    end
  end
end

---An attribute ALTER TYPE adds, or gives another name or type, is like no method of the type's
---family, and no function of a value of one (11.54 SR 6, 7).
---@param session table
---@param dom table
---@param a table { name, type }
function M.refuse_attribute(session, dom, a)
  local x = place(session, dom)
  local types = signature(session, x, { a })
  for _, row in ipairs(require("flatql.structured").family(x.d.catalog, x.row)) do
    local of = { d = x.d, sc = x.sc, schema = x.schema, row = row }
    of.dom = x.d.catalog:domain(x.sc, row[2])
    refuse_alike(of, a.name, named(session, of, a.name), types)
    local f = like_function(session, of, a.name, {}) or like_function(session, of, a.name, types)
    if f then
      E.raise("ERROR", "function %s already exists", a.name .. overload.shown(f, #f))
    end
  end
end

---The specifications of a type without the one ALTER TYPE ... DROP names (11.58): there is no
---method made of it, and none that overrides it.
---@param session table
---@param x table altertype.lua's
---@param w table { name, specific_method?, method_kind, types? }
---@return any
function M.without(session, x, w)
  local found, types
  if not w.specific_method and w.types then
    local params = {}
    for k, t in ipairs(w.types) do
      params[k] = { type = t }
    end
    types = signature(session, x, params)
  end
  for _, m in ipairs(M.specs(x.row) or {}) do
    local own = signature(session, x, m.params)
    local is = w.specific_method and lower(m.specific) == lower(w.name)
      or not w.specific_method
        and lower(m.name) == lower(w.name)
        and m.kind == w.method_kind
        and (not types or same(types, own))
    if is and found then
      E.raise("ERROR", "method name %s is not unique: give its parameters' types", w.name)
    end
    found = is and { m = m, types = own } or found
  end
  if not found then
    local kind = (w.specific_method or w.method_kind == "instance") and "" or w.method_kind .. " "
    local text = types and shown(x, w.name, types) or w.name
    E.raise("ERROR", "type %s specifies no %smethod %s", x.dom.name, kind, text)
  end
  ---@cast found table
  local depends = made(x, found.m) ~= nil
  for _, row in ipairs(require("flatql.structured").family(x.d.catalog, x.row)) do
    local dom = x.d.catalog:domain(x.sc, row[2])
    local of = { d = x.d, sc = x.sc, schema = x.schema, row = row, dom = dom }
    if overload.supertype(dom.key, x.dom.key) == x.dom.key and found.m.kind == "instance" then
      for _, o in ipairs(row ~= x.row and named(session, of, found.m.name) or {}) do
        depends = depends or o.m.overriding and same(o.types, found.types) or false
      end
    end
  end
  if depends then
    local text = "cannot drop method %s because other objects depend on it"
    E.raise("ERROR", text, shown(x, found.m.name, found.types))
  end
  local out = {}
  for _, m in ipairs(M.specs(x.row) or {}) do
    out[#out + 1] = m ~= found.m and m or nil
  end
  return out[1] and encoded(out) or NULL
end

---The methods a type made just now specifies are as 11.51 SR 9 b has them, its attributes like none
---of a supertype's (11.52 SR 7, 8).
---@param session table
---@param dom table
function M.check(session, dom)
  local x = place(session, dom)
  local specs = M.specs(x.row) or {}
  for _, a in ipairs(require("flatql.structured").attributes(x.row) or {}) do
    local types = signature(session, x, { a })
    for _, up in ipairs(above(x)) do
      refuse_alike(up, a.name, named(session, up, a.name), types)
    end
  end
  local function known(name)
    if not x.d.catalog:domain(x.sc, name) and not overload.designator(session, name) then
      E.raise("ERROR", 'type "%s" does not exist', name)
    end
  end
  for _, m in ipairs(specs) do
    for _, p in ipairs(m.params) do
      if T.row_type(p.type) then
        E.raise("ERROR", 'parameter "%s" cannot be of a row type', p.name)
      end
      known(p.type)
    end
    known(m.returns)
    local types = signature(session, x, m.params)
    local of = shown(x, m.name, types)
    local result = signature(session, x, { { type = m.returns } })[1]
    if m.kind == "constructor" then
      if lower(m.name) ~= lower(dom.name) then
        E.raise("ERROR", "constructor method %s must have its type's name, %s", of, dom.name)
      elseif not m.result then
        E.raise("ERROR", "constructor method %s must be declared SELF AS RESULT", of)
      end
    end
    if m.result and result ~= dom.key then
      E.raise("ERROR", "method %s with SELF AS RESULT must return type %s", of, dom.name)
    end
    local constructs = m.kind == "constructor"
    for _, o in ipairs(named(session, x, m.name)) do
      local other = o.m ~= m and (o.m.kind == "constructor") == constructs
      if other and compatible(o.types, types) then
        E.raise("ERROR", "method %s already exists", of)
      end
    end
    if m.overriding then
      overridden(session, x, m, types)
    elseif not constructs then
      for _, up in ipairs(above(x)) do
        for _, o in ipairs(named(session, up, m.name)) do
          if o.m.kind ~= "constructor" and compatible(o.types, types) then
            local as = o.m.specific and o.m.kind == m.kind and m.kind == "instance"
            local hint = as and ": write OVERRIDING" or ""
            E.raise("ERROR", "method %s already exists%s", shown(up, m.name, o.types), hint)
          end
        end
      end
    end
    local f = not constructs and like_function(session, x, m.name, types)
    if f then
      E.raise("ERROR", "function %s already exists", m.name .. overload.shown(f, #f))
    end
  end
end

---A new function is like no instance method of its first parameter's type, nor of one of its family
---(11.60 SR 18).
---@param session table
---@param name string
---@param types string[] the parameters'
function M.refuse_function(session, name, types)
  local dom = overload.distinct(types[1])
  if not dom or not dom.structured then
    return
  end
  local x = place(session, dom)
  for _, row in ipairs(require("flatql.structured").family(x.d.catalog, x.row)) do
    local of = { d = x.d, sc = x.sc, row = row, dom = x.d.catalog:domain(x.sc, row[2]) }
    for _, o in ipairs(named(session, of, name)) do
      if o.m.kind == "instance" and compatible(o.types, { unpack(types, 2) }) then
        E.raise("ERROR", "method %s already exists", shown(of, name, o.types))
      end
    end
  end
end

-- CREATE METHOD, DROP METHOD --------------------------------------------------------------

-- The type FOR names; home: the database CREATE SCHEMA makes, with the statement in it.
local function type_for(session, of, home)
  local dom = require("flatql.domain").of_cast(session, of.type, home)
  if not dom then
    E.raise("ERROR", 'type "%s" does not exist', of.type)
  elseif not dom.structured then
    E.raise("ERROR", "type %s has no methods", dom.name)
  end
  return place(session, dom)
end

-- The specification a statement names, by its specific name or by its type, name, kind and
-- parameters' types: x (place's), m, types.
local function specification(session, s)
  if s.specific_method then
    local dbs = session.dbs
    for _, at in ipairs(s.schema and { dbs:need_database(s.schema) } or { dbs.current, "temp" }) do
      local ok, d, sc = pcall(dbs.unit_of, dbs, at)
      for _, row in ipairs(ok and d.catalog and d.catalog.rows.types or {}) do
        for _, m in ipairs(row[1] == sc and M.specs(row) or {}) do
          if lower(m.specific) == lower(s.name) then
            local x = { d = d, sc = sc, schema = at, row = row, dom = d.catalog:domain(sc, row[2]) }
            return x, m, signature(session, x, m.params)
          end
        end
      end
    end
    E.raise("ERROR", "no method has the specific name %s", s.name)
  end
  local x = type_for(session, s.of, s.schema)
  local types = signature(session, x, s.params)
  for _, o in ipairs(named(session, x, s.name)) do
    if o.m.specific and o.m.kind == s.method_kind and same(o.types, types) then
      return x, o.m, types
    end
  end
  local kind = s.method_kind == "instance" and "" or s.method_kind .. " "
  E.raise("ERROR", "type %s specifies no %smethod %s", x.dom.name, kind, shown(x, s.name, types))
end

---The session's name of the database a method is made in: its type's.
---@param session table
---@param s table parser create_routine
---@return string
function M.schema(session, s)
  local x = specification(session, s)
  return x.schema
end

-- A specification's parameters as its routine has them, SELF of the type first.
local function with_self(m, typename)
  local params = {}
  if m.kind ~= "static" then
    params[1] = { name = "SELF", type = typename }
  end
  for _, p in ipairs(m.params) do
    params[#params + 1] = p
  end
  return params
end

---CREATE [OR REPLACE] METHOD (9075-2 11.60 SR 5, GR 4), its body checked by routine.lua: the row of
---flatql.routines, and the one it replaces.
---@param session table
---@param s table
---@return table row
---@return table? old
function M.row(session, s)
  local x, m, types = specification(session, s)
  local of = shown(x, m.name, types)
  for k, p in ipairs(s.specific_method and {} or s.params) do
    if lower(p.name) ~= lower(m.params[k].name) then
      local want = m.params[k].name
      E.raise("ERROR", "method %s names its parameter %s, not %s", of, want, p.name)
    end
  end
  if s.returns then
    local a = signature(session, x, { { type = s.returns }, { type = m.returns } })
    if a[1] ~= a[2] then
      local one, two = overload.name(a[2]), overload.name(a[1])
      E.raise("ERROR", "method %s returns type %s, not %s", of, one, two)
    end
  end
  local old = made(x, m)
  if old and not s.or_replace then
    E.raise("ERROR", "method %s already exists", of)
  end
  local like = m.overriding and overridden(session, x, m, types) or m
  local params = with_self(m, x.row[2])
  local row = { x.sc, m.name, "method", require("flatql.routine").params_json(params), m.returns }
  row[6], row[7] = like.deterministic == true, like.null_call ~= false
  row[8], row[9] = like.data_access or "CONTAINS SQL", s.routine_sql
  row[10] = catalog.now(session)
  row[11], row[SPECIFIC], row[TYPE] = row[10], m.specific, x.row[2]
  return row, old
end

---The specification a method's row of flatql.routines is of; one that overrides another has what it
---does not say itself from that (like).
---@param session table
---@param r table routine.lua's { schema, d, sc, row }
---@return table m
---@return table like
function M.of_row(session, r)
  local dom = r.d.catalog:domain(r.sc, r.row[TYPE])
  local x = { d = r.d, sc = r.sc, schema = r.schema, dom = dom }
  x.row = r.d.catalog:domain_row(r.sc, r.row[TYPE])
  for _, m in ipairs(M.specs(x.row) or {}) do
    if lower(m.specific) == lower(r.row[SPECIFIC]) then
      return m, m.overriding and overridden(session, x, m, signature(session, x, m.params)) or m
    end
  end
  E.raise("CORRUPT", "method %s has no specification", r.row[2])
  return {}, {}
end

---The methods a type's row of flatql.types specifies (INFORMATION_SCHEMA), made or not: { m, like,
---params (with SELF, a static one's without) }...
---@param session table
---@param schema string
---@param s table { unit, inner }
---@param row table
---@return table[]
function M.listed(session, schema, s, row)
  local out = {}
  for i, spec in ipairs(M.specs(row) or {}) do
    local of = { [2] = spec.name, [SPECIFIC] = spec.specific, [TYPE] = row[2] }
    local m, like = M.of_row(session, { schema = schema, d = s.unit, sc = s.inner, row = of })
    out[i] = { m = m, like = like, params = with_self(m, row[2]) }
  end
  return out
end

---What a method's row of flatql.routines is of (INFORMATION_SCHEMA): { m, like, dom }; nil for
---another routine's.
---@param session table
---@param schema string
---@param s table { unit, inner }
---@param row table
---@return table?
function M.about(session, schema, s, row)
  if row[3] ~= "method" then
    return nil
  end
  local m, like = M.of_row(session, { schema = schema, d = s.unit, sc = s.inner, row = row })
  return { m = m, like = like, dom = s.unit.catalog:domain(s.inner, row[TYPE]) }
end

---The methods made of a name, of any type (what a text not planned may call): routine.lua's each.
---@param session table
---@param name string
---@return table[]
function M.of_name(session, name)
  local out = {}
  for _, d in ipairs(require("flatql.distinct").units(session)) do
    for _, row in ipairs(d.catalog.rows.routines) do
      if row[3] == "method" and lower(row[2]) == lower(name) then
        out[#out + 1] = { schema = session.dbs:name_of(d, row[1]), d = d, sc = row[1], row = row }
      end
    end
  end
  return out
end

---The methods a node of a parsed text may call: the one it was planned with, else those of the
---name.
---@param session table
---@param node table
---@return table[]
function M.called(session, node)
  local r = overload.noted(node)
  if r then
    return r.row[3] == "method" and { r } or {}
  end
  local name = node.static or node.method or node.new and node.type
  if not name and (node.kind == "field" or node.kind == "column" or node.kind == "call") then
    name = node.name
  end
  return type(name) == "string" and M.of_name(session, name:match("[^.]*$")) or {}
end

---The method DROP METHOD and CREATE CAST name (9075-2 10.6), and what it was looked for as.
---@param session table
---@param w table { name, types?, method_kind, of }
---@return table? r
---@return string shown
function M.designated(session, w)
  local x = type_for(session, w.of)
  local types
  if w.types then
    types = {}
    for k, t in ipairs(w.types) do
      types[k] = overload.parameter(session, t, x.d, x.sc)
    end
  end
  local list = {}
  for _, o in ipairs(named(session, x, w.name)) do
    if o.m.specific and o.m.kind == w.method_kind and (not types or same(o.types, types)) then
      local row = made(x, o.m)
      list[#list + 1] = row and { schema = x.schema, d = x.d, sc = x.sc, row = row } or nil
    end
  end
  if #list > 1 then
    E.raise("ERROR", "method name %s is not unique: give its parameters' types", w.name)
  end
  return list[1], shown(x, w.name, types or {})
end

-- Calls -----------------------------------------------------------------------------------

-- The methods made of a kind and a name, of a type and those it is under: routine.lua's
-- candidates.
local function candidates(session, dom, kind, name, e)
  local routine = require("flatql.routine")
  local x, out = place(session, dom), {}
  local list = kind == "constructor" and {} or above(x)
  table.insert(list, 1, x)
  for _, up in ipairs(list) do
    for _, o in ipairs(named(session, up, name)) do
      local row = o.m.specific and o.m.kind == kind and made(up, o.m)
      if row then
        local r = { schema = x.schema, d = x.d, sc = x.sc, row = row }
        local params = routine.definition(row, x.schema).params
        local at = overload.places(params, e)
        local types = routine.types_of(session, r)
        out[#out + 1] = at and { r = r, params = params, types = types, at = at } or nil
      end
    end
  end
  return out
end

---Whether a type, or one it is under, specifies a method of a kind and a name.
---@param session table
---@param dom table
---@param kind string
---@param name string
---@param n integer? of as many parameters
---@return boolean
function M.has(session, dom, kind, name, n)
  local x = place(session, dom)
  local list = kind == "constructor" and {} or above(x)
  list[#list + 1] = x
  for _, up in ipairs(list) do
    for _, m in ipairs(M.specs(up.row) or {}) do
      if m.kind == kind and lower(m.name) == lower(name) and (not n or #m.params == n) then
        return true
      end
    end
  end
  return false
end

---A method's call (10.4), compiled: of a type (dom), a kind and a name, its arguments those of the
---node with SELF the first, but for a static one. e: the node its routine is noted by, for what
---depends on it.
---@param e table?
---@param dom table
---@param kind string
---@param name string
---@param args table[]
---@param cx table
---@param compile function
---@return table
function M.call(e, dom, kind, name, args, cx, compile)
  local session = cx.session
  local xs, types = {}, {}
  for k, a in ipairs(args) do
    if a.kind == "array" or a.kind == "vector" then
      a.assigned = true
    end
    local x = compile(a, cx)
    types[k] = overload.type_of(a, cx)
    x.t = x.t or types[k]
    xs[k] = { kind = "compiled", x = x }
  end
  local node = { kind = "call", name = dom.name .. "." .. name, args = args }
  local list = candidates(session, dom, kind, name, node)
  local found = overload.pick(list, types, #args)
  if not found then
    local own = { unpack(types, kind == "static" and 1 or 2, #args) }
    local n = kind == "static" and #args or #args - 1
    if found == nil and #list == 0 and M.has(session, dom, kind, name, n) then
      E.raise("ERROR", "method %s has no body: CREATE METHOD makes it", node.name)
    end
    overload.fail(found, "method", node.name, own, { args = { unpack(args, #args - n + 1) } })
  end
  ---@cast found table
  local routine, r = require("flatql.routine"), found.r
  routine.typing(session, node, r)
  overload.note(e, r)
  local as = kind == "instance" and args[1].general and types[1] or nil
  local call = { kind = "call", name = node.name, args = xs, as = as }
  local out = routine.call(call, cx, r, compile)
  local m, like = M.of_row(session, r)
  local t = overload.parameter(session, r.row[5], r.d, r.sc)
  if like.result then -- (10.4 SR 10 b x: of the type its argument is declared)
    t = as and overload.type_of(args[1].expr, cx) or types[1]
  end
  if like.result or m.returns ~= r.row[5] or overload.distinct(t) then
    if e then
      overload.note_cast(e, t)
    end
    out.t, out.distinct = t, overload.distinct(t)
  end
  return out
end

---The method that runs for a value of the type key where the method r was planned: the one of the
---nearest type above it that overrides r, or r (10.4 GR 2 b v).
---@param session table
---@param r table routine.lua's
---@param key string
---@return table r
function M.target(session, r, key)
  local dom = overload.distinct(key)
  local x = { d = r.d, sc = r.sc, schema = r.schema }
  local m = M.of_row(session, r)
  local types = signature(session, x, m.params)
  while dom and dom.name ~= r.row[TYPE] do
    x.dom, x.row = dom, r.d.catalog:domain_row(r.sc, dom.name)
    for _, o in ipairs(named(session, x, r.row[2])) do
      local row = o.m.overriding and same(o.types, types) and made(x, o.m)
      if row then
        return { schema = r.schema, d = r.d, sc = r.sc, row = row }
      end
    end
    dom = dom.super
  end
  return r
end

---x AS t (parsetype.lua as_type): the declared type of x is t or one under it.
---@param e table
---@param cx table
---@param compile function
function M.general(e, cx, compile)
  local dom = require("flatql.domain").of_cast(cx.session, e.type, e.home or cx.home)
  if not dom or not dom.structured then
    E.raise("ERROR", dom and "type %s is no structured type" or 'type "%s" does not exist', e.type)
  end
  ---@cast dom table
  compile(e.expr, cx)
  local t = overload.type_of(e.expr, cx)
  if overload.supertype(t, dom.key) ~= dom.key then
    E.raise("ERROR", "type %s is no subtype of %s", overload.name(t), dom.name)
  end
end

return M
