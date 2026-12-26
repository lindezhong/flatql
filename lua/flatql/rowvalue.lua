-- Rows (the standard's T051; 9075-2 4.8): the values of the types ROW(name type, ...). A value is
--
--   { n = degree, [1..n] = the fields' values, ty = its type, hole = true? } types.ROW_MT
--
-- ty is what types.row_type gives for the type's name: { n, name, names = { }, types = { }, pad }.
-- NULL fields are types.NULL; hole says there is one (or in a field that is a row or an array):
-- such a row equals nothing for certain. A value is never changed: an operation makes another. Its
-- field s, made when asked for, is its text, a JSON object ({"x":1,"y":"a"}), as in the files.
-- One with raw is a part of a JSON value just read (array.lua from_node), its fields not yet made
-- values of their types.
-- types.lua calls this module for the values it finds to be rows.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local arrays = require("flatql.array")
local jsonvalue = require("flatql.jsonvalue")

local NULL, MT = T.NULL, T.ROW_MT
local lower = string.lower

---A row of the type ty of the first ty.n of these items.
---@param items table
---@param ty table
---@return table
function M.new(items, ty)
  local n = ty.n
  local v, hole = { n = n, ty = ty }, nil ---@type table, boolean?
  for i = 1, n do
    local x = items[i]
    v[i] = x
    if x == NULL or type(x) == "table" and T.equals_none(x) then
      hole = not ty.object or nil -- (NULLs of a structured type's value are equal)
    end
  end
  v.hole = hole
  return setmetatable(v, MT)
end

---A row with the names that the type ty has for its fields, of rows of several types (9075-2 9.5
---SR 3): of the branches of a CASE, the queries of a UNION. Any other value as it is.
---@param v any
---@param ty table
---@return any
function M.named(v, ty)
  if not T.is_row(v) or v.ty == ty or v.n ~= ty.n or v.ty.object then
    return v
  end
  local items, same = {}, true
  for i = 1, v.n do
    local of = T.is_row(v[i]) and T.row_type(ty.types[i])
    items[i] = v[i]
    if of then
      items[i] = M.named(v[i], of)
    end
    same = same and items[i] == v[i] and v.ty.names[i] == ty.names[i]
  end
  return same and v or M.new(items, T.make_row_type(ty.names, v.ty.types))
end

-- Subtypes (structured.lua) --------------------------------------------------------------

-- The member of a JSON object, in a file, that names the type of a value whose type is a subtype
-- of the one it is declared with.
M.TYPE = "_flatql_type"

---Whether the structured type ty is of, or a subtype of it (9075-2 4.7.3.4).
---@param ty table
---@param of table
---@return boolean
function M.is_a(ty, of)
  if ty == of then
    return true
  end
  local at = ty.path and of.path and ty.path[#of.path]
  return at ~= nil and at ~= false and at.key == of.key
end

-- The type a JSON object is of where one of the type ty is: the subtype it names, else ty; nil when
-- it names none of its subtypes.
local function named_type(tree, ty)
  local name = tree.t == "o" and ty.object and tree.map[M.TYPE]
  if not name then
    return ty
  end
  local of = name.t == "s" and ty.find(name.v)
  return of and M.is_a(of, ty) and of or nil
end

---The value of the type ty, or of a subtype it names, that a JSON object's tree is; nil for none.
---@param node table
---@param ty table
---@param file boolean?
---@return table?
function M.of_node(node, ty, file)
  local of = named_type(node, ty)
  local items = of and M.members(node, of, file)
  if not of or not items then
    return nil
  end
  return M.new(items, of)
end

-- Text ---------------------------------------------------------------------------------

---The text of a row: a JSON object, its fields' names as the type has them.
---@param v table
---@param item (fun(x: any): string)? the text of a field; arrays.item_text without it
---@return string
function M.text(v, item)
  local out, names = {}, v.ty.names
  item = item or arrays.item_text
  for i = 1, v.n do
    out[i] = jsonvalue.quote(names[i]) .. ":" .. item(v[i])
  end
  return "{" .. table.concat(out, ",") .. "}"
end

---The place of a field by its name, or nil.
---@param ty table
---@param name string
---@return integer?
function M.place(ty, name)
  local l = lower(name)
  for i = 1, ty.n do
    if lower(ty.names[i]) == l then
      return i
    end
  end
  return nil
end

-- What a row of the type ty is made from in a JSON object's tree: its members by the fields' names,
-- a field without one NULL; nil when it is no object, or has another member or one twice.
-- file: as array.lua's from_json.
---@param node table
---@param ty table
---@param file boolean?
---@return table?
function M.members(node, ty, file)
  if node.t ~= "o" then
    return nil
  end
  local out = {}
  for _, key in ipairs(node.keys) do
    if key ~= M.TYPE or not ty.object then
      local at = M.place(ty, key)
      if not at or out[at] ~= nil then
        return nil
      end
      out[at] = arrays.from_node(node.map[key], ty.types[at], file)
    end
  end
  for i = 1, ty.n do
    if out[i] == nil then
      out[i] = NULL
    end
  end
  return out
end

-- Comparison ---------------------------------------------------------------------------

local function trimmed(s)
  return (s:gsub(" +$", ""))
end

-- Two fields, neither NULL, as they compare: of a CHAR(n) without its trailing spaces.
local function beside(a, b, i)
  local x, y = a[i], b[i]
  if a.ty.pad[i] or b.ty.pad[i] then
    x = type(x) == "string" and trimmed(x) or x
    y = type(y) == "string" and trimmed(y) or y
  end
  return T.beside(x, y)
end

---Two values to compare, one of a structured type: JSON beside it (a parameter's Lua table) is read
---as one.
---@param a any
---@param b any
---@return any
---@return any
function M.objects(a, b)
  if T.is_json(b) and T.is_row(a) then
    local ok, v = pcall(M.cast, b, a.ty.name)
    return a, ok and v or b
  elseif T.is_json(a) and T.is_row(b) then
    local ok, v = pcall(M.cast, a, b.ty.name)
    return ok and v or a, b
  end
  return a, b
end

-- The attributes from to upto of two values of structured types, as compare_objects.
local function compare_attributes(a, b, from, upto)
  local colls = a.ty.colls or {}
  for i = from, upto do
    if a[i] == NULL or b[i] == NULL then
      if a[i] ~= b[i] then
        return a[i] == NULL and 1 or -1
      end
    else
      local x, y = beside(a, b, i)
      local coll = type(x) == "string" and type(y) == "string" and colls[i]
      local c = coll and coll.compare(x, y)
        or T.is_row(x) and T.is_row(y) and M.compare(x, y, true)
        or T.compare(x, y)
      if c ~= 0 then
        return c
      end
    end
  end
  return 0
end

---The orderings of the user's of the session that runs a statement (ordering.lua enter); nil
---without one.
---@type table<string, table>?
M.orderings = nil

-- ordering.lua, when a type has one.
local function by_ordering()
  return require("flatql.ordering")
end

-- Whether a = b is unknown, of two values of structured types: never but by an ordering, by whose
-- STATE a NULL attribute makes it so.
local function unknown_objects(a, b)
  local u = false ---@type boolean?
  if M.orderings then
    u = by_ordering().unknown(a, b)
  end
  if u ~= nil then
    return u
  elseif a.ty ~= b.ty then
    return false
  end
  for i = 1, by_ordering().state(a) or a.n do
    if a[i] == NULL or b[i] == NULL then
      u = true
    else
      local x, y = beside(a, b, i)
      if type(x) == "table" and T.unknown(x, y) then
        u = true
      elseif compare_attributes(a, b, i, i) ~= 0 then
        return false
      end
    end
  end
  return u or false
end

-- Two values of structured types, by the user's ordering, else attribute by attribute, NULLs equal
-- and after the others, as PostgreSQL's record_cmp; texts by their attribute's collation. Two of
-- different types are not equal: after the attributes of each supertype they share, the one of that
-- type comes first, then by the names of the subtypes they are of.
local function compare_objects(a, b)
  local by = M.orderings and by_ordering().compare(a, b)
  if by then
    return by
  elseif a.ty == b.ty then
    return compare_attributes(a, b, 1, M.orderings and by_ordering().state(a) or a.n)
  end
  local from = 1
  for k = 1, math.max(#a.ty.path, #b.ty.path) do
    local p, q = a.ty.path[k], b.ty.path[k]
    if not p or not q then
      return p and 1 or -1
    elseif p.key ~= q.key then
      return lower(p.title) < lower(q.title) and -1 or 1
    end
    local c = compare_attributes(a, b, from, math.min(p.n, q.n))
    if c ~= 0 then
      return c
    end
    from = p.n + 1
  end
  return 0
end

---Compare two rows by the first fields that differ, NULLs equal and before the others (after them
---with last), as the sort of each field in turn (9075-2 10.10): -1, 0 or 1.
---@param a table
---@param b table
---@param last boolean?
---@return integer
function M.compare(a, b, last)
  if a.ty.object and b.ty.object then
    return compare_objects(a, b)
  end
  for i = 1, math.min(a.n, b.n) do
    if a[i] == NULL or b[i] == NULL then
      if a[i] ~= b[i] then
        return (a[i] == NULL) == (last ~= true) and -1 or 1
      end
    else
      local x, y = beside(a, b, i)
      local c = T.is_row(x) and T.is_row(y) and M.compare(x, y, last) or T.compare(x, y)
      if c ~= 0 then
        return c
      end
    end
  end
  return a.n < b.n and -1 or a.n > b.n and 1 or 0
end

---Whether a = b is unknown: no pair of fields is unequal, and some pair's comparison is unknown
---(9075-2 8.2); or, with ordering, whether a < b is: the first pair not equal for certain has a
---NULL.
---@param a table
---@param b table
---@param ordering boolean?
---@return boolean
function M.unknown(a, b, ordering)
  if a.ty.object and b.ty.object then
    return unknown_objects(a, b)
  elseif a.n ~= b.n or not (a.hole or b.hole or M.orderings) then
    return false
  end
  local unknown = false
  for i = 1, a.n do
    if a[i] == NULL or b[i] == NULL then
      unknown = true
    else
      local x, y = beside(a, b, i)
      if ordering and T.is_row(x) and T.is_row(y) then
        unknown = M.unknown(x, y, true)
      elseif type(x) == "table" and T.unknown(x, y) then
        unknown = true
      end
      if not unknown or not ordering then
        if T.compare(x, y) ~= 0 and not (type(x) == "table" and T.unknown(x, y)) then
          return false
        end
      end
    end
    if unknown and ordering then
      return true
    end
  end
  return unknown
end

---What T.key gives for a row: equal for rows that are not distinct.
---@param v table
---@return string
function M.key(v)
  local k = M.orderings and v.ty.object and by_ordering().key(v)
  if k then
    return k
  end
  local fns
  for i = 1, v.n do
    if v.ty.object and v.ty.colls[i] then
      fns = fns or {}
      fns[i] = v.ty.colls[i].key
    elseif v.ty.pad[i] then
      fns = fns or {}
      fns[i] = trimmed
    end
  end
  local of = v.ty.object and v.ty.path[2] and lower(v.ty.title) .. "\0" or ""
  local n = M.orderings and v.ty.object and by_ordering().state(v) or v.n
  return "\255r" .. of .. n .. ":" .. T.tuple_key(v, n, fns)
end

-- Conversion ---------------------------------------------------------------------------

-- What a row of the type ty is made from: another of its degree, whose names do not matter
-- (9075-2 4.8), a JSON object or its text; nil for anything else. file: as members'. Second, the
-- type it is made one of: ty, or the subtype of it that the object names.
local function fields(v, ty, file)
  if T.is_row(v) and v.raw and ty.object and M.is_a(v.ty, ty) then
    return v, v.ty
  elseif T.is_row(v) then
    return v.n == ty.n and v or nil, ty
  end
  local tree
  if type(v) == "string" then
    tree, file = jsonvalue.parse(v, true), true
  elseif T.is_json(v) then
    tree = T.json_tree(v)
  end
  local of = tree and named_type(tree, ty)
  return tree and of and M.members(tree, of, file) or nil, of or ty
end

-- No value is of a type NOT INSTANTIABLE (9075-2 4.7.1).
local function instantiable(ty)
  if ty.object and not ty.instantiable then
    E.raise("UNSUPPORTED", "type %s is not instantiable", ty.title)
  end
end

---A value as a row of the type name (CAST; 9075-2 6.13): each field cast to the one in its place.
---@param v any
---@param name string
---@param assign boolean? as T.cast's
---@return table
function M.cast(v, name, assign)
  local ty = T.row_type(name) ---@type any
  if T.is_row(v) and not v.raw and (v.ty == ty or ty.object and M.is_a(v.ty, ty)) then
    return v
  end
  local from, of = fields(v, ty)
  if not from then
    if type(v) == "string" then
      E.raise("ERROR", 'malformed row literal: "%s"', v)
    elseif T.is_row(v) then
      E.raise("ERROR", "cannot cast type %s to %s", T.type_name(v), ty.title or ty.name)
    end
    E.raise("ERROR", "cannot cast type %s to %s", T.type_name(v), ty.title or ty.name)
  end
  ---@cast from table
  local out = {}
  ty = of
  instantiable(ty)
  for i = 1, ty.n do
    out[i] = from[i] == NULL and NULL or T.cast(from[i], ty.types[i], assign)
  end
  return M.new(out, ty)
end

-- A field's value as a column of its type stores it, or nil.
local function stored(x, ty, i, loose)
  local of = ty.types[i]
  return T.store(x, { type = of, affinity = T.affinity(of) }, loose)
end

---A value as a column of the type name stores it (9075-2 9.2 GR 3): each field stored as one of
---its type, or nil when one cannot be. loose: as T.store's.
---@param v any
---@param name string
---@param loose boolean?
---@return table?
function M.store(v, name, loose)
  local ty = T.row_type(name) ---@type any
  if T.is_row(v) and v.ty ~= ty and not v.raw and ty.object and M.is_a(v.ty, ty) then
    if #v.ty.path > #ty.path then
      return v -- (its attributes were stored as such when it was made)
    end
  end
  local from, of = fields(v, ty, loose)
  if not from or loose and ty.object and not of.instantiable then
    return nil
  end
  ty = of
  instantiable(ty)
  local out = {}
  for i = 1, ty.n do
    local x = stored(from[i], ty, i, loose)
    if x == nil then
      return nil
    end
    out[i] = x
  end
  return M.new(out, ty)
end

---A value of a structured type with x, stored already, as its i-th attribute.
---@param v table
---@param i integer
---@param x any
---@return table
function M.with(v, i, x)
  local out = {}
  for k = 1, v.n do
    out[k] = v[k]
  end
  out[i] = x
  return M.new(out, v.ty)
end

---v, a row of the type ty or NULL, with x as its field at path[k] (and the fields in it after
---that): SET a.x = 1. A NULL row becomes one whose other fields are NULL, as PostgreSQL's.
---@param v any
---@param ty table
---@param path string[]
---@param x any
---@param k integer?
---@return table
function M.assign(v, ty, path, x, k)
  k = k or 1
  if v == NULL and ty.object then -- (9075-2 14.15: v = v.x(...), a mutator)
    E.raise("ERROR", "null value substituted for mutator subject parameter")
  end
  ty = ty.object and v.ty or ty -- (the value's own: a subtype's)
  local at = M.place(ty, path[k]) --[[@as integer]]
  local out = {}
  for i = 1, ty.n do
    out[i] = v == NULL and NULL or v[i]
  end
  if path[k + 1] then
    x = M.assign(out[at], T.row_type(ty.types[at]) --[[@as table]], path, x, k + 1)
  end
  local y = stored(x, ty, at)
  if y == nil then
    local kind = T.typeof(x):upper()
    E.raise(
      "MISMATCH",
      "cannot store %s value in field %s of %s",
      kind,
      ty.names[at],
      ty.title or ty.name
    )
  end
  out[at] = y
  return M.new(out, ty)
end

---A row as a Lua table (T.tolua): its fields by their names, marked as a JSON object, so that it is
---one again as a parameter; NULL fields are flatql.NULL.
---@param v table
---@return table
function M.tolua(v)
  local out = {}
  for i = 1, v.n do
    out[v.ty.names[i]] = T.tolua(v[i])
  end
  return setmetatable(out, jsonvalue.OBJECT_MT)
end

return M
