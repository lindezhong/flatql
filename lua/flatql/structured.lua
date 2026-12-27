-- Structured types (the standard's S023; 9075-2 4.7, 6.16 to 6.19, 11.51, 11.52): CREATE TYPE addr
-- AS (street varchar(20), zip integer) makes a type whose values have attributes. NEW addr() (or
-- addr()) makes a value of the attributes' defaults; x.zip() gives an attribute, x.zip(5) the value
-- with another one. A column of the type, a CAST, arrays and rows of it: as of a distinct type's.
--
-- To the rest of flatql such a type is a distinct type (distinct.lua) with structured set, whose
-- operators, casts and dependencies are looked after there; its row of flatql.types has the
-- attributes as a JSON array. The values are rowvalue.lua's rows whose type, ty, has object set:
--
--   { n, names, types = what they are stored as, name = the base type's, object = true,
--     title = the type's name, key = its designator, own = { types = the attributes' designators },
--     pad, colls = { [i] = a collation }, instantiable, find = a type of its database by its name,
--     path = { its supertypes, the farthest first, then itself: { key, title, n }... } }
--
-- known to types.row_type by a name no user can write; their affinity is OBJECT, a compiled
-- expression's aff "object". They are compared whole, attribute by attribute, NULLs equal and after
-- the others, as PostgreSQL's composite types (the standard refuses it without CREATE ORDERING).
--
-- A type UNDER another has the attributes of that one first, so that they are at the same places in
-- the values of both: one of a subtype is stored as it is where the supertype is declared, its ty
-- its most specific type (4.7.3.4).
local E = require("flatql.error")
local T = require("flatql.types")
local overload = require("flatql.overload")
local rows = require("flatql.rowvalue")

local NULL = T.NULL
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")
local M = {}

-- The type as the catalog has it ----------------------------------------------------------

local function encoded(attributes)
  local jsonvalue = require("flatql.jsonvalue")
  local tree = { t = "a", n = #attributes }
  for i, a in ipairs(attributes) do
    local o = { t = "o", keys = {}, map = {} }
    for _, k in ipairs({ "name", "type", "default", "collate" }) do
      local v = k == "default" and a.default_sql or k ~= "default" and a[k]
      if v then
        o.keys[#o.keys + 1], o.map[k] = k, { t = "s", v = v }
      end
    end
    tree[i] = o
  end
  return jsonvalue.encode(tree, true)
end
M.encoded = encoded

---The attributes a row of flatql.types has: { name, type, default?, collate? }...; nil for a
---distinct type's row.
---@param row table
---@return table[]?
function M.attributes(row)
  if type(row[6]) ~= "string" then
    return nil
  end
  local tree = require("flatql.jsonvalue").parse(row[6], true)
  if not tree or tree.t ~= "a" then
    return nil
  end
  local out = {}
  for i = 1, tree.n or #tree do
    local a = {}
    for _, k in ipairs(tree[i].t == "o" and tree[i].keys or {}) do
      a[k] = tree[i].map[k].v
    end
    if type(a.name) ~= "string" or type(a.type) ~= "string" then
      return nil
    end
    out[i] = a
  end
  return out
end

---The attributes of a row of flatql.types, as it has them, their types changed by fn.
---@param row table
---@param fn fun(typename: string): string
---@return string
function M.retyped(row, fn)
  local attributes = M.attributes(row) or {}
  for _, a in ipairs(attributes) do
    a.type, a.default_sql = fn(a.type), a.default
  end
  return encoded(attributes)
end

local describing = {} -- those being described, by their designators
local known = {} -- the types' ty by their designators and definitions, the same for the same

---What Catalog:domain gives for a structured type's row, into info: base, attributes, fields (what
---those of a type of the catalog are, by their places), checked.
---@param cat table the catalog
---@param row table
---@param info table { schema, name, key }
function M.describe(cat, row, info)
  local attributes = M.attributes(row) or {}
  local path = {}
  info.cat = cat
  local names, types, own, pad, colls, same = {}, {}, {}, {}, {}, { info.key }
  info.fields = {}
  if describing[info.key] then -- (written so by hand)
    describing = {}
    E.raise("CORRUPT", "type %s has itself as an attribute", info.name)
  end
  describing[info.key] = true
  local super = type(row[9]) == "string" and cat:domain(row[1], row[9])
  if super then
    local all = {}
    for i, a in ipairs(super.attributes) do
      all[i] = a
    end
    for _, a in ipairs(attributes) do
      all[#all + 1] = a
    end
    attributes, info.super = all, super
    for i, p in ipairs(super.ty.path) do
      path[i], same[#same + 1] = p, p.key .. p.n
    end
  end
  path[#path + 1] = { key = info.key, title = info.name, n = #attributes }
  for i, a in ipairs(attributes) do
    local dom = cat:domain(row[1], a.type)
    names[i], types[i] = a.name, dom and dom.base or a.type
    own[i] = dom and dom.key or overload.builtin(types[i]) or types[i]:upper()
    pad[i] = T.padded(types[i]) or nil
    info.fields[i] = dom
    info.checked = info.checked
      or dom ~= nil and (dom.checked or dom.notnull or dom.checks[1] ~= nil)
      or nil
    local coll = a.collate and cat:order(row[1], a.collate) or dom and dom.collation
    colls[i] = coll and cat.types and cat.types.collation and cat.types.collation(coll) or nil
    same[#same + 1] = a.name .. "\0" .. types[i] .. "\0" .. own[i] .. "\0" .. (coll or "")
  end
  describing[info.key] = nil
  local text = table.concat(same, "\1")
  local ty = known[info.key .. "\2" .. text]
  if not ty then
    ty =
      { n = #names, names = names, types = types, pad = pad, colls = colls, own = { types = own } }
    ty.object, ty.title, ty.key = true, info.name, info.key
    known[info.key .. "\2" .. text] = ty
    T.object_type(ty)
  end
  info.structured, info.base, info.attributes, info.ty = true, ty.name, attributes, ty
  info.final = row[7] ~= false
  info.checked = info.checked or not info.final or nil -- (those of a subtype may be)
  info.instantiable = row[8] ~= false
  ty.path, ty.instantiable = path, info.instantiable
  function ty.find(name)
    local dom = cat:domain(row[1], name)
    return dom and dom.ty
  end
  overload.key(info) -- (known by its designator from now on)
end

---The structured type of a designator, or nil.
---@param t string?
---@return table? dom Catalog:domain's
local function of_key(t)
  local dom = overload.distinct(t)
  return dom and dom.structured and dom or nil
end
M.of = of_key

---What Catalog:domain gives for the most specific type of a value of the type dom.
---@param dom table
---@param v any
---@return table
function M.actual(dom, v)
  if v ~= NULL and v.ty and v.ty.key ~= dom.key then
    return of_key(v.ty.key) or dom
  end
  return dom
end

---Whether a type is the one of a designator, or under it.
---@param ty table
---@param key string
---@return boolean
function M.under(ty, key)
  for _, p in ipairs(ty.path) do
    if p.key == key then
      return true
    end
  end
  return false
end

---The rows of flatql.types of a structured type's, those it is under and its subtypes.
---@param cat table the catalog
---@param row table
---@return table[]
function M.family(cat, row)
  local out, up = { row }, row
  local seen = { [row] = true }
  local k = 1
  while out[k] do
    for _, r in ipairs(cat.rows.types) do
      if type(r[9]) == "string" and not seen[r] and cat:domain_row(r[1], r[9]) == out[k] then
        out[#out + 1], seen[r] = r, true
      end
    end
    k = k + 1
  end
  while type(up[9]) == "string" do
    up = cat:domain_row(up[1], up[9])
    if not up or seen[up] then
      break
    end
    out[#out + 1], seen[up] = up, true
  end
  return out
end

-- Casts -----------------------------------------------------------------------------------

local TEXTS = { CHAR = true, VARCHAR = true, CLOB = true, TEXT = true, JSON = true }

---Whether a CAST, or storing it, makes a value of the type from one of the type dom: a row of as
---many fields, each by its place (PostgreSQL's), or JSON, a text of it too.
---@param session table
---@param from string
---@param dom table
---@return boolean
function M.makes(session, from, dom)
  local row = T.row_type(from)
  if not row then
    return TEXTS[from] == true
  elseif row.n ~= dom.ty.n or not dom.instantiable then
    return false
  end
  for i = 1, row.n do
    local a, b = row.types[i], dom.ty.own.types[i]
    if a ~= "ANY" and a ~= b then
      local cast = require("flatql.usercast").stored(session, a, b)
      if cast == false or cast and cast.row then
        return false
      end
    end
  end
  return true
end

---Whether CAST makes a value of the type to from a structured type's: JSON, its text.
---@param to string
---@param assign boolean?
---@return boolean
function M.gives(to, assign)
  return not assign and TEXTS[to] == true
end

-- Expressions -----------------------------------------------------------------------------

-- A type by its name, from an object of the database home (nil: the statement's).
local function named(session, name, home)
  local dom = require("flatql.domain").of_cast(session, name, home)
  return dom and dom.structured and dom or nil
end

-- What makes the value an attribute of dom stores of one of type t.
local function into(cx, dom, i, node)
  local ty, a = dom.ty, dom.attributes[i]
  local t = overload.type_of(node, cx)
  local col = { name = a.name, type = ty.types[i], domain = dom.fields[i] }
  local conv
  if t then
    local want = ty.own.types[i]
    conv = require("flatql.distinct").into(cx.session, a.name, a.type, want, t, node)
  end
  col.affinity = T.affinity(col.type)
  local check = dom.fields[i] and require("flatql.domain").check
  return function(v)
    if conv then
      v = conv(v)
    end
    local x = T.store(v, col)
    if x == nil then
      local kind = T.typeof(v):upper()
      E.raise("MISMATCH", "cannot store %s value in attribute %s of %s", kind, a.name, dom.name)
    end
    if check then
      check(cx.session, dom.fields[i], x)
    end
    return x
  end
end

---A value of a type of its attributes' defaults (the constructor function, 9075-2 4.7.4, 11.51
---GR 2), compiled. e: the call, whose type is noted.
---@param e table
---@param dom table
---@param cx table
---@param compile function the planner's
---@return table
local function construct(e, dom, cx, compile)
  overload.note_cast(e, overload.key(dom))
  if not dom.instantiable then
    E.raise("UNSUPPORTED", "type %s is not instantiable", dom.name)
  end
  local ty, fs, const = dom.ty, {}, true
  local home = require("flatql.distinct").home(cx.session, dom)
  for i, a in ipairs(dom.attributes) do
    local sql = a.default or dom.fields[i] and dom.fields[i].default
    if sql then
      local node = require("flatql.parser").parse("SELECT " .. sql)[1].columns[1].expr
      node.assigned, node.home = true, home
      local x = compile(node, cx)
      local put, f = into(cx, dom, i, node), x.f
      const = const and x.const or false
      fs[i] = function(row)
        return put(f(row))
      end
    end
  end
  return {
    f = function(row)
      local items = {}
      for i = 1, ty.n do
        items[i] = NULL
        if fs[i] then
          items[i] = fs[i](row)
        end
      end
      return rows.new(items, ty)
    end,
    aff = "object",
    t = dom.key,
    distinct = dom,
    const = const or nil,
  }
end

local function none(name, types, n)
  E.raise("ERROR", "function %s%s does not exist", name, overload.shown(types, n))
end

---NEW t(...) (9075-2 6.19).
---@param e table { name = ".new", type, args }
---@param cx table
---@param compile function
---@return table
function M.new_value(e, cx, compile)
  local dom = named(cx.session, e.type, e.home or cx.home)
  if not dom then
    E.raise("ERROR", 'type "%s" does not exist', e.type)
  end
  ---@cast dom table
  local method, n = require("flatql.method"), #e.args
  if n == 0 and not method.has(cx.session, dom, "constructor", dom.name, 0) then
    return construct(e, dom, cx, compile)
  end
  local x = construct({}, dom, cx, compile)
  local args = { { kind = "compiled", x = x }, unpack(e.args) }
  return method.call(e, dom, "constructor", dom.name, args, cx, compile)
end

---t::m(...) (9075-2 6.18).
---@param e table parsetype.lua's
---@param cx table
---@param compile function
---@return table
function M.static(e, cx, compile)
  local dom = named(cx.session, e.type, e.home or cx.home)
  if not dom then
    E.raise("ERROR", 'type "%s" does not exist', e.type)
  end
  ---@cast dom table
  return require("flatql.method").call(e, dom, "static", e.static, e.args, cx, compile)
end

---x.m of a compiled x that has no attribute m: a method without arguments (9075-2 6.17), compiled;
---nil when its type has none. e: the node its routine is noted by.
---@param x table
---@param name string
---@param cx table
---@param e table?
---@return table?
function M.member(x, name, cx, e)
  local dom = of_key(x.t or overload.type_of({ kind = "compiled", x = x }, cx))
  if not dom then
    return nil
  end
  local method = require("flatql.method")
  if not method.has(cx.session, dom, "instance", name, 0) then
    return nil
  end
  local args = { { kind = "compiled", x = x } }
  local r = method.call(e, dom, "instance", name, args, cx, require("flatql.planner").compile)
  r.t = r.t or overload.type_of(setmetatable({ kind = "call" }, { __index = e }), cx)
  r.name = name
  return r
end

-- x.a (an observer): NULL of NULL; x.a(v) (a mutator): 9075-2 11.52 GR 5, 6.
local function attribute(e, x, dom, i, cx, compile)
  local ty = dom.ty
  if #e.args == 1 then
    local r = require("flatql.sqlrow").field(x, ty.names[i], cx.session, i) --[[@as table]]
    overload.note_cast(e, r.t)
    return r
  end
  local arg = e.args[2]
  if arg.kind == "array" or arg.kind == "vector" then
    arg.assigned = true
  end
  local y = compile(arg, cx)
  local put, f, g = into(cx, dom, i, arg), x.f, y.f
  overload.note_cast(e, dom.key)
  return {
    f = function(row)
      local v = f(row)
      if v == NULL then
        E.raise("ERROR", "null value substituted for mutator subject parameter")
      end
      return rows.with(v, i, put(g(row)))
    end,
    aff = "object",
    t = dom.key,
    distinct = dom,
    const = x.const and y.const or nil,
  }
end

---x.method(...) (9075-2 6.17), its value the first argument.
---@param e table parsetype.lua's
---@param cx table
---@param compile function
---@return table
function M.method(e, cx, compile)
  local x = compile(e.args[1], cx)
  local t = overload.type_of(e.args[1], cx)
  local dom = of_key(t)
  if not dom then
    E.raise("ERROR", "type %s has no methods", overload.name(t))
  end
  ---@cast dom table
  local i = rows.place(dom.ty, e.method)
  local method, n = require("flatql.method"), #e.args - 1
  if i and n == 1 and method.has(cx.session, dom, "instance", e.method, 1) then
    compile(e.args[2], cx) -- (a value the attribute may not have is the method's)
    local a, b = overload.type_of(e.args[2], cx), dom.ty.own.types[i]
    if a and not overload.precedence(a, b) and not overload.precedence(b, a) then
      i = nil
    end
  end
  if (not i or n > 1) and method.has(cx.session, dom, "instance", e.method) then
    return method.call(e, dom, "instance", e.method, e.args, cx, compile)
  elseif not i and #e.args == 1 and e.method:lower() == "specifictype" then
    overload.note_cast(e, "VARCHAR")
    return M.specific_type(x, cx.session)
  elseif not i or #e.args > 2 then
    local types = {}
    for k = 2, #e.args do
      compile(e.args[k], cx)
      types[k - 1] = overload.type_of(e.args[k], cx)
    end
    none(dom.name .. "." .. e.method, types, #e.args - 1)
  end
  return attribute(e, x, dom, i, cx, compile)
end

---x.SPECIFICTYPE (9075-2 6.30 GR 12): the name of the most specific type of its value.
---@param x table compiled
---@param session table
---@return table
function M.specific_type(x, session)
  local f, quote = x.f, function(s)
    return '"' .. s:gsub('"', '""') .. '"'
  end
  return {
    f = function(row)
      local v = f(row)
      if v == NULL then
        return NULL
      end
      local dom = of_key(v.ty.key) --[[@as table]]
      local schema = require("flatql.distinct").home(session, dom)
      return quote("flatql") .. "." .. quote(schema) .. "." .. quote(dom.name)
    end,
    aff = "text",
    t = "VARCHAR",
  }
end

-- A value's structured type and a type that is to be a subtype of it, by its name.
local function subtype(e, name, x, cx)
  local dom = named(cx.session, name, e.home or cx.home)
  if not dom then
    E.raise("ERROR", 'type "%s" does not exist', name)
  end
  ---@cast dom table
  local t = overload.type_of(x, cx)
  if overload.supertype(t, dom.key) ~= t then
    E.raise("ERROR", "type %s is no subtype of %s", dom.name, overload.name(t))
  end
  return dom
end

---CURRENT_TRANSFORM_GROUP_FOR_TYPE t.
---@param e table
---@param cx table
---@return table
function M.transform_group(e, cx)
  return require("flatql.transform").current(e, cx)
end

---TREAT(x AS t) (9075-2 6.16): x, which must be of the type t or a subtype of it.
---@param e table
---@param cx table
---@param compile function
---@return table
function M.treat(e, cx, compile)
  if T.ref_type(e.type) then
    return require("flatql.reference").treat(e, cx, compile)
  end
  local x = compile(e.args[1], cx)
  local dom, f = subtype(e, e.type, e.args[1], cx), x.f
  overload.note_cast(e, dom.key)
  return {
    f = function(row)
      local v = f(row)
      if v ~= NULL and not rows.is_a(v.ty, dom.ty) then
        E.raise(
          "ERROR",
          "invalid target type specification: a value of type %s is not of type %s",
          v.ty.title,
          dom.name
        )
      end
      return v
    end,
    aff = "object",
    t = dom.key,
    distinct = dom,
    const = x.const,
  }
end

---x IS OF (t, ONLY u, ...) (9075-2 8.19).
---@param e table
---@param cx table
---@param compile function
---@return table
function M.is_of(e, cx, compile)
  local x = compile(e.args[1], cx)
  local f, types = x.f, {}
  for i, t in ipairs(e.types) do
    types[i] = subtype(e, t.type, e.args[1], cx).ty
  end
  overload.note_cast(e, "BOOLEAN")
  return {
    f = function(row)
      local v = f(row)
      if v == NULL then
        return NULL
      end
      for i, ty in ipairs(types) do
        if v.ty == ty or not e.types[i].only and rows.is_a(v.ty, ty) then
          return true
        end
      end
      return false
    end,
    const = x.const,
  }
end

---The type whose constructor a call without arguments is, t() (9075-2 11.51 GR 2), or nil.
---@param session table
---@param e table
---@param home string?
---@return table? dom
function M.called(session, e, home)
  if e.star or e.std or e.over or e.distinct or e.method or e.new or #(e.args or {}) > 0 then
    return nil
  end
  return named(session, (e.schema and e.schema .. "." or "") .. e.name, home)
end

---A call that no database's routine is: t(), or c.method(...) of the column c, which the parser
---takes for a function of a database c. Nil when it is neither.
---@param e table
---@param cx table
---@param compile function
---@return table?
function M.call(e, cx, compile)
  local session, home = cx.session, e.home or cx.home
  local dom = M.called(session, e, home)
  if not dom and not e.schema or e.star or e.std or e.over then
    return nil
  elseif require("flatql.routine").find(session, e.name, home, e.schema) then
    return nil
  elseif dom then
    return construct(e, dom, cx, compile)
  end
  local of = { kind = "column", name = e.schema, tok = e.schema_tok }
  local ok, x = pcall(compile, of, cx)
  if not ok or x.aff ~= "object" then
    return nil
  end
  local node = require("flatql.parsetype").call(of, e.name, e.args, e)
  local r = compile(node, cx)
  overload.note_cast(e, overload.type_of(node, cx))
  overload.note(e, overload.noted(node))
  return r
end

-- CREATE TYPE -----------------------------------------------------------------------------

---An attribute CREATE TYPE or ALTER TYPE makes is one (11.52): its name, type and collation. d, sc,
---schema: the database of its type.
---@param session table
---@param a table { name, type, collate? }
---@param d table
---@param sc string
---@param schema string
function M.check_attribute(session, a, d, sc, schema)
  require("flatql.sysversion").check_name(a.name)
  local dom = d.catalog:domain(sc, a.type)
  local other = not dom and require("flatql.domain").of_cast(session, a.type)
  if other or not dom and not overload.designator(session, a.type) then
    E.raise("ERROR", 'type "%s" does not exist', a.type)
  elseif not dom and require("flatql.xtype").resolve(session.realm, a.type) then
    E.raise("UNSUPPORTED", "an attribute of the type %s is not supported", a.type)
  end
  require("flatql.usercharset").known(session, a.type, schema)
  T.check_parameters(dom and dom.base or a.type)
  require("flatql.reference").check(session, a.type, schema)
  if a.collate then
    if T.affinity(dom and dom.base or a.type) ~= "TEXT" then
      E.raise("ERROR", "collations are not supported by type %s", a.type)
    end
    require("flatql.collation").check(session, a.collate, schema)
  end
end

---An attribute as it is kept: of the schema's default character set (usercharset.lua).
---@param session table
---@param a table
---@param schema string
---@return table
function M.kept_attribute(session, a, schema)
  local ty = require("flatql.usercharset").declared(session, a.type, schema)
  return ty == a.type and a or setmetatable({ type = ty }, { __index = a })
end

---The defaults of a type's attributes are values of their types.
---@param session table
---@param dom table
---@param schema string
function M.check_defaults(session, dom, schema)
  local planner = require("flatql.planner")
  local cx = planner.context(session, nil, function()
    return NULL
  end)
  cx.home = schema
  if dom.instantiable then
    construct({ kind = "call", name = ".new", args = {} }, dom, cx, planner.compile).f({})
  end
end

---CREATE TYPE [db.]t AS (name type, ...) options (9075-2 11.51). schema, d, sc: its database, where
---nothing has its name.
---@param session table
---@param s table
---@param schema string
---@param d table
---@param sc string
function M.create(session, s, schema, d, sc)
  local domain = require("flatql.domain")
  local attributes = {}
  for i, a in ipairs(s.attributes) do
    attributes[i] = M.kept_attribute(session, a, schema)
  end
  s = setmetatable({ attributes = attributes }, { __index = s })
  local super = s.under and (s.under.schema and s.under.schema .. "." or "") .. s.under.name
  if super then
    local of = domain.of_cast(session, super, schema) or domain.of_cast(session, super)
    if not of then
      E.raise("ERROR", 'type "%s" does not exist', s.under.name)
    elseif not of.structured then
      E.raise("ERROR", "type %s has no subtypes: it is no structured type", of.name)
    elseif of.final then
      E.raise("ERROR", "type %s is final: it has no subtypes", of.name)
    elseif d.catalog:domain(sc, super) ~= of then
      E.raise("UNSUPPORTED", "a subtype of a type of another database is not supported")
    end
    ---@cast of table
    for _, a in ipairs(s.attributes) do
      if rows.place(of.ty, a.name) then
        E.raise("ERROR", 'attribute "%s" of type %s specified more than once', a.name, of.name)
      end
    end
  end
  -- An attribute that is a reference to the type itself (S026) is checked when it is there.
  local later = {}
  for _, a in ipairs(s.attributes) do
    local own = T.refs
      and domain.mentions(a.type, function(t)
        local at, name = require("flatql.catalog").type_parts(t)
        return (name or t):lower() == s.name:lower() and (not at or at:lower() == schema:lower())
      end)
    if
      own
      and not T.ref_type(a.type)
      and not T.collection_type(a.type)
      and not T.row_type(a.type)
    then
      own = false
    end
    if own then
      later[#later + 1] = a
    else
      M.check_attribute(session, a, d, sc, schema)
    end
  end
  local row = { sc, s.name, NULL, NULL, NULL, encoded(s.attributes) }
  row[7], row[8], row[9] = s.final ~= false, s.instantiable ~= false, super or NULL
  row[10] = require("flatql.method").specified(s, d, sc, schema, session)
  row[11], row[12], row[13] = NULL, NULL, require("flatql.reference").written(s)
  row[14] = NULL -- (CREATE TRANSFORM's)
  session.journal:push(d.catalog:insert_rows({ { "types", row } }))
  local dom = assert(d.catalog:domain(sc, s.name))
  for _, a in ipairs(later) do
    M.check_attribute(session, a, d, sc, schema)
  end
  require("flatql.reference").check_made(session, s, dom)
  M.check_defaults(session, dom, schema)
  require("flatql.method").check(session, dom)
end

return M
