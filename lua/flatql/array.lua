-- Arrays (the standard's S090-S099, S404; 9075-2 4.10): the values of the types T ARRAY and
-- T ARRAY[n]. A value is
--
--   { n = cardinality, [1..n] = element, t = T's name, hole = true? } types.ARRAY_MT
--
-- NULL elements are types.NULL; hole says there is one (or in an element that is an array):
-- such an array equals nothing for certain. t is nil when no element says it (ARRAY[]). A value
-- is never changed: an operation makes another. Its field s, made when asked for, is its text,
-- PostgreSQL's ({1,NULL,"a b"}). Elements may be arrays of any lengths, unlike PostgreSQL's
-- matrices. types.lua calls this module for the values it finds to be arrays.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local jsonvalue = require("flatql.jsonvalue")

local NULL, MT = T.NULL, T.ARRAY_MT
local concat = table.concat

---The most elements an array has whose type names no maximum cardinality (PostgreSQL's
---MaxArraySize).
M.MAX = 134217727

---An array of the first n of these items.
---@param items table
---@param n integer
---@param t string? the elements' type
---@return table
function M.new(items, n, t)
  if n > M.MAX then
    E.raise("ERROR", "array data, right truncation: %d elements, at most %d", n, M.MAX)
  end
  local v, hole = { n = n, t = t }, nil ---@type table, boolean?
  for i = 1, n do
    local x = items[i]
    v[i] = x
    if x == NULL or type(x) == "table" and getmetatable(x) == MT and x.hole then
      hole = true
    end
  end
  v.hole = hole
  return setmetatable(v, MT)
end

-- Text ---------------------------------------------------------------------------------

-- An element in an array's text (PostgreSQL's array_out): t and f for booleans, \x and hex
-- digits for a binary string.
local function element_text(x)
  if x == NULL then
    return "NULL"
  elseif x == true or x == false then
    return x and "t" or "f"
  elseif type(x) == "table" and getmetatable(x) == MT then
    return M.text(x)
  end
  local s = T.is_blob(x) and "\\x" .. T.hex(x.s):lower() or T.totext(x) --[[@as string]]
  if s == "" or s:find('[{}",\\%s]') or s:upper() == "NULL" then
    return '"' .. s:gsub('[\\"]', "\\%0") .. '"'
  end
  return s
end

---The text of an array.
---@param v table
---@return string
function M.text(v)
  local out = {}
  for i = 1, v.n do
    out[i] = element_text(v[i])
  end
  return "{" .. concat(out, ",") .. "}"
end

local BOOLEANS = { t = true, f = false }

-- The value an element's text is, of the type t.
local function read_element(s, t)
  local aff = T.affinity(t)
  if aff == "BOOLEAN" and BOOLEANS[s:lower()] ~= nil then
    return BOOLEANS[s:lower()]
  elseif aff == "BLOB" and s:find("^\\x%x*$") and #s % 2 == 0 then
    return T.blob(
      (
        s:sub(3):gsub("%x%x", function(h)
          return string.char(tonumber(h, 16) --[[@as integer]])
        end)
      )
    )
  end
  return T.cast(s, t, true)
end

---The array a text is (PostgreSQL's array_in), its elements of the type t.
---@param s string
---@param t string
---@return table
function M.parse(s, t)
  local at = 1
  local function fail()
    E.raise("ERROR", 'malformed array literal: "%s"', s)
  end
  local function space()
    at = s:find("%S", at) or #s + 1
  end
  local function array(of)
    local inner = T.array_type(of)
    local out, n = {}, 0
    at = at + 1
    space()
    if s:sub(at, at) == "}" then
      at = at + 1
      return M.new(out, 0, of)
    end
    while true do
      space()
      n = n + 1
      local c = s:sub(at, at)
      if c == "{" then
        if not inner then
          fail()
        end
        out[n] = array(inner)
      elseif c == '"' then
        local parts = {}
        at = at + 1
        while true do
          local e = s:find('[\\"]', at)
          if not e then
            fail()
          end
          ---@cast e integer
          parts[#parts + 1] = s:sub(at, e - 1)
          if s:sub(e, e) == '"' then
            at = e + 1
            break
          end
          parts[#parts + 1] = s:sub(e + 1, e + 1)
          at = e + 2
        end
        out[n] = inner and fail() or read_element(concat(parts), of)
      else
        local e = s:find('[{},"]', at)
        if not e then
          fail()
        end
        ---@cast e integer
        local word = s:sub(at, e - 1):gsub("%s+$", "")
        at = e
        if word == "" then
          fail()
        elseif word:upper() == "NULL" then
          out[n] = NULL
        else
          out[n] = inner and fail() or read_element((word:gsub("\\(.)", "%1")), of)
        end
      end
      space()
      local d = s:sub(at, at)
      at = at + 1
      if d == "}" then
        return M.new(out, n, of)
      elseif d ~= "," then
        fail()
      end
    end
  end
  space()
  if s:sub(at, at) ~= "{" then
    fail()
  end
  local v = array(t)
  space()
  if at <= #s then
    fail()
  end
  return v
end

-- Comparison ---------------------------------------------------------------------------

---Compare two arrays: element by element, then by length (PostgreSQL's array_cmp; the
---standard has no order of arrays); a NULL element after the others and equal to another one,
---as in a sort. -1, 0 or 1.
---@param a table
---@param b table
---@return integer
function M.compare(a, b)
  for i = 1, math.min(a.n, b.n) do
    local x, y = a[i], b[i]
    if x == NULL or y == NULL then
      if x ~= y then
        return x == NULL and 1 or -1
      end
    else
      x, y = T.beside(x, y)
      local c = T.compare(x, y)
      if c ~= 0 then
        return c
      end
    end
  end
  return a.n < b.n and -1 or a.n > b.n and 1 or 0
end

---Whether a = b is unknown: of two arrays of one cardinality no pair of elements is unequal, and
---some pair's comparison is unknown (9075-2 4.10.4 and 8.2, as of two rows).
---@param a table
---@param b table
---@return boolean
function M.unknown(a, b)
  if a.n ~= b.n or not (a.hole or b.hole) then
    return false
  end
  local unknown = false
  for i = 1, a.n do
    local x, y = a[i], b[i]
    if x == NULL or y == NULL then
      unknown = true
    else
      x, y = T.beside(x, y)
      if
        type(x) == "table"
        and getmetatable(x) == MT
        and type(y) == "table"
        and M.unknown(x, y)
      then
        unknown = true
      elseif T.compare(x, y) ~= 0 then
        return false
      end
    end
  end
  return unknown
end

---What T.key gives for an array: equal for arrays that are not distinct.
---@param v table
---@return string
function M.key(v)
  return "\255a" .. v.n .. ":" .. T.tuple_key(v, v.n)
end

-- Conversion ---------------------------------------------------------------------------

-- A JSON array's elements as SQL values that a cast to, or a column of, the type of can take: a
-- number with all its digits.
-- file: a file's, where a blob is base64 as in a column of its own (storage).
local function from_json(node, of, file)
  local aff = T.affinity(of)
  local out = {}
  for i = 1, node.n or #node do
    local x = node[i]
    local t = x.t
    if t == "z" then
      out[i] = NULL
    elseif aff == "JSON" then
      out[i] = T.json(jsonvalue.encode(x, true), x)
    elseif t == "s" and file and aff == "BLOB" then
      local b = require("flatql.storage.base64").decode(x.v)
      out[i] = b and T.blob(b) or x.v
    elseif t == "b" or t == "s" then
      out[i] = x.v
    elseif t == "n" then
      out[i] = aff == "DECFLOAT" and x.v or T.decimal(x.v) or T.numeric_affinity(x.v)
      if T.is_decimal(out[i]) and out[i].e == 0 then
        out[i] = T.numeric_affinity(x.v)
      end
    else
      out[i] = T.json(jsonvalue.encode(x, true), x)
    end
  end
  return out, node.n or #node
end

-- What an array of the type of is made from: an array, a JSON array; else nil.
local function elements(v, of, file)
  if type(v) == "table" then
    if getmetatable(v) == MT then
      return v, v.n
    elseif T.is_json(v) then
      local tree = T.json_tree(v)
      if tree.t == "a" then
        return from_json(tree, of, file)
      end
    end
  end
  return nil
end

---A value as an array of the type name (CAST; 9075-2 6.13 GR 5): each element cast, too many an
---error.
---@param v any
---@param name string
---@param assign boolean? as T.cast's
---@return table
function M.cast(v, name, assign)
  local of, max = T.array_type(name)
  ---@cast of string
  local from, n
  if type(v) == "string" then
    from = M.parse(v, of)
    n = from.n
  else
    from, n = elements(v, of)
    if not from then
      E.raise("ERROR", "cannot cast type %s to %s", T.type_name(v), T.array_name(name))
    end
    ---@cast from table
    ---@cast n integer
    local out = {}
    for i = 1, n do
      out[i] = from[i] == NULL and NULL or T.cast(from[i], of, assign)
    end
    from = M.new(out, n, of)
  end
  if max and n > max then
    E.raise("ERROR", "array data, right truncation: %d elements for type %s", n, T.array_name(name))
  end
  return from
end

---A value as a column of the type name stores it (9075-2 9.2 GR 3): each element stored as one of
---the element type, or nil when one cannot be; elements beyond the maximum cardinality an error
---unless they are all NULL. loose: as T.store's.
---@param v any
---@param name string
---@param loose boolean?
---@return table?
function M.store(v, name, loose)
  local of, max = T.array_type(name)
  ---@cast of string
  local from, n
  if type(v) == "string" then
    local ok, x = pcall(M.parse, v, of)
    if not ok then
      return nil
    end
    from, n = x, x.n
  else
    from, n = elements(v, of, loose)
    if not from then
      return nil
    end
  end
  ---@cast n integer
  if max and n > max and not loose then
    for i = max + 1, n do
      if from[i] ~= NULL then
        E.raise(
          "ERROR",
          "array data, right truncation: %d elements for type %s",
          n,
          T.array_name(name)
        )
      end
    end
    n = max
  end
  local col = { type = of, affinity = T.affinity(of) }
  local out = {}
  for i = 1, n do
    local x = T.store(from[i], col, loose)
    if x == nil then
      return nil
    end
    out[i] = x
  end
  return M.new(out, n, of)
end

---An array as a JSON array's text (PostgreSQL's to_json).
---@param v table
---@return string
function M.json_text(v)
  local json, out = require("flatql.json"), {}
  for i = 1, v.n do
    out[i] = json.value_text(v[i])
  end
  return "[" .. concat(out, ",") .. "]"
end

---An array as a Lua table (T.tolua): marked as a JSON array, so that it is one again as a
---parameter; NULL elements are flatql.NULL.
---@param v table
---@return table
function M.tolua(v)
  local out = {}
  for i = 1, v.n do
    out[i] = T.tolua(v[i])
  end
  return setmetatable(out, jsonvalue.ARRAY_MT)
end

---A Lua list as an array when it, or a list in it, has a value that is none of JSON (types.lua
---fromlua); nil for any other table.
---@param v table
---@param depth integer?
---@return table?
function M.of_lua(v, depth)
  local n = #v
  if n == 0 or getmetatable(v) == jsonvalue.OBJECT_MT or (depth or 1) > 100 then
    return nil
  end
  local own = false
  local out = {}
  for i = 1, n do
    local x = v[i]
    if type(x) == "table" and x ~= NULL then
      local inner = getmetatable(x)
      if not inner or inner == jsonvalue.ARRAY_MT then
        local list = M.of_lua(x, (depth or 1) + 1)
        own, x = own or list ~= nil, list or x
      else
        own = own or inner ~= jsonvalue.OBJECT_MT
      end
    elseif x == math.huge or x == -math.huge then
      own = true
    end
    out[i] = x
  end
  if not own then
    return nil
  end
  for i = 1, n do
    out[i] = T.fromlua(out[i])
  end
  return M.new(out, n)
end

-- Operations ---------------------------------------------------------------------------

---The i-th element (9075-2 6.24).
---@param v table
---@param i integer
---@return any
function M.element(v, i)
  if i < 1 or i > v.n then
    E.raise(
      "ERROR",
      "array element error: no element %s in an array of %d",
      T.format_integer(i),
      v.n
    )
  end
  return v[i]
end

---v with x, as the element type stores it, as its i-th element (SET a[i] = x; 9075-2 14.15 GR 2):
---NULLs between when it is beyond the last, an error beyond what the type name allows.
---@param v table
---@param i any
---@param x any
---@param name string
---@return table
function M.assign(v, i, x, name)
  local of, max = T.array_type(name)
  ---@cast of string
  local limit = max or M.MAX
  if i == NULL or i < 1 or i > limit then
    local at = i == NULL and "NULL" or T.format_integer(i)
    E.raise("ERROR", "array element error: no element %s in type %s", at, T.array_name(name))
  end
  local y = T.store(x, { type = of, affinity = T.affinity(of) })
  if y == nil then
    E.raise("MISMATCH", "cannot store %s value in %s element", T.typeof(x):upper(), of)
  end
  local out = {}
  for k = 1, math.max(v.n, i) do
    out[k] = v[k] == nil and NULL or v[k]
  end
  out[i] = y
  return M.new(out, #out, of)
end

---a followed by b (9075-2 6.36).
---@param a table
---@param b table
---@param t string? the type of the elements
---@return table
function M.concat(a, b, t)
  local out = {}
  for i = 1, a.n do
    out[i] = a[i]
  end
  for i = 1, b.n do
    out[a.n + i] = b[i]
  end
  return M.new(out, a.n + b.n, t or a.t or b.t)
end

---v without its last k elements (TRIM_ARRAY, 9075-2 6.37).
---@param v table
---@param k integer
---@return table
function M.trim(v, k)
  if k < 0 or k > v.n then
    E.raise(
      "ERROR",
      "array element error: cannot trim %s elements of an array of %d",
      T.format_integer(k),
      v.n
    )
  end
  return M.new(v, v.n - k, v.t)
end

return M
