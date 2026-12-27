-- SQL descriptor areas (the standard's B031, B032, B035, B036, T472; ISO/IEC 9075-2 20.1 to 20.5,
-- 20.9 to 20.11): what the columns of a prepared query, or its parameters, are, and their values.
--
-- An area (session.descriptors, or a body's, by the key of its name: dynamic.lua own) is { max =
-- its items, count, top, func, code, key_type, items }; an item, by the names of Table 24: { LEVEL,
-- TYPE, LENGTH, DATA, ... }. A field nothing was put into is nil, which GET gives as NULL: a LENGTH
-- or PRECISION that is NULL is a type's without a limit, as in INFORMATION_SCHEMA. PostgreSQL has
-- them in its C preprocessor (ecpg) only, SQLite not.
local E = require("flatql.error")
local T = require("flatql.types")
local U8 = require("flatql.utf8util")
local dynamic = require("flatql.dynamic")
local overload = require("flatql.overload")

local NULL = T.NULL
local lower = string.lower
local OWNER = "flatql"
local M = {}

-- The items of an area without WITH MAX, and the most it may have.
M.DEFAULT, M.MAX = 100, 10000

-- The items ----------------------------------------------------------------------------

local function set_of(text)
  local out = {}
  for w in text:gmatch("%S+") do
    out[w] = true
  end
  return out
end

local HEADER = {
  COUNT = "count",
  KEY_TYPE = "key_type",
  DYNAMIC_FUNCTION = "func",
  DYNAMIC_FUNCTION_CODE = "code",
  TOP_LEVEL_COUNT = "top",
}
-- Those SET may put, in the order it does (20.5 GR 3), and those only GET has.
local SETTABLE = {}
for w in
  ([[LEVEL TYPE DATETIME_INTERVAL_CODE DATETIME_INTERVAL_PRECISION PRECISION SCALE
  CHARACTER_SET_CATALOG CHARACTER_SET_SCHEMA CHARACTER_SET_NAME USER_DEFINED_TYPE_CATALOG
  USER_DEFINED_TYPE_SCHEMA USER_DEFINED_TYPE_NAME SCOPE_CATALOG SCOPE_SCHEMA SCOPE_NAME LENGTH
  INDICATOR DEGREE CARDINALITY DATA]]):gmatch("%S+")
do
  SETTABLE[#SETTABLE + 1], SETTABLE[w] = w, true
end
local GIVEN = set_of([[COLLATION_CATALOG COLLATION_NAME COLLATION_SCHEMA KEY_MEMBER NAME NULLABLE
  OCTET_LENGTH PARAMETER_MODE PARAMETER_ORDINAL_POSITION PARAMETER_SPECIFIC_CATALOG
  PARAMETER_SPECIFIC_NAME PARAMETER_SPECIFIC_SCHEMA RETURNED_CARDINALITY RETURNED_LENGTH
  RETURNED_OCTET_LENGTH UNNAMED USER_DEFINED_TYPE_CODE SORT_DIRECTION NULL_ORDERING]])

---Whether a word is an item (the parser's): of an item descriptor area (VALUE n), else of the
---header; one that SET may put, a NAME into a PTF area too.
---@param word string in upper case
---@param item boolean
---@param set boolean
---@param ptf boolean?
---@return boolean
function M.is_item(word, item, set, ptf)
  if not item then
    return HEADER[word] ~= nil and (not set or word == "COUNT")
  end
  return SETTABLE[word] or (not set or ptf and word == "NAME") and GIVEN[word] or false
end

-- Table 25's codes, and what is flatql's own (below 0); 26's and 27's.
local CODE = {
  ["character"] = 1,
  ["numeric"] = 2,
  ["decimal"] = 3,
  ["integer"] = 4,
  ["smallint"] = 5,
  ["float"] = 6,
  ["real"] = 7,
  ["double precision"] = 8,
  ["interval"] = 10,
  ["character varying"] = 12,
  ["boolean"] = 16,
  ["ROW"] = 19,
  ["bigint"] = 25,
  ["binary large object"] = 30,
  ["character large object"] = 40,
  ["text"] = 40,
  ["binary"] = 60,
  ["binary varying"] = 61,
  ["ARRAY"] = 50,
  ["MULTISET"] = 55,
  ["xml"] = 137, -- (9075-14 17.1)
  ["json"] = -1,
  ["decfloat"] = -2,
}
local ANY, EXTENSION, DISTINCT, REFERENCE = -3, -4, 17, 20
local DATETIME = {
  ["date"] = 1,
  ["time without time zone"] = 2,
  ["timestamp without time zone"] = 3,
  ["time with time zone"] = 4,
  ["timestamp with time zone"] = 5,
}
local QUALIFIER = {
  "YEAR",
  "MONTH",
  "DAY",
  "HOUR",
  "MINUTE",
  "SECOND",
  "YEAR TO MONTH",
  "DAY TO HOUR",
  "DAY TO MINUTE",
  "DAY TO SECOND",
  "HOUR TO MINUTE",
  "HOUR TO SECOND",
  "MINUTE TO SECOND",
  [0] = "", -- PostgreSQL's interval, with every field
}
local CHARACTERS = { [1] = "char", [12] = "varchar", [40] = "clob" }
local BYTES = { [60] = "binary", [61] = "varbinary", [30] = "blob" }
local PLAIN = {
  [4] = "integer",
  [5] = "smallint",
  [7] = "real",
  [8] = "double precision",
  [16] = "boolean",
  [25] = "bigint",
  [137] = "xml",
  [-1] = "json",
}
local DECIMALS = { [2] = "numeric", [3] = "decimal" }

-- The positions of an interval's value as a text (4.6.3): the first field's digits, the others'
-- two, what is between them, and the fraction.
local function interval_length(code, lead, fraction)
  local words = QUALIFIER[code]
  local from, to = words:match("^(%a+) TO (%a+)$")
  local ORDER = { YEAR = 1, MONTH = 2, DAY = 1, HOUR = 2, MINUTE = 3, SECOND = 4 }
  local more = from and ORDER[to] - ORDER[from] or 0
  local n = (lead or 2) + 3 * more
  local second = (to or words) == "SECOND"
  return second and (fraction or 6) > 0 and n + 1 + (fraction or 6) or n
end

-- The database and the row of a character set of one's own, for infoschema.put_type.
local function finder(session)
  return function(ref)
    local own = ref.charset and require("flatql.usercharset").find(session, ref.charset)
    if own then
      return own.schema, own
    end
    return nil
  end
end

-- The fields of a declared type, into an item (20.9 GR 7 d).
local function put_type(session, x, declared)
  local r = {}
  require("flatql.infoschema").put_type(r, declared, finder(session))
  local name = r.declared_data_type or r.data_type
  if not name then
    x.TYPE = ANY
    return
  end
  local when = DATETIME[name]
  x.TYPE = when and 9 or CODE[name] or EXTENSION
  if when then
    local p = r.datetime_precision
    x.DATETIME_INTERVAL_CODE, x.PRECISION = when, p
    local zone = (when == 4 or when == 5) and 6 or 0
    local base = when == 1 and 10 or (when == 2 or when == 4) and 8 or 19
    x.LENGTH = base + zone + (when > 1 and p > 0 and p + 1 or 0)
  elseif x.TYPE == 10 then
    local words = (r.interval_type or ""):gsub("%s*%b()", "")
    for code, q in pairs(QUALIFIER) do
      if q == words then
        x.DATETIME_INTERVAL_CODE = code
      end
    end
    x.DATETIME_INTERVAL_PRECISION, x.PRECISION = r.interval_precision, r.datetime_precision
    if words ~= "" then
      x.LENGTH = interval_length(x.DATETIME_INTERVAL_CODE, r.interval_precision, x.PRECISION)
    end
  elseif CHARACTERS[x.TYPE] then
    x.LENGTH, x.OCTET_LENGTH = r.character_maximum_length, r.character_octet_length
    x.CHARACTER_SET_CATALOG = OWNER
    x.CHARACTER_SET_SCHEMA = r.character_set_schema or "flatql"
    x.CHARACTER_SET_NAME = r.character_set_name or "UTF8"
  elseif BYTES[x.TYPE] then
    x.LENGTH, x.OCTET_LENGTH = r.character_maximum_length, r.character_octet_length
  elseif x.TYPE == EXTENSION then
    x.USER_DEFINED_TYPE_NAME = name
  elseif x.TYPE == 50 then
    x.CARDINALITY = r.maximum_cardinality
  elseif x.TYPE == 19 then
    x.DEGREE = T.row_type(declared).n
  else
    x.PRECISION = r.numeric_precision
    x.SCALE = r.numeric_scale
  end
end

-- What a column, or an expression, is: { declared } or { distinct = Catalog:domain's }.
local describe
local function by_key(key)
  local dom = overload.distinct(key)
  if dom then
    return { distinct = dom }
  end
  return { declared = key and require("flatql.paramtype").named(key) or nil }
end

local function by_name(session, name, home)
  local dom = require("flatql.domain").of_cast(session, name, home)
  if dom and dom.distinct then
    return { distinct = dom }
  elseif dom and not dom.composite and not dom.unnamed then
    return by_name(session, dom.base, home)
  end
  return { declared = name }
end

local function same(list)
  for k = 2, #list do
    if list[k].declared ~= list[1].declared or list[k].distinct ~= list[1].distinct then
      return nil
    end
  end
  return list[1]
end

-- A character type of a character set that is not Unicode's.
local function of_set(declared, set)
  return set and declared .. " CHARACTER SET " .. set.name or declared
end

local function of_expression(session, e, cx)
  if e.kind == "collate" and e.expr then
    return of_expression(session, e.expr, cx)
  elseif e.introduced then -- _latin1'...'
    local n = math.max(U8.length(e.expr.value), 1)
    return { declared = ("char(%d) CHARACTER SET %s"):format(n, e.introduced) }
  elseif e.kind == "cast" and e.type then
    return by_name(session, e.type, e.home)
  elseif e.kind == "literal" and type(e.value) == "string" then
    local n = math.max(U8.length(e.value), 1)
    return { declared = of_set(("char(%d)"):format(n), e.charset) }
  elseif e.kind == "literal" and T.is_decimal(e.value) then
    local whole, fraction = e.value.s:match("^%-?0*(%d*)%.?(%d*)$")
    if whole and #whole + #fraction > 0 then
      return { declared = ("numeric(%d, %d)"):format(#whole + #fraction, #fraction) }
    end
  end
  return nil
end

---@param m table a column of a plan's last (overload.of_column)
function describe(session, m)
  if m.distinct and m.distinct.composite then -- an array's of one, a row's with one
    return { declared = m.distinct.name }
  elseif m.distinct then
    return { distinct = m.distinct }
  elseif type(m.type) == "string" and m.type ~= "" then
    return by_name(session, m.type)
  elseif m.of then
    return describe(session, m.of)
  end
  local list = {}
  for k, p in ipairs(m.parts or {}) do
    list[k] = describe(session, p)
  end
  for k, row in ipairs(m.rows or {}) do
    list[k] = of_expression(session, row[m.at], m.cx) or {}
  end
  local one = #list > 0 and same(list)
  if one and (one.declared or one.distinct) then
    return one
  end
  one = #list == 0 and m.ast and of_expression(session, m.ast, m.cx)
    or by_key(overload.of_column(session, m))
  if T.charsets and one.declared and T.is_character(one.declared) then
    local charset = require("flatql.charset")
    if not select(2, charset.split(one.declared)) then
      one = { declared = of_set(one.declared, charset.of_column(session, m)) }
    end
  end
  return one
end

---What a column of a plan's last is: { declared } or { distinct = Catalog:domain's }.
M.describe = describe

-- The session's name of the database a distinct type is in: an attached one is main in its unit.
local function home_of(session, dom)
  local dbs = session.dbs
  for _, a in ipairs(dbs.attached or {}) do
    if a.dbs.catalog and a.dbs.catalog:domain(dom.schema, dom.name) == dom then
      return dbs:name_of(a.dbs, dom.schema)
    end
  end
  return dom.schema
end

M.home_of = home_of

-- The items of a type: one, and with nesting those subordinate to it, of its element or of its
-- fields in their order, one LEVEL further.
local function add_type(session, items, x, nesting)
  local dom, declared = x.of.distinct, x.of.declared
  x.of = nil
  items[#items + 1] = x
  if dom and dom.ref then
    x.TYPE, x.USER_DEFINED_TYPE_CATALOG = REFERENCE, OWNER
    x.USER_DEFINED_TYPE_SCHEMA, x.USER_DEFINED_TYPE_NAME = home_of(session, dom), dom.of
    if dom.scope then
      x.SCOPE_CATALOG, x.SCOPE_SCHEMA = OWNER, x.USER_DEFINED_TYPE_SCHEMA
      x.SCOPE_NAME = dom.scope.name
    end
    return
  elseif dom then
    x.TYPE, x.USER_DEFINED_TYPE_CODE = DISTINCT, dom.structured and 2 or 1
    x.USER_DEFINED_TYPE_CATALOG, x.USER_DEFINED_TYPE_SCHEMA = OWNER, home_of(session, dom)
    x.USER_DEFINED_TYPE_NAME = dom.name
    return
  end
  put_type(session, x, declared)
  local of, row = T.collection_type(declared), T.row_type(declared)
  local function put(name, title, unnamed)
    add_type(session, items, {
      of = by_name(session, name),
      LEVEL = x.LEVEL + 1,
      NULLABLE = 1,
      NAME = title,
      UNNAMED = unnamed,
      KEY_MEMBER = 0,
    }, true)
  end
  if nesting and of then
    put(of, "element", 1)
  end
  if nesting and row then
    for i, name in ipairs(row.types) do
      put(name, row.names[i], 0)
    end
  end
end

-- The type an item is of, as SQL writes it (nil: any); false when the item is not valid (20.1
-- SR 6); and the place after it and those subordinate to it, the last of them at most last.
local function type_of(area, i, last)
  local x = area.items[i]
  local code = x.TYPE
  local after = i + 1
  while after <= last and (area.items[after].LEVEL or 0) > (x.LEVEL or 0) do
    after = after + 1
  end
  local function limits(name)
    local n = x.LENGTH
    if n and n < 1 then
      return false
    end
    return name .. (n and ("(%d)"):format(n) or "")
  end
  local precision = x.PRECISION
  if CHARACTERS[code] then
    local name, set = limits(CHARACTERS[code]), x.CHARACTER_SET_NAME
    if code ~= 1 and not x.LENGTH then
      name = "text"
    end
    local own = lower(x.CHARACTER_SET_SCHEMA or "flatql") ~= "flatql"
    if name and set and set ~= "" and (own or lower(set) ~= "utf8") then
      local quote = require("flatql.catalog").quote_name
      set = own and quote(x.CHARACTER_SET_SCHEMA) .. "." .. quote(set) or quote(set)
      name, T.charsets = name .. " CHARACTER SET " .. set, true
    end
    return name, after
  elseif BYTES[code] then
    return limits(BYTES[code]), after
  elseif PLAIN[code] then
    return PLAIN[code], after
  elseif DECIMALS[code] then
    local scale = x.SCALE or 0
    if precision and (precision < 1 or precision > 1000 or scale < 0 or scale > precision) then
      return false, after
    end
    local digits = precision and ("(%d, %d)"):format(precision, scale) or ""
    return DECIMALS[code] .. digits, after
  elseif code == 6 then
    if precision and (precision < 1 or precision > 53) then
      return false, after
    end
    return precision and ("float(%d)"):format(precision) or "float", after
  elseif code == 9 or code == 10 then
    local at, p = x.DATETIME_INTERVAL_CODE, precision and ("(%d)"):format(precision) or ""
    if precision and (precision < 0 or precision > 6) then
      return false, after
    elseif code == 9 then
      local names = { "date", "time", "timestamp", "time", "timestamp" }
      local zone = (at == 4 or at == 5) and " with time zone" or ""
      return names[at] and names[at] .. (at > 1 and p or "") .. zone or false, after
    end
    local lead, words = x.DATETIME_INTERVAL_PRECISION, QUALIFIER[at]
    if not words or lead and (lead < 1 or lead > 9) then
      return false, after
    elseif words == "" then
      return "interval", after
    end
    local from, to = words:match("^(%a+)( TO %a+)$")
    from, to = from or words, to or ""
    if words == "SECOND" then
      p = lead and precision and ("(%d, %d)"):format(lead, precision) or ""
      return "interval second" .. p, after
    end
    lead = lead and ("(%d)"):format(lead) or ""
    p = to == " TO SECOND" and p or ""
    return "interval " .. from:lower() .. lead .. to:lower() .. p, after
  elseif code == 50 or code == 55 then
    -- one immediately subordinate item
    local of, stop = nil, nil
    if after > i + 1 then
      of, stop = type_of(area, i + 1, last)
    end
    if not of or stop ~= after or area.items[i + 1].LEVEL ~= (x.LEVEL or 0) + 1 then
      return false, after
    end
    local max = x.CARDINALITY and ("[%d]"):format(x.CARDINALITY) or ""
    return of .. (code == 55 and " multiset" or " array" .. max), after
  elseif code == 19 then
    -- as many immediately subordinate items as DEGREE says; a field without a name is f1, f2...
    local names, types, seen, at = {}, {}, {}, i + 1
    for k = 1, x.DEGREE or 0 do
      local y = at < after and area.items[at]
      if not y or y.LEVEL ~= (x.LEVEL or 0) + 1 then
        return false, after
      end
      local of, stop = type_of(area, at, last)
      if of == false then
        return false, after
      end
      local name = y.UNNAMED == 0 and y.NAME or "f" .. k
      names[k] = seen[lower(name)] and "f" .. k or name
      types[k], seen[lower(names[k])] = of or "any", true
      at = stop
    end
    if #names == 0 or at ~= after then
      return false, after
    end
    return T.make_row_type(names, types).name, after
  elseif code == DISTINCT then
    local name = x.USER_DEFINED_TYPE_NAME
    local sc = x.USER_DEFINED_TYPE_SCHEMA
    return name and (sc and sc .. "." or "") .. name or false, after
  elseif code == EXTENSION then
    return x.USER_DEFINED_TYPE_NAME or false, after
  elseif code == -2 then
    return precision and ("decfloat(%d)"):format(precision) or "decfloat", after
  end
  return code == ANY and nil, after
end

-- The areas ----------------------------------------------------------------------------

local function shown(key)
  return key:match("^%a*=(.*)$")
end

-- The key of a name (parsedynamic.lua: { name } or { value, scope? }).
local function key_of(session, x, param)
  if x.name then
    return "=" .. x.name:lower()
  end
  local v = dynamic.eval(session, x.value, param)
  local name = dynamic.identifier(v)
  if not name then
    E.raise("ERROR", 'invalid SQL descriptor name "%s"', tostring(v))
  end
  return (x.scope or "local") .. "=" .. name
end

local function find(session, x, param)
  local key = key_of(session, x, param)
  local area, list = dynamic.lookup(session, "descriptors", key)
  if not area then
    E.raise("ERROR", 'SQL descriptor area "%s" does not exist', shown(key))
  end
  return area, list, key
end

-- A value that is to be a whole number (scale 0), or nil for NULL.
local function whole(session, e, param, what)
  local v = dynamic.eval(session, e, param)
  if v == NULL then
    return nil
  end
  local n = (type(v) == "number" or T.is_decimal(v)) and T.coerce(v, "INTEGER")
  if type(n) ~= "number" or n ~= math.floor(n) then
    E.raise("ERROR", "%s must be an integer, not %s", what, T.type_name(v))
  end
  return n
end

local function allocate(session, s, param)
  local key = key_of(session, s.name, param)
  local n = s.max and (whole(session, s.max, param, "WITH MAX") or 0) or M.DEFAULT
  local own = dynamic.own(session, "descriptors", key)
  if n < 1 or n > M.MAX then
    E.raise("ERROR", "invalid descriptor index: WITH MAX is from 1 to %d", M.MAX)
  elseif own[key] then
    E.raise("ERROR", 'SQL descriptor area "%s" already exists', shown(key))
  end
  local area = { max = n, count = 0, top = 0, items = {} }
  for k = 1, n do
    area.items[k] = { LEVEL = 0 }
  end
  own[key] = area
end

local function deallocate(session, s, param)
  local _, list, key = find(session, s.name, param)
  list[key] = nil
end

-- The item of VALUE n, and n.
local function item(session, area, s, param)
  local n = whole(session, s.number, param, "VALUE") or 0
  if n < 1 or n > area.max then
    E.raise("ERROR", "invalid descriptor index %d: the area has %d items", n, area.max)
  end
  return area.items[n], n
end

-- Whether an item is the element of an array or a multiset.
local function subordinate(area, n)
  return (area.items[n].LEVEL or 0) > 0
end

-- A value by a CAST to a type; a PTF area keeps what does it, for the next row's.
local function cast(session, area, v, name)
  if not area.ptf then
    return dynamic.cast(session, v, name)
  end
  area.casts = area.casts or {}
  area.casts[name] = area.casts[name] or dynamic.caster(session, name)
  return area.casts[name](v)
end

-- Something but a value was put into an area.
local function changed(area)
  area.tops, area.source, area.whole = nil, nil, nil
end

-- A value as an item has it, or nothing when it is none of the item's type (20.1 SR 7).
local function fitting(session, area, n, v)
  local x = area.items[n]
  local name = type_of(area, n, area.max)
  if name == false then
    return nil
  elseif v == NULL or name == nil then
    return v
  end
  local code, fits = x.TYPE, true
  if CHARACTERS[code] then
    fits = type(v) == "string" and (not x.LENGTH or U8.length(v) <= x.LENGTH)
  elseif BYTES[code] then
    fits = T.is_blob(v) and (not x.LENGTH or #v.s <= x.LENGTH)
  elseif code == 16 then
    fits = type(v) == "boolean"
  elseif code == 9 or code == 10 then
    fits = T.is_datetime(v) and (code == 10) == (v.k == "interval")
  elseif code == 137 then
    fits = T.is_xml(v)
  elseif PLAIN[code] and code > 0 or DECIMALS[code] or code == 6 or code == -2 then
    fits = type(v) == "number" or T.is_decimal(v) or T.is_decfloat(v)
  end
  if not fits then
    return nil
  end
  local ok, out = pcall(cast, session, area, v, name)
  if not ok then
    return nil
  elseif T.is_row(v) then
    local compared, order = pcall(T.compare, out, v)
    return (not compared or order == 0) and out or nil -- (a field that was cut)
  elseif (type(v) == "number" or T.is_decimal(v)) and T.compare(out, v) ~= 0 then
    return nil -- a fraction, or digits, that the type has not
  end
  return out
end

-- GET ----------------------------------------------------------------------------------

---GET DESCRIPTOR: its targets' names and values, or no values with an item after COUNT; and the
---item.
---@param session table
---@param s table
---@param param function
---@return string[] names
---@return table[]? values
---@return table? item
function M.get(session, s, param)
  local area = find(session, s.name, param)
  local names, out = {}, {}
  local x, n
  if s.number then
    x, n = item(session, area, s, param)
  end
  for k, g in ipairs(s.items) do
    names[k] = g.target
    if g.item == "INDICATOR" then
      names.indicator = true
    end
  end
  if n and n > area.count then
    return names, nil
  end
  for k, g in ipairs(s.items) do
    local v
    if not x then
      v = area[HEADER[g.item]]
    elseif g.item == "DATA" then
      if subordinate(area, n) then
        E.raise("ERROR", "undefined DATA value: item %d is in an array, a multiset or a row", n)
      elseif (x.INDICATOR or 0) < 0 then
        if not names.indicator then
          E.raise("ERROR", "null value, no indicator parameter: item %d of the descriptor", n)
        end
      else
        v = x.DATA
      end
    else
      v = x[g.item]
    end
    out[k] = v == nil and NULL or v
  end
  return names, out, x
end

---Whether a parameter's type is the one an item says, so that DATA goes into it (20.1 SR 7: the
---same type, as long as the item's or longer).
---@param session table
---@param x table the item
---@param name string the parameter's type
---@param home string?
---@return boolean
function M.matches(session, x, name, home)
  local of, y = by_name(session, name, home), {}
  if of.distinct then
    return x.TYPE == DISTINCT and lower(x.USER_DEFINED_TYPE_NAME or "") == lower(of.distinct.name)
  end
  put_type(session, y, of.declared)
  if x.TYPE == ANY or y.TYPE == ANY then
    return true
  elseif x.TYPE ~= y.TYPE or x.DATETIME_INTERVAL_CODE ~= y.DATETIME_INTERVAL_CODE then
    return false
  elseif CHARACTERS[y.TYPE] or BYTES[y.TYPE] then
    local fixed = y.TYPE == 1 or y.TYPE == 60
    return y.LENGTH == nil
      or x.LENGTH == y.LENGTH
      or not fixed and x.LENGTH ~= nil and x.LENGTH < y.LENGTH
  elseif DECIMALS[y.TYPE] then
    return y.PRECISION == nil or x.PRECISION == y.PRECISION and x.SCALE == y.SCALE
  elseif y.TYPE == 50 then
    return y.CARDINALITY == nil or (x.CARDINALITY or y.CARDINALITY + 1) <= y.CARDINALITY
  end
  return y.TYPE ~= 6 or x.PRECISION == y.PRECISION
end

-- SET ----------------------------------------------------------------------------------

local NUMBERS = set_of([[LEVEL TYPE DATETIME_INTERVAL_CODE DATETIME_INTERVAL_PRECISION PRECISION
  SCALE LENGTH INDICATOR DEGREE CARDINALITY]])

-- What TYPE puts into the other fields (20.5 GR 4 c).
local function set_type(x, v)
  local level = x.LEVEL
  for k in pairs(x) do
    x[k] = nil
  end
  x.LEVEL, x.TYPE, x.INDICATOR = level, v, 0
  if CHARACTERS[v] then
    x.LENGTH, x.CHARACTER_SET_CATALOG, x.CHARACTER_SET_SCHEMA = 1, OWNER, "flatql"
    x.CHARACTER_SET_NAME = "UTF8"
  elseif BYTES[v] then
    x.LENGTH = 1
  elseif v == 9 then
    x.PRECISION = 0
  elseif v == 10 then
    x.DATETIME_INTERVAL_PRECISION = 2
  elseif DECIMALS[v] then
    x.PRECISION, x.SCALE = 1000, 0 -- the most digits there are
  elseif v == 6 then
    x.PRECISION = 53
  elseif v == DISTINCT then
    x.USER_DEFINED_TYPE_CODE = 1
  end
end

-- Whether an item of LEVEL v may follow the one at n, which is of LEVEL v or below in others: each
-- row that ends there has its fields, and what goes on is a row that lacks some (an array and a
-- multiset have one element's item).
local function continues(area, n, v)
  local level = area.items[n].LEVEL or 0
  for i = n - 1, 1, -1 do
    local y = area.items[i]
    local at = y.LEVEL or 0
    if at < level then -- one that has the item at n in it
      level = at
      local fields = 0
      for k = i + 1, n do
        fields = fields + (area.items[k].LEVEL == at + 1 and 1 or 0)
      end
      if at >= v and y.TYPE == 19 and fields ~= y.DEGREE then
        return false
      elseif at == v - 1 then
        return y.TYPE == 19 and fields < (y.DEGREE or 0)
      end
    end
  end
  return true
end

local function set_level(area, x, n, v)
  local before = n > 1 and area.items[n - 1]
  local k = before and before.LEVEL or 0
  local within = before and (before.TYPE == 50 or before.TYPE == 55 or before.TYPE == 19)
  if v < 0 or not before and v ~= 0 or v > k + 1 or v == k + 1 and not within then
    E.raise("ERROR", "invalid LEVEL value %d of item %d", v, n)
  elseif before and v <= k and not continues(area, n - 1, v) then
    E.raise("ERROR", "invalid LEVEL value %d of item %d", v, n)
  end
  x.LEVEL = v
end

local function set_code(x, v)
  local bad = x.TYPE == 9 and (v < 1 or v > 5) or x.TYPE == 10 and not QUALIFIER[v]
  if bad or x.TYPE ~= 9 and x.TYPE ~= 10 then
    E.raise("ERROR", "invalid DATETIME_INTERVAL_CODE %d", v)
  end
  x.DATETIME_INTERVAL_CODE = v
  if x.TYPE == 9 then
    x.PRECISION = (v == 3 or v == 5) and 6 or 0
  else
    x.DATETIME_INTERVAL_PRECISION = 2
    x.PRECISION = QUALIFIER[v]:find("SECOND$") and 6 or 0
  end
end

local function set(session, s, param)
  local area = find(session, s.name, param)
  if not s.number then
    changed(area)
    for _, g in ipairs(s.items) do
      area.count = whole(session, g.value, param, "COUNT") or 0
    end
    return
  end
  local x, n = item(session, area, s, param)
  local given = {}
  for _, g in ipairs(s.items) do
    local v
    if NUMBERS[g.item] then
      v = whole(session, g.value, param, g.item)
    else
      v = dynamic.eval(session, g.value, param)
      if g.item ~= "DATA" and v ~= NULL and type(v) ~= "string" then
        E.raise("ERROR", "%s must be a character string, not %s", g.item, T.type_name(v))
      end
    end
    given[g.item] = { v }
    if g.item ~= "DATA" and g.item ~= "INDICATOR" then
      changed(area)
    end
  end
  for _, name in ipairs(SETTABLE) do
    local v = given[name] and given[name][1]
    if given[name] and name ~= "DATA" then
      x.DATA = nil
    end
    if given[name] and name == "LEVEL" then
      set_level(area, x, n, v or 0)
    elseif given[name] and name == "TYPE" then
      local title = area.ptf and x.NAME
      set_type(x, v)
      x.NAME = title or nil
    elseif given[name] and name == "DATETIME_INTERVAL_CODE" then
      set_code(x, v or -1)
    elseif given[name] and name == "DATA" then
      if subordinate(area, n) then
        E.raise("ERROR", "invalid DATA target: item %d is in an array, a multiset or a row", n)
      end
      local put = fitting(session, area, n, v)
      if put == nil then
        E.raise("ERROR", "error in assignment: DATA is no value of the type of item %d", n)
      end
      x.DATA = put
      if area.ptf and not given.INDICATOR then
        x.INDICATOR = put == NULL and -1 or 0
      end
    elseif given[name] then
      x[name] = v ~= NULL and v or nil
    end
  end
  if given.NAME then -- (a PTF area's: the parser)
    local v = given.NAME[1]
    x.NAME, x.UNNAMED = v ~= NULL and v or nil, v == NULL and 1 or 0
  end
end

-- COPY (SQL:2016 20.6), to an area of a polymorphic table function's: all of one, or of an item its
-- NAME, its type (every field but its value), or its DATA.
local function copy(session, s, param)
  local from, to = find(session, s.name, param), find(session, s.to, param)
  if not s.number or s.items[1] ~= "DATA" then
    changed(to)
  end
  if not s.number then
    if from.count > to.max then
      E.raise("ERROR", "COPY: the target has %d items, not %d", to.max, from.count)
    end
    local items = {}
    for k = 1, from.count do
      items[k] = {}
      for name, v in pairs(from.items[k]) do
        items[k][name] = v
      end
    end
    for k, x in ipairs(items) do
      to.items[k] = x
    end
    to.count, to.top, to.func, to.code, to.key_type =
      from.count, from.top, from.func, from.code, from.key_type
    return
  end
  local x, n = item(session, from, s, param)
  local y, at = item(session, to, { number = s.to_number }, param)
  if n > from.count then
    E.raise("ERROR", "COPY: the descriptor has %d items, not %d", from.count, n)
  end
  local what = set_of(table.concat(s.items, " "))
  if what.DATA then
    if subordinate(from, n) or subordinate(to, at) then
      E.raise("ERROR", "COPY: the DATA of an item in an array, a multiset or a row")
    end
    local null = (x.INDICATOR or 0) < 0 or x.DATA == nil
    local v = null and NULL or x.DATA ---@type any
    local type1, type2 = type_of(from, n, from.count), type_of(to, at, to.max)
    if not type1 or type1 ~= type2 then
      v = fitting(session, to, at, v)
    end
    if v == nil then
      E.raise("ERROR", "error in assignment: DATA is no value of the type of item %d", at)
    end
    y.DATA, y.INDICATOR = v, v == NULL and -1 or 0
    return
  end
  local old = { NAME = y.NAME, UNNAMED = y.UNNAMED }
  if what.TYPE then
    for k in pairs(y) do
      y[k] = nil
    end
    for k, v in pairs(x) do
      y[k] = v
    end
    y.DATA, y.INDICATOR, y.NAME, y.UNNAMED = nil, 0, old.NAME, old.UNNAMED
  end
  if what.NAME then
    y.NAME, y.UNNAMED = x.NAME, x.UNNAMED
  end
end

-- PIPE ROW (SQL:2016 20.28): the values of the area for a function's rows are one.
local function pipe_row(session, s, param)
  local area, _, key = find(session, s.name, param)
  if not area.pipe then
    E.raise("ERROR", 'PIPE ROW: "%s" is not the area for the rows of FULFILL', shown(key))
  end
  area.pipe()
end

-- DESCRIBE -----------------------------------------------------------------------------

-- The columns of a query's plan, or of a result set: { of = its type, name, unnamed, nullable }.
local function query_columns(session, res)
  local out = {}
  local plan = res.plan
  local never = require("flatql.nullable").never
  local first = plan and (plan.cores and plan.cores[1] or plan) or {}
  for i, name in ipairs(res.names) do
    local m = (plan and plan.cols or res.last or {})[i] or {}
    local head = first.cols and first.cols[i] or m
    out[i] = {
      of = describe(session, m),
      m = m,
      name = name,
      unnamed = first.rows ~= nil or head.unnamed,
      nullable = not (plan and never(plan, i)),
    }
  end
  return out
end

local function put_collation(session, x, m)
  if not CHARACTERS[x.TYPE] then
    return
  end
  local coll = m and m.coll
  local name = coll and not coll.conflict and coll.name
  x.COLLATION_CATALOG, x.COLLATION_SCHEMA, x.COLLATION_NAME = "", "", ""
  if coll and coll.row then -- a user's own
    x.COLLATION_CATALOG, x.COLLATION_NAME = OWNER, coll.row[2]
    x.COLLATION_SCHEMA = require("flatql.collation").home(session, coll.row)
  elseif name and name:lower() ~= "binary" and not name:find("^type:") then
    x.COLLATION_CATALOG, x.COLLATION_SCHEMA, x.COLLATION_NAME = OWNER, "flatql", name
  end
end

-- Put the columns into an area (20.9 GR 6).
local function fill(session, area, cols, nesting, st, key)
  local items = {}
  for i, c in ipairs(cols) do
    local x = {
      SORT_DIRECTION = c.direction,
      NULL_ORDERING = c.nulls,
      of = c.of,
      LEVEL = 0,
      NULLABLE = c.nullable and 1 or 0,
      NAME = c.name,
      UNNAMED = c.unnamed and 1 or 0,
      KEY_MEMBER = key and key[i] and 1 or 0,
    }
    if c.mode then
      x.PARAMETER_MODE = c.mode == "inout" and 2 or c.mode == "out" and 4 or 1
      x.PARAMETER_ORDINAL_POSITION = c.position
      x.PARAMETER_SPECIFIC_CATALOG, x.PARAMETER_SPECIFIC_SCHEMA = OWNER, c.schema
      x.PARAMETER_SPECIFIC_NAME = c.specific
    end
    add_type(session, items, x, nesting)
    put_collation(session, x, c.m)
  end
  area.count, area.top = #items, #cols
  local code = st and require("flatql.diagnostics").prepared(st)
  area.func, area.code = code and code[1], code and code[2]
  area.key_type = key and key.type or 0
  if #items > area.max then
    require("flatql.declare").notify(
      session,
      "warning",
      "insufficient item descriptor areas: %d of %d",
      area.max,
      #items
    )
    return
  end
  for k, x in ipairs(items) do
    area.items[k] = x
  end
end

local function run_describe(session, s, param)
  local cols, st, key
  if s.cursor then
    local c = require("flatql.cursor").structure(session, s.cursor)
    cols, st = query_columns(session, c), { kind = "select" }
    key = c.plan and require("flatql.viewjoin").key(session, c.plan)
  else
    local d = dynamic.described(session, dynamic.key(session, s.statement, param))
    st = d.stmt
    if s.input then
      cols = {}
      for i, t in ipairs(d.inputs) do
        cols[i] = {
          of = t.type.key and by_name(session, t.type.type, t.type.home) or {},
          name = "?column?",
          unnamed = true,
          nullable = true,
          mode = t.mode,
          position = t.position,
          schema = t.schema,
          specific = t.specific,
        }
      end
    elseif d.plan then
      cols = query_columns(session, { plan = d.plan, names = d.plan.names, last = d.plan.last })
      key = st.kind == "select" and require("flatql.viewjoin").key(session, d.plan) or nil
    else
      cols = {}
      for i, o in ipairs(d.outputs) do
        cols[i] = {
          of = by_name(session, o.type, o.home),
          name = o.name,
          unnamed = true,
          nullable = true,
          mode = o.mode,
          position = o.position,
          schema = o.schema,
          specific = o.specific,
        }
      end
    end
  end
  fill(session, find(session, s.descriptor, param), cols, s.nesting, st, key)
end

-- USING and INTO DESCRIPTOR ---------------------------------------------------------------

-- The places of the first COUNT items at LEVEL 0, each with its type. A PTF area keeps them until
-- something but a value is put into it (changed).
local function tops(area, n, message)
  if area.tops and #area.tops == (n or #area.tops) then
    return area.tops
  end
  if area.count < 0 or area.count > area.max then
    E.raise("ERROR", "invalid descriptor count %d: the area has %d items", area.count, area.max)
  end
  local out, i = {}, 1
  while i <= area.count do
    local name, after = type_of(area, i, area.count)
    if name == false then
      E.raise("ERROR", "%s: item %d of the descriptor has no valid type", message, i)
    end
    out[#out + 1] = { x = area.items[i], at = i, type = name }
    i = after
  end
  if n and #out ~= n then
    E.raise("ERROR", "%s: the descriptor has %d for %d", message, #out, n)
  end
  area.tops = area.ptf and out or nil
  return out
end

---The values of USING DESCRIPTOR (20.10 GR 5, 6).
---@param session table
---@param x table the descriptor's name
---@param n integer the parameters of the statement
---@param param function
---@return flatql.Value[]
---@return table types the designators of their types
function M.values(session, x, n, param)
  local message = "using clause does not match dynamic parameter specifications"
  local out, types = {}, {}
  for k, top in ipairs(tops(find(session, x, param), n, message)) do
    local v = top.x.DATA
    if (top.x.INDICATOR or 0) < 0 then
      v = NULL
    elseif v == nil then
      E.raise("ERROR", "%s: item %d of the descriptor has no DATA", message, top.at)
    end
    out[k] = v
    types[k] = top.type and overload.designator(session, top.type) or nil
  end
  return out, types
end

---INTO DESCRIPTOR (20.11): the function that puts the row a statement gives into the area, and
---gives what is left of its result. Without a row the area stays as it is.
---@param session table
---@param x table the descriptor's name
---@param param function
---@return fun(res: table): table
function M.into(session, x, param)
  local area = find(session, x, param)
  return function(res)
    local n = #(res.names or {})
    local places = tops(area, n, "using clause does not match target specifications")
    local rows = res.rows or {}
    if #rows > 1 then
      E.raise("ERROR", "EXECUTE or FETCH ... INTO DESCRIPTOR takes one row, not %d", #rows)
    end
    local row, got = rows[1], {}
    if not row then
      return { changes = res.changes }
    end
    for k, top in ipairs(places) do
      local v = row[k]
      local groups = res.transforms
      if groups and not overload.distinct(overload.designator(session, top.type or "")) then
        -- A value of a user-defined type for an item of a predefined one (20.11 GR 6 d iii).
        local transform = require("flatql.transform")
        local from_sql = transform.output(session, groups, transform.given(session, res, k))
        if from_sql then
          v = from_sql(v)
        end
      end
      if v ~= NULL and top.type and not (area.source and area.source == res.source) then
        v = cast(session, area, v, top.type)
      end
      got[k] = v
    end
    for k, top in ipairs(places) do
      local to, v = top.x, got[k]
      to.INDICATOR = v == NULL and -1 or 0
      if v ~= NULL then
        to.DATA = v
        if CHARACTERS[to.TYPE] then
          to.RETURNED_LENGTH, to.RETURNED_OCTET_LENGTH = U8.length(v), #v
        elseif BYTES[to.TYPE] then
          to.RETURNED_LENGTH, to.RETURNED_OCTET_LENGTH = #v.s, #v.s
        elseif T.is_collection(v) then
          to.RETURNED_CARDINALITY = v.n
        end
      end
    end
    return { changes = res.changes }
  end
end

-- The areas and the cursor of a polymorphic table function's component procedures ------------

---An area for a component procedure (sqlptf.lua), of columns: { name, m (one of a plan's last) or
---type (its name), direction?, nulls? }... Its items are made as they are asked for.
---@param session table
---@param cols table[]
---@param home string? the database of the types' names
---@return table area
function M.ptf_area(session, cols, home)
  local area = { max = M.MAX, count = 0, top = 0, ptf = true }
  area.items = setmetatable({}, {
    __index = function(t, k)
      local x = { LEVEL = 0 }
      t[k] = x
      return x
    end,
  })
  local list = {}
  for i, c in ipairs(cols) do
    list[i] = {
      of = c.m and describe(session, c.m) or c.type and by_name(session, c.type, home) or {},
      m = c.m,
      name = c.name,
      nullable = true,
      direction = c.direction,
      nulls = c.nulls,
    }
  end
  fill(session, area, list, true)
  area.whole = true
  M.emptied(area)
  return area
end

---The items of a PTF area have no values: NULL, until something is put into them.
---@param area table
function M.emptied(area)
  for i = 1, area.count do
    area.items[i].DATA, area.items[i].INDICATOR = nil, -1
  end
end

---The places of an area's columns: { at (its item), type (as SQL writes it; nil: any), x }...
---@param area table
---@return table[]
function M.columns_of(area)
  return tops(area, nil, "invalid descriptor")
end

local RUN = {
  copy_descriptor = copy,
  pipe_row = pipe_row,
  allocate_descriptor = allocate,
  deallocate_descriptor = deallocate,
  set_descriptor = set,
  describe = run_describe,
}

---Run a statement about a descriptor area.
---@param session table
---@param s table
---@param param function
---@return table result
function M.run(session, s, param)
  if s.kind == "get_descriptor" then
    local names, row = M.get(session, s, param)
    return { changes = 0, names = names, rows = { row } }
  end
  RUN[s.kind](session, s, param)
  return { changes = 0 }
end

return M
