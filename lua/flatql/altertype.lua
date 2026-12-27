-- ALTER TYPE (the standard's S024; 9075-2 11.53 to 11.58): the attributes and the methods'
-- specifications of a structured type, and PostgreSQL's RENAME TO, RENAME ATTRIBUTE and ALTER
-- ATTRIBUTE ... TYPE.
--
-- The attributes of a type change while no column has values of it: of the type, a supertype or a
-- subtype, at any depth (11.54 SR 3 to 5, 11.55 SR 5 to 7). A new name of the type or of an
-- attribute is given to the values there are, and written to the files that have it (renewed).
--
-- What used an attribute is found by planning the texts of all objects before and after the change:
-- one that planned and no longer does refuses it.
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local distinct = require("flatql.distinct")
local domain = require("flatql.domain")
local method = require("flatql.method")
local ordering = require("flatql.ordering")
local overload = require("flatql.overload")
local rows = require("flatql.rowvalue")
local structured = require("flatql.structured")

local NULL = T.NULL
local lower = catalog.lower
local M = {}

local function changed(text, ...)
  E.raise("UNSUPPORTED", 'cannot alter type "%s" because ' .. text, ...)
end

-- The type a statement names: { schema (the session's name of its database), d, sc, row, dom,
-- family (the rows of the types it is under and of its subtypes, itself the first) }.
local function find(session, s)
  local x = distinct.find(session, s.schema, s.name)
  if not x then
    E.raise("ERROR", 'type "%s" does not exist', s.name)
  end
  ---@cast x table
  x.dom = x.d.catalog:domain(x.sc, tostring(x.row[2]))
  x.family = structured.family(x.d.catalog, x.row)
  return x
end

-- Whether a type is one of some (set: their rows), or has one in it at any depth: as its elements,
-- its fields, its source, an attribute. wide: also an attribute that only a value of one of its
-- subtypes has.
local function reaches(cat, schema, typename, set, wide, seen)
  return domain.mentions(typename, function(t)
    local r, is_type = cat:domain_row(schema, t)
    if not r or seen[r] then
      return false
    elseif set[r] then
      return true
    end
    seen[r] = true
    if not (is_type and structured.attributes(r)) then
      return reaches(cat, r[1], r[3], set, wide, seen)
    end
    local list = wide and structured.family(cat, r) or { r }
    while not wide and type(list[#list][9]) == "string" do
      list[#list + 1] = cat:domain_row(r[1], list[#list][9])
    end
    for _, u in ipairs(list) do
      if set[u] then
        return true
      end
      for _, a in ipairs(structured.attributes(u) or {}) do
        if reaches(cat, u[1], a.type, set, wide, seen) then
          return true
        end
      end
    end
    return false
  end, true)
end

local function set_of(list)
  local set = {}
  for _, r in ipairs(list) do
    set[r] = true
  end
  return set
end

-- The rows of flatql.columns whose values may be of the type or of one of its family.
local function columns(x)
  local out, set = {}, set_of(x.family)
  for _, c in ipairs(x.d.catalog.rows.columns) do
    if reaches(x.d.catalog, c[1], c[5], set, true, {}) then
      out[#out + 1] = c
    end
  end
  return out
end

-- Nothing keeps a value of the type: no column, nor an index or a generated column that computes
-- one.
local function unused(session, x)
  local c = columns(x)[1]
  if c then
    changed('column "%s.%s" uses it', x.dom.name, c[2], c[4])
  end
  local cat, set = x.d.catalog, set_of(x.family)
  for _, r in ipairs(cat.rows.types) do
    if set[r] or reaches(cat, r[1], r[2], set, true, {}) then
      for _, o in ipairs(distinct.uses(session, { d = x.d, sc = r[1], row = r })) do
        if o.kind == "expr" or o.kind == "where" or o.kind == "generated" then
          changed("%s uses it", x.dom.name, o.label)
        end
      end
    end
  end
end

-- The tables of the type and of its subtypes, which only CASCADE changes with it: follow(change),
-- an ALTER TABLE of each.
-- A view's columns are its query's: only a new name of an attribute goes with it.
local function typed_tables(session, x, s)
  local set = {}
  for _, r in ipairs(x.family) do
    set[r] = structured.under(x.d.catalog:domain(r[1], r[2]).ty, x.dom.key) or nil
  end
  local list = {}
  for _, r in ipairs(require("flatql.typedtable").of(x.d.catalog, set)) do
    if r[3] ~= "view" then
      list[#list + 1] = r
    elseif s.action ~= "rename_attribute" then
      E.raise("ERROR", 'cannot alter type "%s" because it is the type of view %s', x.dom.name, r[2])
    end
  end
  if list[1] and not s.cascade then
    E.raise("ERROR", 'cannot alter type "%s" because it is the type of a typed table', x.dom.name)
  end
  return function(change)
    require("flatql.typedtable").follow(session, x, list, change)
  end
end

-- change(), after which every object plans that did before.
local function guarded(session, x, change, dropped)
  local callers, before = require("flatql.callers"), {}
  local function place(o)
    return table.concat({ o.schema, o.label, tostring(o.kind), tostring(o.row[4]) }, "\0")
  end
  callers.each_object(session, "", function(o, _, planned)
    before[place(o)] = planned
  end, true)
  change()
  callers.each_object(session, "", function(o, _, planned)
    if before[place(o)] and not planned then
      if dropped then
        local text = "cannot drop attribute %s of type %s because %s depends on it"
        E.raise("ERROR", text, dropped, x.dom.name, o.label)
      end
      changed("%s uses it", x.dom.name, o.label)
    end
  end, true)
end

-- The type's row with other values, { [column] = value }.
local function put(session, x, values)
  session.journal:push(x.d.catalog:edit({ "types" }, function(_, r)
    if r ~= x.row then
      return nil
    end
    local copy = {}
    for k = 1, #catalog.SYSTEM.types do
      copy[k] = r[k] == nil and NULL or r[k]
      if values[k] ~= nil then
        copy[k] = values[k]
      end
    end
    return copy
  end))
end

-- The types of a family after a change, as the catalog has them now: the type's row first.
local function again(session, x)
  return find(session, { schema = x.schema, name = tostring(x.row[2]) })
end

-- The type with other attributes: their defaults are values of their types, the function EQUALS of
-- an ordering by STATE compares them all.
local function put_attributes(session, x, list, keep_equals)
  put(session, x, { [6] = structured.encoded(list), [13] = x.reference })
  local now = again(session, x)
  for _, r in ipairs(now.family) do
    structured.check_defaults(session, now.d.catalog:domain(r[1], r[2]), now.schema)
  end
  if not keep_equals then
    ordering.remake(session, now)
  end
  return now
end

-- The attribute of a name a type has itself: its place, the type's own attributes.
local function attribute(x, name, verb)
  local list, at = structured.attributes(x.row) or {}, nil
  for i, a in ipairs(list) do
    a.default_sql = a.default
    at = lower(a.name) == lower(name) and i or at
  end
  if not at and rows.place(x.dom.ty, name) then
    E.raise("ERROR", 'cannot %s inherited attribute "%s"', verb, name)
  end
  return at, list
end

local function need(x, name, verb)
  local i, list = attribute(x, name, verb)
  if not i then
    E.raise("ERROR", 'attribute "%s" of type %s does not exist', name, x.dom.name)
  end
  ---@cast i integer
  return i, list
end

-- No type of the family has an attribute or a method of a name (11.54 SR 6, 7).
local function refuse_name(session, x, a)
  for _, r in ipairs(x.family) do
    local dom = x.d.catalog:domain(r[1], r[2])
    if rows.place(dom.ty, a.name) then
      E.raise("ERROR", 'attribute "%s" of type %s already exists', a.name, dom.name)
    end
  end
  method.refuse_attribute(session, x.dom, a)
end

-- The attributes references to the type are made of (REF FROM): whether a is one of them; an error
-- with verb.
local function represents(x, name, verb)
  local rep = require("flatql.reference").representation(x.row) or {}
  for i, n in ipairs(rep.from or {}) do
    if lower(n) == lower(name) then
      if verb then
        local text = "cannot %s attribute %s: references to type %s are made of it"
        E.raise("ERROR", text, verb, n, x.dom.name)
      end
      return i, rep
    end
  end
  return nil, rep
end

local ACTIONS = {}

-- ADD ATTRIBUTE a type [DEFAULT x] [COLLATE c] (11.54).
function ACTIONS.add_attribute(session, x, s)
  local a = s.attribute
  a = structured.kept_attribute(session, a, x.schema)
  structured.check_attribute(session, a, x.d, x.sc, x.schema)
  refuse_name(session, x, a)
  local under = {}
  for _, r in ipairs(x.family) do
    local dom = x.d.catalog:domain(r[1], r[2])
    under[r] = rows.is_a(dom.ty, x.dom.ty) or nil
  end
  if reaches(x.d.catalog, x.sc, a.type, under, false, {}) then
    E.raise("ERROR", "type %s cannot be made an attribute of itself", x.dom.name)
  end
  unused(session, x)
  local follow = typed_tables(session, x, s)
  guarded(session, x, function()
    local _, list = attribute(x, a.name, "add")
    list[#list + 1] = a
    put_attributes(session, x, list)
    local def = { notnull = false, unique = false, autoincrement = false }
    def.name, def.type, def.collate = a.name, a.type, a.collate
    def.default, def.default_sql = a.default, a.default_sql
    follow({ action = "add_column", def = def, unique = {}, checks = {} })
  end)
end

-- DROP ATTRIBUTE [IF EXISTS] a RESTRICT (11.55).
function ACTIONS.drop_attribute(session, x, s)
  local i, list = attribute(x, s.name, "drop")
  if not i and s.if_exists then
    local text = 'attribute "%s" of type %s does not exist, skipping'
    require("flatql.declare").notify(session, "notice", text, s.name, x.dom.name)
    return
  end
  i = i or need(x, s.name, "drop")
  if x.dom.ty.n == 1 then
    E.raise("ERROR", "cannot drop attribute %s, the only one of type %s", s.name, x.dom.name)
  end
  represents(x, s.name, "drop")
  unused(session, x)
  local follow = typed_tables(session, x, s)
  guarded(session, x, function()
    table.remove(list, i)
    put_attributes(session, x, list, true)
    follow({ action = "drop_column", column = s.name })
  end, s.name)
end

-- ALTER ATTRIBUTE a [SET DATA] TYPE type [COLLATE c] (PostgreSQL's).
function ACTIONS.alter_attribute(session, x, s)
  local i, list = need(x, s.attribute.name, "alter")
  local a = { name = list[i].name, type = s.attribute.type, collate = s.attribute.collate }
  a.default_sql = list[i].default
  a = structured.kept_attribute(session, a, x.schema)
  structured.check_attribute(session, a, x.d, x.sc, x.schema)
  if reaches(x.d.catalog, x.sc, a.type, { [x.row] = true }, false, {}) then
    E.raise("ERROR", "type %s cannot be made an attribute of itself", x.dom.name)
  end
  method.refuse_attribute(session, x.dom, a)
  represents(x, a.name, "alter")
  unused(session, x)
  local follow = typed_tables(session, x, s)
  guarded(session, x, function()
    list[i] = a
    put_attributes(session, x, list)
    follow({ action = "set_type", column = a.name, type = a.type, collate = a.collate })
  end)
end

-- Values under new names ----------------------------------------------------------------------

-- A value of the type dom, which the catalog has now, made of one of before: of the types of now.
-- to: the designators of now by those of before. renamed(ty, declared): whether what a file has of
-- a value of the type ty, where declared is, is another now; second, whether it has such a value.
local function renewed(dom, v, to, renamed)
  if v == NULL or type(v) ~= "table" or not dom then
    return v, false
  end
  local ty, other = nil, false
  if dom.structured then
    local declared = dom.ty
    dom = assert(structured.of(to[v.ty.key] or v.ty.key))
    ty, other = dom.ty, renamed(dom.ty, declared)
  elseif dom.fields then
    ty = T.row_type(dom.base)
  elseif not dom.element then
    return v, false
  end
  local items = {}
  for i = 1, v.n do
    local x, o =
      renewed(dom.fields and dom.fields[i] or not dom.fields and dom.element, v[i], to, renamed)
    items[i], other = x, other or o
  end
  if ty then
    return rows.new(items, ty), other
  end
  local of = T.collection_type(dom.base)
  return require("flatql.array").new(items, v.n, of, getmetatable(v)), other
end

-- The stores of the tables with values of the type or its family, read before a change of names;
-- the function that puts the new ones in their place after it.
local function stores(session, x, renamed)
  local list, by = {}, {}
  local cat = x.d.catalog
  for _, c in ipairs(columns(x)) do
    local schema = session.dbs:name_of(x.d, c[1])
    local key = schema .. "\0" .. lower(c[2])
    if not by[key] then
      local _, def, st = session.dbs:find(schema, c[2])
      by[key] = { schema = schema, sc = c[1], name = c[2], cids = {} }
      if st and not def.view and not def.foreign then
        session.dbs:materialize(st)
        by[key].st, list[#list + 1] = st, by[key]
      end
    end
    local cids = by[key].cids
    cids[#cids + 1] = c[3] + 1
  end
  local keys = {}
  for k, r in ipairs(x.family) do
    keys[k] = cat:domain(r[1], r[2]).key
  end
  return function(now)
    local to = {}
    for _, r in ipairs(cat.rows.types) do
      cat:domain(r[1], r[2]) -- (known by its designator from now on)
    end
    to[keys[1]] = now.dom.key
    ordering.enter(session, true)
    local storage = require("flatql.storage")
    for _, t in ipairs(list) do
      local def = assert(cat:def(t.sc, t.name))
      local map = {}
      for cid = 1, #def.columns do
        map[cid] = cid
      end
      local st = storage.altered(t.st, def, map, nil, nil)
      local function each(row)
        for _, cid in ipairs(t.cids) do
          row[cid] = renewed(def.columns[cid].domain, row[cid], to, renamed)
        end
      end
      for _, row in ipairs(require("flatql.sysversion").all(st)) do
        each(row)
      end
      for _, row in pairs(st.orig or {}) do -- (what the file has: written again when it is another)
        for _, cid in ipairs(t.cids) do
          local v, other = renewed(def.columns[cid].domain, row[cid], to, renamed)
          if not other then
            row[cid] = v
          end
        end
      end
      session.journal:push(session.dbs:replace_store(t.schema, t.name, st))
    end
  end
end

-- RENAME ATTRIBUTE a TO b (PostgreSQL's).
function ACTIONS.rename_attribute(session, x, s)
  local i, list = need(x, s.name, "rename")
  local a = { name = s.new, type = list[i].type }
  refuse_name(session, x, a)
  local put_stores = stores(session, x, function(ty)
    return rows.place(ty, s.new) ~= nil and structured.under(ty, x.dom.key)
  end)
  local follow = typed_tables(session, x, s)
  local k, rep = represents(x, s.name)
  if k then
    rep.from[k] = s.new
    x.reference = require("flatql.reference").written({ reference = rep })
  end
  guarded(session, x, function()
    list[i].name = s.new
    put_stores(put_attributes(session, x, list))
    follow({ action = "rename_column", column = s.name, new = s.new })
  end)
end

-- RENAME TO t (PostgreSQL's): what names it, the constructor's calls too, has the new name.
function ACTIONS.rename(session, x, s)
  local name = lower(s.new)
  local put_stores = stores(session, x, function(ty, declared)
    return ty ~= declared and lower(ty.title) == name
  end)
  domain.rename_type(session, x, s.new)
  local now = find(session, { schema = x.schema, name = s.new })
  if not x.dom.structured then
    distinct.check_functions(session, now.schema, now.dom)
  end
  put_stores(now)
end

-- Methods -------------------------------------------------------------------------------------

-- ADD [OVERRIDING] METHOD ... (11.56, 11.57).
function ACTIONS.add_method(session, x, s)
  local specs = method.specified({ methods = { s.method } }, x.d, x.sc, x.schema, session, x.row)
  put(session, x, { [10] = specs })
  local now = again(session, x)
  for _, r in ipairs(now.family) do
    method.check(session, now.d.catalog:domain(r[1], r[2]))
  end
end

-- DROP [INSTANCE | STATIC | CONSTRUCTOR] METHOD m [(types)] RESTRICT, or SPECIFIC METHOD (11.58).
function ACTIONS.drop_method(session, x, s)
  put(session, x, { [10] = method.without(session, x, s) })
end

local STRUCTURED = { add_method = false, drop_method = false, rename = false }

---ALTER TYPE [db.]t action, ...
---@param session table
---@param s table parsetype.lua's
---@return integer
function M.run(session, s)
  for _, a in ipairs(s.actions) do
    local x = find(session, s)
    distinct.writable(session, x.schema)
    if not x.dom.structured and a.action ~= "rename" then
      if STRUCTURED[a.action] == false then
        E.raise("UNSUPPORTED", "a method of a distinct type is not supported")
      end
      E.raise("ERROR", "type %s is no structured type", overload.name(x.dom.key))
    end
    ACTIONS[a.action](session, x, a)
  end
  return 0
end

return M
