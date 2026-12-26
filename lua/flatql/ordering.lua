-- User-defined orderings (the standard's S251; 9075-2 4.7.5, 8.2 GR 1 b iv, 11.65, 11.66):
-- CREATE ORDERING FOR a structured type says how its values are compared, by a function of two of
-- them that gives -1, 0 or 1 (RELATIVE), by what a function gives for each (MAP), or attribute by
-- attribute, a NULL making it unknown (STATE); EQUALS ONLY leaves them without an order.
--
-- A type's own, else that of the nearest type it is under, is its comparison type's; without one
-- its values are compared attribute by attribute (rowvalue.lua compare), as PostgreSQL does. It is
-- in the type's row of flatql.types: ordering ("ORDER FULL BY MAP"...) and ordering_routine, the
-- specific name of its function.
--
-- Values are compared where no session is known (types.lua compare, key), so rowvalue.orderings has
-- those of the session whose statement runs (enter). A key is of what MAP's function gives, or of
-- the first value seen that RELATIVE's says is equal. When an ordering, or a function, changes, the
-- indexes over its values are filled again (enter, check_indexes).
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local overload = require("flatql.overload")
local rows = require("flatql.rowvalue")

local NULL = T.NULL
local lower = catalog.lower
local M = {}

-- The places in a row of flatql.types.
local FORM, ROUTINE = 11, 12

local FORMS = {
  ["EQUALS ONLY BY STATE"] = { equals = true, by = "STATE" },
  ["EQUALS ONLY BY MAP"] = { equals = true, by = "MAP" },
  ["EQUALS ONLY BY RELATIVE"] = { equals = true, by = "RELATIVE" },
  ["ORDER FULL BY MAP"] = { equals = false, by = "MAP" },
  ["ORDER FULL BY RELATIVE"] = { equals = false, by = "RELATIVE" },
}

---What a type's row says of its ordering: { equals, by }; nil without one, false when it is
---written wrong.
---@param row table
---@return table|false|nil
function M.form(row)
  if row[FORM] == nil or row[FORM] == NULL then
    return nil
  end
  local form = FORMS[row[FORM]]
  return form and type(row[ROUTINE]) == "string" and type(row[6]) == "string" and form or false
end

---The routine of a type's ordering, routine.lua's { schema, d, sc, row }, or nil.
---@param d table its unit
---@param row table
---@param schema string? the session's name of its database
---@return table?
function M.routine_of(d, row, schema)
  for _, r in ipairs(d.catalog.rows.routines) do
    if r[1] == row[1] and lower(tostring(r[12])) == lower(tostring(row[ROUTINE])) then
      return { schema = schema or row[1], d = d, sc = row[1], row = r }
    end
  end
  return nil
end

-- fn(d, row, form) for each ordering of the session's databases.
local function each(session, fn)
  for _, d in ipairs(require("flatql.distinct").units(session)) do
    for _, row in ipairs(d.catalog.rows.types) do
      local form = M.form(row)
      if form then
        fn(d, row, form)
      end
    end
  end
end

-- Comparing -------------------------------------------------------------------------------

-- What calls the function of an ordering, with n values.
local function caller(session, o, n)
  local planner = require("flatql.planner")
  local cx = planner.context(session, nil, function()
    return NULL
  end)
  local vals, args = {}, {}
  for k = 1, n do
    args[k] = {
      kind = "compiled",
      x = {
        f = function()
          return vals[k]
        end,
        aff = "object",
        t = o.key,
      },
    }
  end
  local r = o.routine
  local x = require("flatql.routine").call(
    { kind = "call", name = r.row[2], args = args },
    cx,
    r,
    planner.compile
  )
  return function(a, b)
    vals[1], vals[2] = a, b
    return x.f({})
  end
end

-- What MAP's function gives for a value, once for each while the function stays the same.
local function mapped(o, v)
  local x = o.cache[v]
  if x == nil then
    o.fn = o.fn or caller(o.session, o, 1)
    x = o.fn(v)
    if o.padded and type(x) == "string" then
      x = x:gsub(" +$", "")
    end
    o.cache[v] = x
  end
  return x
end

local function related(o, a, b)
  o.fn = o.fn or caller(o.session, o, 2)
  return o.fn(a, b)
end

---The ordering of a value's type: its own or the nearest supertype's; nil without one.
---@param ty table
---@return table?
local function of(ty)
  local all = rows.orderings or {}
  for k = #ty.path, 1, -1 do
    local o = all[ty.path[k].key]
    if o then
      return o
    end
  end
  return nil
end

---How many attributes STATE compares: those of the type it is for, a subtype's not (11.65 GR 1 c);
---nil when a value has another ordering.
---@param v table
---@return integer?
function M.state(v)
  local o = of(v.ty)
  for _, p in ipairs(o and o.by == "STATE" and v.ty.path or {}) do
    ---@cast o table
    if p.key == o.key then
      return p.n
    end
  end
  return nil
end

-- Two values by their orderings: -1, 0, 1, or NULL when that is unknown; nil when they are compared
-- attribute by attribute.
local function result(a, b)
  local o, p = of(a.ty), of(b.ty)
  if not o or not p or o.by ~= p.by or o.by == "STATE" then
    return nil
  elseif o.by == "MAP" then
    local x, y = mapped(o, a), mapped(p, b)
    if x == NULL or y == NULL then
      return NULL
    end
    return T.compare(T.beside(x, y))
  end
  local c = related(o, a, b)
  if c == NULL then
    return NULL
  end
  local n = T.realvalue(c)
  return n < 0 and -1 or n > 0 and 1 or 0
end

---rowvalue.lua compare's, for two values of structured types: nil when their attributes decide.
---Where a function gives NULL they have an order too, for a sort: those without a value after the
---others.
---@param a table
---@param b table
---@return integer?
function M.compare(a, b)
  local c = result(a, b)
  if c ~= NULL then
    return c --[[@as integer?]]
  end
  local o, p = of(a.ty), of(b.ty)
  if o and p and o.by == "MAP" then
    local x, y = mapped(o, a), mapped(p, b)
    return x == y and 0 or x == NULL and 1 or -1
  end
  return nil
end

---Whether a comparison of them is unknown, but for STATE's, whose attributes say so: nil.
---@param a table
---@param b table
---@return boolean?
function M.unknown(a, b)
  local o = of(a.ty)
  if o and o.by == "STATE" then
    return nil
  end
  return result(a, b) == NULL
end

---rowvalue.lua key's of a value of a structured type: nil when its attributes make it.
---@param v table
---@return string?
function M.key(v)
  local o = of(v.ty)
  if not o or o.by == "STATE" then
    return nil
  elseif o.by == "MAP" then
    return "\255o" .. lower(v.ty.path[1].key) .. "\0" .. T.tuple_key({ mapped(o, v) }, 1)
  end
  local n = o.cache[v]
  for i = n and 0 or 1, n and 0 or #o.seen do
    if related(o, o.seen[i], v) == 0 then
      n = i
      break
    end
  end
  if not n then
    n = #o.seen + 1
    o.seen[n] = v
  end
  o.cache[v] = n
  return "\255o" .. lower(v.ty.path[1].key) .. "\0" .. n
end

-- The first type in a type (its designator) whose ordering test(o) holds for: its name.
local function find(t, test)
  if not (rows.orderings or T.refs) or not t then
    return nil
  end
  local of_elements = overload.element_type(t)
  if of_elements then
    return find(of_elements, test)
  end
  local ty, dom = T.row_type(t), overload.distinct(t)
  if dom and dom.ref then
    -- (9.14 SR 3: references have no order)
    return test({ equals = true, ref = true }) and dom.name or nil
  elseif dom and dom.structured then
    ty = dom.ty
    local o = of(ty)
    if o then
      return test(o) and dom.name or nil
    end
  end
  for i = 1, ty and ty.n or 0 do
    ---@cast ty table
    local name = find(ty.own and ty.own.types[i] or ty.types[i], test)
    if name then
      return name
    end
  end
  return nil
end

local function equals_only(o)
  return o.equals
end

local function ungrouped(o)
  return o.equals and not o.ref
end

local function reading(o)
  return o.reads
end

---The name of the type in a type (its designator) that has EQUALS ONLY, so that its values are
---neither ordered nor grouped (9075-2 9.12 SR 3, 9.14 SR 3); nil when they are.
---@param t string?
---@return string?
function M.unordered(t)
  return find(t, equals_only)
end

---An error when values of a type are not ordered; for an index also when that depends on tables.
---@param t string?
---@param what string the clause, or the function
---@param index boolean?
function M.check(t, what, index)
  local name = M.unordered(t)
  if name and not find(t, ungrouped) then
    E.raise("ERROR", "%s cannot be used with type %s: references have no order", what, name)
  elseif name then
    E.raise("ERROR", "%s cannot be used with type %s: its ordering is EQUALS ONLY", what, name)
  end
  local reads = index and find(t, reading)
  if reads then
    E.raise("ERROR", "%s cannot be used with type %s: its ordering reads tables", what, reads)
  end
end

---Values of a type are ordered or grouped by what: an error when they are not.
---@param t string?
---@param what string
function M.group(t, what)
  if what == "ORDER BY" or find(t, ungrouped) or not M.unordered(t) then
    M.check(t, what, what == "an index")
  end
  M.note(t)
end

-- The session's ------------------------------------------------------------------------------

-- The orderings by their types' designators, and what they and the functions are, as a text.
local function read(session)
  local map, text = nil, {}
  each(session, function(d, row, form)
    local dom = d.catalog:domain(row[1], row[2])
    local r = M.routine_of(d, row, session.dbs:name_of(d, row[1]))
    if dom and r then
      map = map or {}
      local cache = setmetatable({}, { __mode = "k" })
      local o = { session = session, key = dom.key, routine = r, cache = cache, seen = {} }
      o.equals, o.by, o.name = form.equals, form.by, dom.name
      o.reads = require("flatql.usercast").reads(session, r)
      o.padded = r.row[5] ~= NULL and T.padded(r.row[5]) or false
      map[dom.key] = o
      text[#text + 1] = dom.key .. " " .. row[FORM] .. " " .. row[ROUTINE]
    end
  end)
  if map then -- (its function may call others)
    for _, d in ipairs(require("flatql.distinct").units(session)) do
      for _, r in ipairs(d.catalog.rows.routines) do
        text[#text + 1] = tostring(r[9])
      end
    end
  end
  return map, table.concat(text, "\0")
end

-- Whether a table has an index over values of structured types.
local function keyed(def)
  for _, ix in ipairs(def.indexes) do
    for _, cid in ipairs(ix.cols) do
      local col = cid and def.columns[cid]
      if not col or overload.distinct_in(col.domain and col.domain.key or col.type) then
        return true
      end
    end
  end
  return false
end

---The orderings of a session whose statement starts, or whose types have changed: the indexes of
---the tables it has read are filled again when they are others than before. renamed: their types
---have other names only, and the tables with values of them are replaced after it.
---@param session table
---@param renamed boolean?
function M.enter(session, renamed)
  local had = session.orderings
  if not had and not require("flatql.distinct").any(session) then
    rows.orderings = nil
    return
  end
  local gen = tostring(session.dbs:generation()) .. "/" .. tostring(session.realm.generation)
  if not had or had.gen ~= gen then
    local map, text = read(session)
    if had and had.text == text then
      -- What is equal to what stays, in the keys of the indexes too.
      for key, o in pairs(map or {}) do
        o.cache, o.seen = had.map[key].cache, had.map[key].seen
      end
    end
    session.orderings = { gen = gen, map = map, text = text }
    rows.orderings = map
    if had and had.text ~= text and not renamed then
      for _, d in ipairs(require("flatql.distinct").units(session)) do
        for _, st in pairs(d.stores) do
          if st.def and st.idx and keyed(st.def) then
            require("flatql.index").reindex(st)
          end
        end
      end
    end
    return
  end
  for _, o in pairs(had.map or {}) do
    if o.reads then -- (the tables may be others)
      o.cache, o.seen = setmetatable({}, { __mode = "k" }), {}
    end
  end
  rows.orderings = had.map
end

-- What compares ------------------------------------------------------------------------------

---The orderings that the expressions compiled since it was set compare by, by their types; nil when
---nobody asks (users).
---@type table<string, boolean>?
M.used = nil

---An expression just compiled compares or orders values of a type.
---@param t string?
function M.note(t)
  if not M.used or not t or not rows.orderings then
    return
  end
  local of_elements = overload.element_type(t)
  if of_elements then
    return M.note(of_elements)
  end
  local dom, ty = overload.distinct(t), T.row_type(t)
  if dom and dom.structured then
    ty = dom.ty
    local o = of(ty)
    if o then
      M.used[o.key] = true
      return
    end
  end
  for i = 1, ty and ty.n or 0 do
    ---@cast ty table
    M.note(ty.own and ty.own.types[i] or ty.types[i])
  end
end

-- fn(x, used, planned) for each object: the orderings it compares by.
local function each_object(session, fn)
  local outer = M.used
  M.used = {}
  local ok, err = pcall(require("flatql.callers").each_object, session, "", function(x, _, planned)
    local used = M.used
    M.used = {}
    fn(x, used, planned)
  end, true)
  M.used = outer
  if not ok then
    error(err, 0)
  end
end

-- The objects that compare by one of some orderings (keys, a set), for callers.drop.
local function users(session, keys)
  local out = {}
  each_object(session, function(x, used)
    local found = false
    for key in pairs(used) do
      found = found or keys[key] == true
    end
    out[#out + 1] = found and x or nil
  end)
  return out
end

-- CREATE ORDERING and DROP ORDERING -----------------------------------------------------------

-- The structured type a statement is for: its unit, its database there, its row, what
-- Catalog:domain gives. home: the database CREATE SCHEMA makes, with the statement in it.
---@param session table
---@param name string
---@param home string?
---@return table d
---@return string sc
---@return table row
---@return table dom
local function type_for(session, name, home)
  local dom = require("flatql.domain").of_cast(session, name, home)
  if not dom or not dom.key then
    E.raise("ERROR", 'type "%s" does not exist', name)
  elseif not dom.structured then
    E.raise(
      "UNSUPPORTED",
      "an ordering of its own for the distinct type %s is not supported",
      dom.name
    )
  end
  ---@cast dom table
  for _, d in ipairs(require("flatql.distinct").units(session)) do
    local found = d.catalog:domain(dom.schema, dom.name)
    if found and found.key == dom.key then
      return d, dom.schema, d.catalog:domain_row(dom.schema, dom.name), dom
    end
  end
  error("a type of no database")
end

-- The ordering a type is compared by, but for its own: the nearest supertype's row and form.
local function inherited(d, row)
  local up = row
  while type(up[9]) == "string" do
    up = d.catalog:domain_row(up[1], up[9])
    local form = M.form(up)
    if form then
      return up, form
    end
  end
  return nil
end

-- What the function of an ordering must be (11.65 SR 6 b, 7, 8); by: RELATIVE or MAP.
local function check_function(session, r, dom, by, super)
  local routine = require("flatql.routine")
  local s, name = routine.definition(r.row, r.schema), r.row[2]
  local types = overload.signature(session, r, s.params)
  local n = by == "RELATIVE" and 2 or 1
  local good = #types == n and r.row[3] ~= "procedure" and not s.returns_table
  for k = 1, n do
    good = good and types[k] == dom.key
  end
  if by == "RELATIVE" and r.row[3] == "method" then
    E.raise("ERROR", "ordering function %s must not be a method", name)
  elseif not good then
    local many = n == 2 and "two parameters" or "one parameter"
    E.raise("ERROR", "ordering function %s must have %s, of type %s", name, many, dom.name)
  elseif r.row[6] ~= true then
    E.raise("ERROR", "ordering function %s must be DETERMINISTIC", name)
  elseif r.row[8] == "MODIFIES SQL DATA" then
    E.raise("ERROR", "ordering function %s must not be declared %s", name, r.row[8])
  end
  local gives = overload.parameter(session, r.row[5], r.d, r.sc)
  if by == "RELATIVE" then
    if gives ~= "INTEGER" then
      E.raise("ERROR", "ordering function %s must return type integer", name)
    end
    return
  end
  local plain = gives and not overload.distinct_in(gives) and not T.row_type(gives)
  if not plain or overload.element_type(gives) then
    E.raise("ERROR", "ordering function %s must return a predefined type", name)
  end
  local above = super and M.routine_of(r.d, super)
  local theirs = above and overload.parameter(session, above.row[5], r.d, r.sc)
  if
    theirs
    and theirs ~= gives
    and not overload.precedence(theirs, gives)
    and not overload.precedence(gives, theirs)
  then
    local a, b = overload.name(gives), overload.name(theirs)
    E.raise("ERROR", "ordering function %s returns type %s, a supertype's %s", name, a, b)
  end
end

-- The CREATE statement of the function EQUALS of a type by STATE (11.65 GR 1).
local function equals_text(dom, specific)
  local quote = catalog.quote_name
  local terms = { "TRUE", "udt1.SPECIFICTYPE = udt2.SPECIFICTYPE" }
  for i, a in ipairs(dom.attributes) do
    local t = dom.ty.own.types[i]
    local field = dom.fields[i]
    if field and field.structured and not of(field.ty) then
      E.raise("ERROR", "attribute %s is of type %s, which has no ordering", a.name, field.name)
    elseif overload.element_type(t) then
      M.check(t, "STATE")
    end
    local n = quote(a.name)
    terms[#terms + 1] = ("udt1.%s = udt2.%s"):format(n, n)
  end
  local name = quote(dom.name)
  local head = ("CREATE FUNCTION equals (udt1 %s, udt2 %s) RETURNS boolean %sDETERMINISTIC"):format(
    name,
    name,
    specific and "SPECIFIC " .. quote(specific) .. " " or ""
  )
  return head .. " CONTAINS SQL RETURN (" .. table.concat(terms, " AND ") .. ")"
end

-- That function made; its specific name.
local function equals_function(session, x, dom, specific)
  local s = require("flatql.parser").parse(equals_text(dom, specific))[1]
  require("flatql.routine").create(session, s, x.schema)
  local list = x.d.catalog.rows.routines
  return list[#list][12]
end

---After ALTER TYPE changed the attributes of a type: the function EQUALS of its ordering by STATE
---compares those there are.
---@param session table
---@param x table altertype.lua's
function M.remake(session, x)
  local form = M.form(x.row)
  local r = form and form.by == "STATE" and M.routine_of(x.d, x.row, x.schema)
  if not r then
    return
  end
  local named = require("flatql.parser").parse(r.row[9])[1].specific
  local text = equals_text(x.dom, named)
  session.journal:push(x.d.catalog:edit({ "routines" }, function(_, row)
    if row ~= r.row then
      return nil
    end
    local copy = {}
    for k = 1, #catalog.SYSTEM.routines do
      copy[k] = row[k] == nil and NULL or row[k]
    end
    copy[9], copy[11] = text, catalog.now(session)
    return copy
  end))
end

-- The rows of types, a set, with other values in the two places.
local function put(session, d, set, form, name)
  session.journal:push(d.catalog:edit({ "types" }, function(_, r)
    if not set[r] then
      return nil
    end
    local copy = {}
    for k = 1, math.max(#r, ROUTINE) do
      copy[k] = r[k] == nil and NULL or r[k]
    end
    copy[FORM], copy[ROUTINE] = form, name
    return copy
  end))
end

-- The tables with an index over values of structured types, read by the ordering there was (their
-- UNIQUE holds by that one): { def, st }...
local function keyed_tables(session, d)
  local out = {}
  for _, row in ipairs(d.catalog.rows.tables) do
    local def = row[3] == "table" and d.catalog:def(row[1], row[2])
    if def and keyed(def) then
      local _, _, st = session.dbs:find(session.dbs:name_of(d, row[1]), def.name)
      out[#out + 1] = { def = def, st = st }
    end
  end
  return out
end

-- Their indexes are filled by the ordering now: a UNIQUE one may not hold any longer, one of a type
-- that is EQUALS ONLY is none.
local function check_indexes(session, tables)
  M.enter(session)
  for _, t in ipairs(tables) do
    for _, ix in ipairs(t.def.indexes) do
      for _, cid in ipairs(ix.cols) do
        local col = cid and t.def.columns[cid]
        if col then
          M.check(col.domain and col.domain.key or col.type, "an index", true)
        end
      end
    end
    require("flatql.index").reindex(t.st)
  end
end

---CREATE ORDERING FOR t EQUALS ONLY | ORDER FULL BY RELATIVE WITH f | MAP WITH f | STATE [name].
---@param session table
---@param s table parsetype.lua's
---@return integer
function M.create(session, s)
  local distinct, routine = require("flatql.distinct"), require("flatql.routine")
  local d, sc, row, dom = type_for(session, s.type, s.schema)
  local x = { d = d, sc = sc, row = row, schema = session.dbs:name_of(d, sc) }
  distinct.writable(session, x.schema)
  if M.form(row) then
    E.raise("ERROR", "type %s already has an ordering", dom.name)
  end
  local super, above = inherited(d, row)
  if type(row[9]) == "string" then -- (SR 3 to 5)
    if s.by ~= "MAP" then
      E.raise("ERROR", "type %s is a subtype: its ordering must be by MAP", dom.name)
    elseif not above then
      E.raise("ERROR", "type %s must have an ordering, as a supertype of %s", row[9], dom.name)
    elseif above.by ~= "MAP" or above.equals ~= s.equals then
      local form = super and super[FORM]
      E.raise("ERROR", "the ordering of type %s must be %s, as its supertype's", dom.name, form)
    end
  end
  local broken = {}
  each_object(session, function(o, _, planned)
    broken[o.row] = broken[o.row] or {}
    broken[o.row][o.label] = not planned
  end)
  local name
  if s.by == "STATE" then
    if s.specific_schema and session.dbs:need_database(s.specific_schema) ~= x.schema then
      E.raise("ERROR", "the specific name is of the type's database, %s", x.schema)
    end
    name = equals_function(session, x, dom, s.specific)
  else
    local f = s.routine
    local at = f.schema and session.dbs:need_database(f.schema) or x.schema
    local want = { schema = at, name = f.name, types = f.types, specific = f.specific }
    want.of, want.method_kind = f.of, f.method_kind
    local r, shown = routine.designated(session, want, f.kind)
    if not r then
      local text = f.kind == "method" and "method %s does not exist" or "function %s does not exist"
      E.raise("ERROR", text, shown)
    end
    ---@cast r table
    if r.d ~= d or r.sc ~= sc then
      E.raise("ERROR", "an ordering is by a function of its type's database")
    end
    check_function(session, r, dom, s.by, super)
    name = routine.specific(r.row)
  end
  local tables = keyed_tables(session, d)
  put(
    session,
    d,
    { [row] = true },
    (s.equals and "EQUALS ONLY BY " or "ORDER FULL BY ") .. s.by,
    name
  )
  check_indexes(session, tables)
  each_object(session, function(o, _, planned) -- (EQUALS ONLY: what ordered them)
    if not planned and (broken[o.row] or {})[o.label] == false then
      E.raise("ERROR", "cannot create an ordering for type %s: %s orders it", dom.name, o.label)
    end
  end)
  return 0
end

---DROP ORDERING FOR t RESTRICT | CASCADE (11.66): what compares by it keeps it, or goes with it.
---@param session table
---@param s table
---@param run fun(s: table)
---@return integer
function M.drop(session, s, run)
  local d, sc, row, dom = type_for(session, s.type)
  local x = { d = d, sc = sc, row = row, schema = session.dbs:name_of(d, sc) }
  require("flatql.distinct").writable(session, x.schema)
  local form = M.form(row)
  if not form then
    E.raise("ERROR", "type %s has no ordering", dom.name)
  end
  ---@cast form table
  -- (A subtype's own needs it: 11.65 SR 3. They go together, or the values of the subtype would be
  -- compared by this one in between.)
  local set, keys, deps = { [row] = true }, { [dom.key] = true }, {}
  for _, r in ipairs(d.catalog.rows.types) do
    local up = r
    while up and up ~= row and type(up[9]) == "string" do
      up = d.catalog:domain_row(up[1], up[9])
    end
    if r ~= row and up == row and M.form(r) then
      set[r], keys[d.catalog:domain(sc, r[2]).key] = true, true
      deps[#deps + 1] = { label = "ordering of type " .. r[2] }
    end
  end
  for _, o in ipairs(users(session, keys)) do
    deps[#deps + 1] = o
  end
  if #deps > 0 and not s.cascade then
    local text = "cannot drop the ordering of type %s because other objects depend on it"
    E.raise("ERROR", text, dom.name)
  elseif #deps > 0 then
    local what = #deps == 1 and deps[1].label or #deps .. " other objects"
    require("flatql.declare").notify(session, "notice", "drop cascades to %s", what)
    require("flatql.callers").drop(session, function()
      return users(session, keys)[1]
    end, run)
  end
  local r = form.by == "STATE" and M.routine_of(d, row, x.schema)
  put(session, d, set, NULL, NULL)
  M.enter(session)
  if r then -- (the function made with it)
    local names = { { schema = x.schema, name = r.row[12], specific = true } }
    run({ kind = "drop_routine", routine = "function", names = names, cascade = s.cascade })
  end
  return 0
end

---The orderings a routine is the function of, for callers.drop.
---@param session table
---@param row table of flatql.routines
---@return table[]
function M.of_routine(session, row)
  local out = {}
  each(session, function(d, t)
    local r = M.routine_of(d, t)
    if r and r.row == row then
      local schema = session.dbs:name_of(d, t[1])
      local drop = { kind = "drop_ordering", type = schema .. "." .. catalog.quote_name(t[2]) }
      out[#out + 1] =
        { unit = d, row = t, schema = schema, label = "ordering of type " .. t[2], drop = drop }
    end
  end)
  return out
end

---After CREATE OR REPLACE FUNCTION: an ordering's function is still one.
---@param session table
---@param r table routine.lua's
function M.replaced(session, r)
  each(session, function(d, t, form)
    local now = M.routine_of(d, t)
    if now and now.row == r.row then
      if form.by == "STATE" then
        E.raise(
          "ERROR",
          "cannot replace function %s: the ordering of type %s made it",
          r.row[2],
          t[2]
        )
      end
      check_function(session, r, d.catalog:domain(t[1], t[2]), form.by, (inherited(d, t)))
      check_indexes(session, keyed_tables(session, d))
    end
  end)
end

return M
