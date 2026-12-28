-- Values (ARCHITECTURE.md#values): the runtime representation of SQL values and SQLite's
-- rules for them, ported from the SQLite source (cited file.c:line, SQLite 3.55 trunk;
-- the reference results come from SQLite 3.54.1, `make golden`).
--
--   NULL sentinel  -> NULL            number          -> INTEGER (integral, |n| <= MAXINT)
--   { n = x } REAL_MT -> REAL         string          -> TEXT
--   { s = b } BLOB_MT -> BLOB         boolean         -> BOOLEAN (1 / 0 in arithmetic)
--   { s = text } JSON_MT -> JSON      (design 13.11: its text kept, its tree parsed on use)
--   { c = n, e = scale } DECIMAL_MT -> DECIMAL, exact: n * 10^-scale (numeric.lua; its text
--     is s, its nearest double n, both made when first asked for)
--   { c = n, x = exponent, p = 16 or 34 } DECFLOAT_MT -> DECFLOAT (decfloat.lua; s and n too)
--   { n = cardinality, [1..n] } ARRAY_MT -> an array (array.lua; its text is s)
--   the same, MULTISET_MT -> a multiset (multiset.lua)
--   { n = degree, [1..n], ty = its type } ROW_MT -> a row (rowvalue.lua)
--   { s = text }, { doc = tree } or { seq = items } XML_MT -> XML (xmlvalue.lua)
--
-- INTEGER values are Lua numbers that may be floats on Lua 5.3+ (arithmetic is done in
-- floating point so that it never wraps): they are never printed with tostring (see
-- format_integer) and are made integers again at the API boundary (M.tolua).
local M = {}

local floor, ceil, fmod, huge = math.floor, math.ceil, math.fmod, math.huge
local unpack = rawget(_G, "unpack") or rawget(table, "unpack") -- 5.1 / 5.2+
local bigint = require("flatql.bigint")
local jsonvalue = require("flatql.jsonvalue")
local N = require("flatql.numeric")
local F = require("flatql.decfloat")
local byte, sub, find, format = string.byte, string.sub, string.find, string.format
local rep = string.rep

---The largest integer an INTEGER holds: every interpreter flatql runs on has doubles,
---exact up to 2^53 (design 13.2). SQLite's is 2^63-1.
M.MAXINT = 2 ^ 53 - 1
local MAXINT = M.MAXINT

---@class flatql.Real
---@field n number
---@class flatql.Blob
---@field s string
---@alias flatql.Value table|number|string|boolean

---The NULL value: a Lua table puts no nil in a row (design 8.1).
M.NULL = setmetatable({}, {
  __tostring = function()
    return "NULL"
  end,
})
local NULL = M.NULL

M.REAL_MT = {
  __tostring = function(r)
    return M.format_real(r.n)
  end,
}
M.BLOB_MT = {
  __tostring = function(b)
    return "x'" .. M.hex(b.s) .. "'"
  end,
}
M.JSON_MT = {
  __tostring = function(j)
    return j.s
  end,
}
-- The time zone of the session whose statement is running: seconds east of UTC (SET TIME ZONE;
-- executor.lua M.run sets it, 0 outside a statement).
M.east = 0

-- DATE, TIME, TIMETZ, TIMESTAMP, TIMESTAMPTZ, INTERVAL (datetime.lua): { k = kind, s = text, ...
-- }. A TIMESTAMPTZ's s is made when asked for, in the session's zone.
M.DATETIME_MT = {
  __index = function(v, k)
    if k == "s" then
      return M.zoned_text(v)
    end
    return nil
  end,
  __tostring = function(v)
    return v.s
  end,
}
-- An array (array.lua).
M.ARRAY_MT = {
  __index = function(v, k)
    if k == "s" then
      return M.array_text(v)
    end
    return nil
  end,
  __tostring = function(v)
    return v.s
  end,
}
-- A multiset (multiset.lua).
M.MULTISET_MT = { __index = M.ARRAY_MT.__index, __tostring = M.ARRAY_MT.__tostring }
-- A row (rowvalue.lua).
M.ROW_MT = {
  __index = function(v, k)
    if k == "s" then
      return M.row_text(v)
    end
    return nil
  end,
  __tostring = M.ARRAY_MT.__tostring,
}
-- XML (xmlvalue.lua): its text is made of its tree when asked for.
M.XML_MT = {
  __index = function(v, k)
    if k == "s" then
      local s = require("flatql.xmlvalue").text(v)
      rawset(v, "s", s)
      return s
    end
    return nil
  end,
  __tostring = M.ARRAY_MT.__tostring,
}
-- Whether text is read as an XML document, not as content: the XML option (9075-14 4.8) of the
-- session whose statement is running (SET XML OPTION; executor.lua M.run sets it).
M.xml_document = false
-- Whether a type XML has been met: without one nothing looks for it.
M.xml = false
M.DECIMAL_MT = N.MT
M.DECFLOAT_MT = F.MT
local REAL_MT, BLOB_MT, JSON_MT, DT_MT = M.REAL_MT, M.BLOB_MT, M.JSON_MT, M.DATETIME_MT
local DEC_MT, DF_MT = M.DECIMAL_MT, M.DECFLOAT_MT
local ARRAY_MT, MULTISET_MT, ROW_MT = M.ARRAY_MT, M.MULTISET_MT, M.ROW_MT
local XML_MT = M.XML_MT

-- datetime.lua, loaded when first needed (it needs this module).
local dt_module
local function dt()
  dt_module = dt_module or require("flatql.datetime")
  return dt_module
end

-- array.lua, the same.
local array_module
local function arrays()
  array_module = array_module or require("flatql.array")
  return array_module
end

-- multiset.lua, the same.
local multiset_module
local function multisets()
  multiset_module = multiset_module or require("flatql.multiset")
  return multiset_module
end

-- rowvalue.lua, the same.
local row_module
local function charset()
  return require("flatql.charset")
end

local function rows()
  row_module = row_module or require("flatql.rowvalue")
  return row_module
end

---The text of a row: {"x":1,"y":null}.
function M.row_text(v)
  return rows().text(v)
end

---Whether a value is a row.
function M.is_row(v)
  return getmetatable(v) == ROW_MT
end

---Whether a value is XML.
function M.is_xml(v)
  return getmetatable(v) == XML_MT
end

---An error: XML where values are compared, ordered or grouped (9075-14 4.2.4).
---@param what string? the clause or the function; nil: a comparison
function M.no_xml(what)
  if not what then
    require("flatql.error").raise("ERROR", "values of type xml cannot be compared")
  end
  require("flatql.error").raise("ERROR", "%s cannot be used with type xml", what)
end

---The text of an array or a multiset: [1,null,"a b"].
function M.array_text(v)
  return arrays().text(v)
end

---Whether a value is an array.
function M.is_array(v)
  return getmetatable(v) == ARRAY_MT
end

---Whether a value is a multiset.
function M.is_multiset(v)
  return getmetatable(v) == MULTISET_MT
end

---Whether a value is an array or a multiset.
function M.is_collection(v)
  local mt = getmetatable(v)
  return mt == ARRAY_MT or mt == MULTISET_MT
end

---Whether text beside a value is read as the value's type (M.beside), so that they may be equal
---though their keys are not: a date/time value, an array, a multiset or a row.
---@param v any
---@return boolean
function M.reads_text(v)
  local mt = getmetatable(v)
  return mt == DT_MT or mt == ARRAY_MT or mt == MULTISET_MT or mt == ROW_MT
end

---Whether = of a value and any other is never true: NULL, and an array, a multiset or a row with
---a NULL in it.
---@param v any
---@return boolean
function M.equals_none(v)
  return v == NULL or (M.is_collection(v) or M.is_row(v)) and v.hole == true
end

---Whether = of two values, neither NULL, is unknown: arrays with NULL elements (array.lua), and
---multisets (multiset.lua) and rows (rowvalue.lua).
---@param a any
---@param b any
---@return boolean
function M.unknown(a, b)
  local mt = getmetatable(a)
  if mt ~= getmetatable(b) then
    return false
  end
  return mt == ARRAY_MT and arrays().unknown(a, b)
    or mt == MULTISET_MT and multisets().unknown(a, b)
    or mt == ROW_MT and rows().unknown(a, b)
end

---The text of a TIMESTAMPTZ in the session's zone.
function M.zoned_text(v)
  return dt().zoned_text(v)
end

---fn(...) computed in UTC, whatever the session's zone: what a file holds or an index has does
---not depend on who reads it.
function M.in_utc(fn, ...)
  local east = M.east
  if east == 0 then
    return fn(...)
  end
  M.east = 0
  local ok, a, b = pcall(fn, ...)
  M.east = east
  if not ok then
    error(a, 0)
  end
  return a, b
end

-- The kinds with a time zone and those without, by whether values of the two are equal when their
-- keys are (as a date's and a timestamp's are): a DATE's or a TIMESTAMP's beside a TIMESTAMPTZ's
-- are when the session is in UTC, a TIME's beside a TIMETZ's never.
local ZONES = {
  timestamptz = "point",
  timestamp = "local",
  date = "local",
  timetz = "timetz",
  time = "time",
}
local OTHER = { point = "local", ["local"] = "point", timetz = "time", time = "timetz" }

---What a date/time value is beside one with or without a time zone (OTHER), or nil.
---@param v any
---@return string?
function M.zone_kind(v)
  return getmetatable(v) == DT_MT and ZONES[v.k] or nil
end

---The zone_kind of a column's affinity.
function M.zone_kind_of(decl)
  return ZONES[decl:lower()]
end

---Whether a value may equal one of another key among values of these kinds (a set of
---zone_kind's): compared in the session's zone (M.alike).
---@param v any
---@param set table<string, boolean>
---@return boolean
function M.meets_other(v, set)
  local kind = M.zone_kind(v)
  local other = OTHER[kind]
  return other ~= nil and set[other] == true and (M.east ~= 0 or other == "time" or kind == "time")
end

---Two date/time values as they compare: of one with a time zone and one without, a TIMESTAMPTZ is
---read as its local time in the session's zone, a TIME as a TIMETZ of it; others as they are.
function M.alike(a, b)
  local za, zb = M.zone_kind(a), M.zone_kind(b)
  if za == zb or not za or OTHER[za] ~= zb then
    return a, b
  elseif za == "time" then
    return dt().cast(a, "timetz"), b
  elseif zb == "time" then
    return a, dt().cast(b, "timetz")
  elseif M.east == 0 then
    return a, b
  elseif za == "point" then
    return dt().cast(a, "timestamp"), b
  end
  return a, dt().cast(b, "timestamp")
end

---Whether a value is a date, time, timetz, timestamp, timestamptz or interval.
function M.is_datetime(v)
  return getmetatable(v) == DT_MT
end

---Two values to compare: text beside a date/time value is read as its type, whatever the
---value comes from (a column, a function, an operator). Text that is none stays text, which
---equals no date/time value. Two date/time values: M.alike.
function M.beside(a, b)
  local ta, tb = type(a), type(b)
  if ta == "table" and tb == "table" then
    return M.alike(a, b)
  elseif ta == "table" and tb == "string" and M.is_collection(a) then
    local ok, v = pcall(arrays().parse, b, a.t or "TEXT", getmetatable(a))
    return a, ok and v or b
  elseif ta == "string" and tb == "table" and M.is_collection(b) then
    local ok, v = pcall(arrays().parse, a, b.t or "TEXT", getmetatable(b))
    return ok and v or a, b
  elseif ta == "table" and tb == "string" and getmetatable(a) == ROW_MT then
    local ok, v = pcall(rows().cast, b, a.ty.name)
    return a, ok and v or b
  elseif ta == "string" and tb == "table" and getmetatable(b) == ROW_MT then
    local ok, v = pcall(rows().cast, a, b.ty.name)
    return ok and v or a, b
  elseif ta == "table" and tb == "string" and getmetatable(a) == DT_MT then
    local ok, v = pcall(dt().parse, a.k, b)
    return a, ok and v or b
  elseif ta == "string" and tb == "table" and getmetatable(b) == DT_MT then
    local ok, v = pcall(dt().parse, b.k, a)
    return ok and v or a, b
  end
  return a, b
end

---A REAL value.
---@param x number
---@return flatql.Real
function M.real(x)
  return setmetatable({ n = x + 0.0 }, REAL_MT)
end

---A BLOB value.
---@param s string the bytes
---@return flatql.Blob
function M.blob(s)
  return setmetatable({ s = s }, BLOB_MT)
end

function M.is_real(v)
  return getmetatable(v) == REAL_MT
end

function M.is_decimal(v)
  return getmetatable(v) == DEC_MT
end

function M.is_decfloat(v)
  return getmetatable(v) == DF_MT
end

---Whether a value is a REAL, a decimal or a DECFLOAT: a number that is a table with its nearest
---double in n.
function M.is_boxed(v)
  local mt = getmetatable(v)
  return mt == REAL_MT or mt == DEC_MT or mt == DF_MT
end

---A decimal from a number's text, spaces around it allowed, or nil when it is none.
---@param s string
---@return flatql.Decimal?
function M.decimal(s)
  return N.parse(s:match("^%s*(.-)%s*$"))
end

function M.is_blob(v)
  return getmetatable(v) == BLOB_MT
end

---A JSON value from its text, which must be JSON (JSONC); tree: its parsed form, when known.
---@param text string
---@param tree table?
---@return table
function M.json(text, tree)
  return setmetatable({ s = text, tree = tree }, JSON_MT)
end

function M.is_json(v)
  return getmetatable(v) == JSON_MT
end

---A JSON value's tree (jsonvalue.lua), parsed once.
function M.json_tree(v)
  local tree = v.tree ---@type table?
  if not tree then
    local err
    tree, err = jsonvalue.parse(v.s)
    if not tree then
      error("not JSON: " .. tostring(err), 2)
    end
    v.tree = tree
  end
  return tree
end

---A JSON value from text when the text is JSON, else nil (JSON affinity, design 13.11).
---@param s string
---@return table?
function M.parse_json(s)
  local tree = jsonvalue.parse(s)
  if tree then
    return M.json(s, tree)
  end
  return nil
end

---The SQL type of a value: "null", "integer", "decimal", "real", "decfloat", "text", "blob",
---"boolean", "json", "date", "time", "timetz", "timestamp", "timestamptz", "interval",
---"array", "multiset", "row" or "xml" (the result of typeof(); design 13.10, 13.11).
---@param v any
---@return string
function M.typeof(v)
  local t = type(v)
  if t == "number" then
    return "integer"
  elseif t == "string" then
    return "text"
  elseif t == "boolean" then
    return "boolean"
  elseif v == NULL then
    return "null"
  end
  local mt = getmetatable(v)
  if mt == REAL_MT then
    return "real"
  elseif mt == DEC_MT then
    return "decimal"
  elseif mt == BLOB_MT then
    return "blob"
  elseif mt == JSON_MT then
    return "json"
  elseif mt == DT_MT then
    return v.k
  elseif mt == DF_MT then
    return "decfloat"
  elseif mt == ARRAY_MT then
    return "array"
  elseif mt == MULTISET_MT then
    return "multiset"
  elseif mt == ROW_MT then
    return "row"
  elseif mt == XML_MT then
    return "xml"
  end
  error("not a flatql value: " .. tostring(v), 2)
end

-- PostgreSQL's names of the types, for its messages ("cannot cast type date to integer").
local PG_NAMES = {
  integer = "integer",
  decimal = "numeric",
  real = "double precision",
  text = "text",
  blob = "bytea",
  boolean = "boolean",
  json = "json",
  date = "date",
  time = "time without time zone",
  timetz = "time with time zone",
  timestamp = "timestamp without time zone",
  timestamptz = "timestamp with time zone",
  interval = "interval",
  xml = "xml",
}

---A value's type as PostgreSQL names it.
function M.type_name(v)
  local t = M.typeof(v)
  if t == "array" then
    return (v.t or "text"):lower() .. "[]"
  elseif t == "multiset" then
    return (v.t or "text"):lower() .. " multiset"
  elseif t == "row" then
    return require("flatql.overload").name(v.ty.name)
  end
  return PG_NAMES[t] or t
end

---Hex digits of some bytes, upper case (SQLite's hex()).
---@param s string
---@return string
function M.hex(s)
  return (s:gsub(".", function(c)
    return format("%02X", byte(c))
  end))
end

-- Text to numbers --------------------------------------------------------------------

-- sqlite3Isspace: space, \t, \n, \v, \f, \r.
local NONSPACE = "[^ \t\n\v\f\r]"

---SQLite's sqlite3AtoF (util.c): the number at the start of s, ignoring leading and
---trailing whitespace. Returns the value (0 when no prefix of s is a number), whether
---the whole of s is that number, whether any prefix is one, and whether the number is
---not an integer (has a "." or an exponent, or is Inf). The value itself is converted
---by the C library (correctly rounded) where SQLite uses its own 19-digit mantissa: they
---differ only beyond 19 significant digits.
---@param s string
---@return number value, boolean full, boolean prefix, boolean nonint
function M.atof(s)
  local i = find(s, NONSPACE) or (#s + 1)
  local start = i
  local c = byte(s, i)
  if c == 45 or c == 43 then -- - +
    i = i + 1
  end
  local _, e = find(s, "^%d*", i)
  local int_digits = e >= i
  i = e + 1
  local nonint = false
  if byte(s, i) == 46 then -- .
    local _, e2 = find(s, "^%d*", i + 1)
    if e2 <= i and not int_digits then
      return 0, false, false, false
    end
    i, nonint = e2 + 1, true
  elseif not int_digits then
    -- No digits: only "Inf" (any case), exactly, after an optional sign (util.c:1260).
    local rest = sub(s, i)
    if rest:lower() == "inf" then
      return (c == 45 and -huge or huge), true, true, true
    end
    return 0, false, false, false
  end
  c = byte(s, i)
  if c == 101 or c == 69 then -- e E
    local _, e3 = find(s, "^[%+%-]?%d+", i + 1)
    if e3 then
      i, nonint = e3 + 1, true
    end
  end
  local value = tonumber(sub(s, start, i - 1)) or 0
  local full = find(s, NONSPACE, i) == nil
  return value, full, true, nonint
end

---SQLite's sqlite3Atoi64 (util.c), with flatql's range: the integer at the start of s and
---a code: -1 no digits, 0 an integer that fits, 1 an integer followed by other text, 2 an
---integer too large (the value is then +-MAXINT).
---@param s string
---@return number value, integer rc
function M.atoi(s)
  local i = find(s, NONSPACE) or (#s + 1)
  local neg = false
  local c = byte(s, i)
  if c == 45 then
    neg, i = true, i + 1
  elseif c == 43 then
    i = i + 1
  end
  local _, e = find(s, "^%d*", i)
  if e < i then
    return 0, -1
  end
  local digits = sub(s, i, e):gsub("^0+", "")
  local rc = find(s, NONSPACE, e + 1) and 1 or 0
  local u = #digits == 0 and 0 or tonumber(digits)
  if #digits > 16 or u > MAXINT then
    return neg and -MAXINT or MAXINT, 2
  end
  if neg then
    u = -u
  end
  return u + 0, rc
end

-- An array, or XML, is no number, whatever its text begins with.
local function no_number(v, name)
  require("flatql.error").raise("ERROR", "cannot cast type %s to %s", M.type_name(v), name)
end

---The numeric kind of a value, as SQLite's numericType / computeNumericType (vdbe.c): for
---text and blobs, an integer when the text is one that fits, else a real. A decimal is "dec"
---and itself, a DECFLOAT "dec" and the decimal of its value.
---@param v flatql.Value
---@return "int"|"real"|"dec"|"null" kind, any value
function M.numeric(v)
  local t = type(v)
  if t == "number" then
    return "int", v
  elseif t == "boolean" then
    return "int", v and 1 or 0
  elseif v == NULL then
    return "null"
  elseif getmetatable(v) == REAL_MT then
    return "real", v.n
  elseif getmetatable(v) == DEC_MT then
    return "dec", v
  elseif getmetatable(v) == DF_MT then
    return "dec", F.decimal(v --[[@as flatql.Decfloat]])
  elseif M.is_collection(v) or M.is_row(v) or M.is_xml(v) then
    no_number(v, "numeric")
  end
  local s = t == "string" and v or v.s
  local r, full, _, nonint = M.atof(s)
  local ix, rc = M.atoi(s)
  if full then
    if not nonint and rc == 0 then
      return "int", ix
    end
  elseif not nonint and rc <= 1 then
    return "int", ix
  end
  return "real", r
end

---applyNumericAffinity (vdbe.c): text that is a number, all of it, becomes that number (one of
---more digits than a double tells apart a decimal); other values stay as they are.
---@param v flatql.Value
---@return flatql.Value
function M.numeric_affinity(v)
  if type(v) ~= "string" then
    return v
  end
  local r, full, _, nonint = M.atof(v)
  if not full then
    return v
  end
  if not nonint then
    local i, rc = M.atoi(v)
    if rc == 0 then
      return i
    end
  end
  if #v > 15 and not find(v, "[iI]") then
    return M.decimal(v) or M.real(r)
  end
  return M.real(r)
end

---numeric_affinity beside a REAL column: a decimal as the REAL nearest to it too, so that what
---it is compared with, and looked up by, is what the column can hold.
---@param v flatql.Value
---@return flatql.Value
function M.real_affinity(v)
  v = M.numeric_affinity(v)
  if type(v) == "table" and getmetatable(v) == DEC_MT then
    return M.real(v.n)
  end
  return v
end

---Text beside a DECFLOAT column that is a number, all of it, as the DECFLOAT(34) it is; other
---values as they are: they compare by their exact values.
---@param v flatql.Value
---@return flatql.Value
function M.decfloat_affinity(v)
  if type(v) ~= "string" then
    return v
  end
  return F.parse(v:match("^%s*(.-)%s*$"), 34) or v
end

---A REAL truncated to an INTEGER, saturating at +-MAXINT (sqlite3RealToI64, vdbemem.c:907).
---@param r number
---@return number
function M.real_to_int(r)
  if r ~= r then
    return 0
  elseif r <= -MAXINT then
    return -MAXINT
  elseif r >= MAXINT then
    return MAXINT
  end
  local i = r >= 0 and floor(r) or ceil(r)
  return i + 0
end

---A value as a double (sqlite3VdbeRealValue): text by its numeric prefix, NULL as 0.
---@param v flatql.Value
---@return number
function M.realvalue(v)
  local t = type(v)
  if t == "number" then
    return v
  elseif t == "boolean" then
    return v and 1 or 0
  elseif t == "string" then
    return (M.atof(v))
  elseif v == NULL then
    return 0
  end
  local mt = getmetatable(v)
  if mt == REAL_MT or mt == DEC_MT or mt == DF_MT then
    return v.n
  elseif mt == ARRAY_MT or mt == MULTISET_MT or mt == ROW_MT or mt == XML_MT then
    no_number(v, "double precision")
  end
  return (M.atof(v.s))
end

---A value as an integer (sqlite3VdbeIntValue): REAL truncated, text by its integer prefix.
---@param v flatql.Value
---@return number
function M.intvalue(v)
  local t = type(v)
  if t == "number" then
    return v
  elseif t == "boolean" then
    return v and 1 or 0
  elseif t == "string" then
    return (M.atoi(v))
  elseif v == NULL then
    return 0
  elseif getmetatable(v) == REAL_MT then
    return M.real_to_int(v.n)
  elseif getmetatable(v) == DEC_MT then
    return N.trunc(v, 0).c or (N.compare(v, 0) < 0 and -MAXINT or MAXINT)
  elseif getmetatable(v) == DF_MT then
    return M.intvalue(F.decimal(v --[[@as flatql.Decfloat]]))
  elseif M.is_collection(v) or M.is_row(v) or M.is_xml(v) then
    no_number(v, "integer")
  end
  return (M.atoi(v.s))
end

---Truth of a value in WHERE, NOT, AND, OR (sqlite3VdbeBooleanValue, vdbemem.c:796): nil
---for NULL.
---@param v flatql.Value
---@return boolean?
function M.truth(v)
  local t = type(v)
  if t == "boolean" then
    return v
  elseif t == "number" then
    return v ~= 0
  elseif v == NULL then
    return nil
  elseif t == "table" and getmetatable(v) == DEC_MT then
    return not N.is_zero(v)
  elseif t == "table" and getmetatable(v) == DF_MT then
    return not F.is_zero(v)
  elseif t == "table" and (M.is_collection(v) or M.is_row(v) or M.is_xml(v)) then
    no_number(v, "boolean")
  end
  return M.realvalue(v) ~= 0
end

-- Arithmetic -------------------------------------------------------------------------

local function int_like(v)
  local t = type(v)
  return t == "number" or t == "boolean"
end

local function as_int(v)
  if v == true then
    return 1
  elseif v == false then
    return 0
  end
  return v
end

-- Truncating division of two integers (C's /), exact although computed in doubles.
local function idiv(b, a)
  local q = b / a
  q = q >= 0 and floor(q) or ceil(q)
  local r = b - q * a
  -- The double quotient may be off by one near large values: fix it so that r has the
  -- sign of b (or is 0) and |r| < |a|.
  local sa = a > 0 and 1 or -1
  local sb = b >= 0 and 1 or -1
  while r ~= 0 and ((r > 0) ~= (b > 0) or (r < 0 and -r or r) >= (a < 0 and -a or a)) do
    if (r > 0) == (b > 0) then
      q = q + sa * sb
    else
      q = q - sa * sb
    end
    r = b - q * a
  end
  return q + 0
end

---@return any
local function by_zero()
  return require("flatql.error").raise("ERROR", "division by zero")
end

local function fp_math(op, left, right)
  -- Floats: on Lua 5.3+ an integer subtype would wrap around on overflow.
  local ra, rb = M.realvalue(right) + 0.0, M.realvalue(left) + 0.0
  local r
  if op == "+" then
    r = rb + ra
  elseif op == "-" then
    r = rb - ra
  elseif op == "*" then
    r = rb * ra
  elseif op == "/" then
    if ra == 0 then
      return by_zero()
    end
    r = rb / ra
  else -- %: the integer parts, the result a REAL (vdbe.c, fp_math), exact (design 13.4)
    return M.remainder(left, right)
  end
  if r ~= r then
    return NULL
  end
  if r == 0 then
    r = 0 -- no -0.0
  end
  return M.real(r)
end

-- The exact integer part of a value, as the % of SQLite takes it (sqlite3VdbeIntValue)
-- but without saturating (design 13.4): a REAL truncated, text by its integer prefix.
-- Returns a number when it is within +-MAXINT, else a sign and a bigint magnitude; nil
-- for an infinite REAL.
local function exact_int(v)
  local t = type(v)
  if t == "number" then
    return v
  elseif t == "boolean" then
    return v and 1 or 0
  elseif getmetatable(v) == REAL_MT then
    local x = v.n
    if x ~= x or x == huge or x == -huge then
      return nil
    end
    x = x >= 0 and floor(x) or ceil(x)
    if x <= MAXINT and x >= -MAXINT then
      return x + 0
    end
    return nil, x < 0, bigint.from_double(x)
  end
  local s = t == "string" and v or v.s
  local i = find(s, NONSPACE) or (#s + 1)
  local neg = byte(s, i) == 45
  if neg or byte(s, i) == 43 then
    i = i + 1
  end
  local digits = (s:match("^%d*", i)):gsub("^0+", "")
  if #digits <= 15 then
    local n = tonumber(digits) or 0
    return neg and -n or n
  end
  return nil, neg, bigint.from_digits(digits)
end

---left % right when an operand is not an INTEGER (fp_math's %, vdbe.c): the remainder of
---the exact integer parts, its sign the dividend's, as a REAL; an error for a divisor whose
---integer part is 0, NULL for an infinite operand. Exact for any size (design 13.4: where
---SQLite saturates the parts at 2^63-1, flatql takes their mathematical value).
---@param left flatql.Value
---@param right flatql.Value
---@return flatql.Value
function M.remainder(left, right)
  local a, _, abig = exact_int(right) -- the divisor's sign does not matter
  local b, bneg, bbig = exact_int(left)
  if (a == nil and abig == nil) or (b == nil and bbig == nil) then
    return NULL
  end
  if a == 0 then
    return by_zero()
  end
  if a and b then
    if a == -1 then
      a = 1
    end
    local r = fmod(b, a)
    return M.real(r == 0 and 0 or r)
  end
  local am = abig or bigint.from_double(a --[[@as number]])
  local bm = bbig or bigint.from_double(b --[[@as number]])
  if b then
    bneg = b < 0
  end
  local r = bigint.tonumber(bigint.mod(bm, am))
  if r ~= 0 and bneg then
    r = -r
  end
  return M.real(r)
end

-- + - * / % of decimals (INTEGERs too), exact but for a quotient's digits (numeric.lua).
local function exact_math(op, left, right)
  if op == "+" then
    return N.add(left, right)
  elseif op == "-" then
    return N.sub(left, right)
  elseif op == "*" then
    return N.mul(left, right)
  elseif N.is_zero(right) then
    return by_zero()
  end
  return (op == "/" and N.div or N.mod)(left, right)
end

-- What a value is in arithmetic beside a DECFLOAT(p): a REAL the number M.shortest is and a
-- DECFLOAT(34); text that is a number that one; NULL NULL.
local function decfloat_operand(v, p)
  local mt = getmetatable(v)
  if mt == DF_MT or v == NULL then
    return v
  elseif type(v) == "string" then
    local x = F.parse(v:match("^%s*(.-)%s*$"), p)
    if x then
      return x
    end
  end
  local kind, x = M.numeric(v)
  if kind == "real" then
    x = M.shortest(x)
    return F.from(x, mt == REAL_MT and 34 or p)
  end
  return x
end

-- + - * / % with a DECFLOAT among them.
local function decfloat_math(op, left, right)
  local p = (getmetatable(left) == DF_MT and left or right).p
  local a, b = decfloat_operand(left, p), decfloat_operand(right, p)
  if a == NULL or b == NULL then
    return NULL
  elseif op == "+" then
    return F.add(a, b)
  elseif op == "-" then
    return F.sub(a, b)
  elseif op == "*" then
    return F.mul(a, b)
  elseif F.compare(b, 0) == 0 then
    return by_zero()
  end
  return (op == "/" and F.div or F.mod)(a, b)
end

---left op right for op in + - * / %, as SQLite's OP_Add ... OP_Remainder (vdbe.c:1963):
---exact between integers (text that is an integer included) and decimals, an INTEGER when both
---are and the result fits, else a decimal; with a REAL, or other text, floating point; with a
---DECFLOAT one; NULL with a NULL operand or a NaN result; an error for a zero divisor.
---@param op "+"|"-"|"*"|"/"|"%"
---@param left flatql.Value
---@param right flatql.Value
---@return flatql.Value
function M.arith(op, left, right)
  local ia, ib
  if getmetatable(left) == DT_MT or getmetatable(right) == DT_MT then
    if left == NULL or right == NULL then
      return NULL
    end
    return dt().arith(op, left, right) -- PostgreSQL's date/time operators
  end
  if int_like(left) and int_like(right) then
    ia, ib = as_int(right), as_int(left)
  elseif left == NULL or right == NULL then
    return NULL
  elseif getmetatable(left) == DF_MT or getmetatable(right) == DF_MT then
    return decfloat_math(op, left, right)
  else
    local ka, va = M.numeric(right)
    local kb, vb = M.numeric(left)
    if ka ~= "int" or kb ~= "int" then
      if ka == "real" or kb == "real" then
        return fp_math(op, left, right)
      end
      return exact_math(op, vb, va)
    end
    ia, ib = va, vb
  end
  local r
  if op == "+" then
    r = ib + 0.0 + ia
  elseif op == "-" then
    r = ib + 0.0 - ia
  elseif op == "*" then
    r = (ib + 0.0) * ia
  elseif op == "/" then
    if ia == 0 then
      return by_zero()
    end
    return idiv(ib, ia)
  else
    if ia == 0 then
      return by_zero()
    elseif ia == -1 then
      ia = 1
    end
    r = fmod(ib --[[@as number]], ia --[[@as number]])
    return r == 0 and 0 or r
  end
  if r > MAXINT or r < -MAXINT then
    return exact_math(op, ib, ia)
  end
  return r == 0 and 0 or r
end

-- Bitwise operators ------------------------------------------------------------------

-- 64-bit integers as two halves, hi (signed, -2^31 .. 2^31-1) and lo (0 .. 2^32-1): the
-- value is hi * 2^32 + lo, exact in doubles on every Lua.
local TWO32 = 2 ^ 32
local INT64_LIMIT = 9223372036854774784 -- sqlite3RealToI64's bound (vdbemem.c:909)

local function split(x)
  local hi = floor(x / TWO32)
  return hi, x - hi * TWO32
end

-- The 64-bit integer SQLite's bitwise operators take of a value (sqlite3VdbeIntValue,
-- vdbemem.c:644): an INTEGER as it is, a REAL truncated and saturated, text and blobs by
-- their integer prefix (sqlite3Atoi64, saturated), a boolean 1 or 0.
local function int64(v)
  local t = type(v)
  if t == "number" then
    return split(v)
  elseif t == "boolean" then
    return 0, v and 1 or 0
  elseif getmetatable(v) == REAL_MT then
    local x = v.n
    if x ~= x then
      return 0, 0
    elseif x >= INT64_LIMIT then
      return TWO32 / 2 - 1, TWO32 - 1
    elseif x <= -INT64_LIMIT then
      return -TWO32 / 2, 0
    end
    return split(x >= 0 and floor(x) or ceil(x))
  elseif getmetatable(v) == DF_MT then
    v = F.decimal(v --[[@as flatql.Decfloat]])
  end
  local s = t == "string" and v or v.s
  local i = find(s, NONSPACE) or (#s + 1)
  local neg = byte(s, i) == 45
  if neg or byte(s, i) == 43 then
    i = i + 1
  end
  -- The magnitude, digit by digit in the two halves, saturated past 2^63.
  local hi, lo = 0, 0
  for d in (s:match("^%d*", i)):gmatch("%d") do
    lo = lo * 10 + tonumber(d)
    local carry = floor(lo / TWO32)
    hi, lo = hi * 10 + carry, lo - carry * TWO32
    if hi >= TWO32 / 2 then
      return neg and -TWO32 / 2 or TWO32 / 2 - 1, neg and 0 or TWO32 - 1
    end
  end
  if neg and (hi ~= 0 or lo ~= 0) then -- two's complement of the magnitude
    hi, lo = -hi - 1, TWO32 - lo
    if lo == TWO32 then
      hi, lo = hi + 1, 0
    end
  end
  return hi, lo
end

-- A 64-bit integer as a value: an INTEGER within +-MAXINT, else a decimal.
local function from64(hi, lo)
  local x = hi * TWO32 + lo
  if x > MAXINT or x < -MAXINT then
    return N.add(N.mul(hi, TWO32), lo)
  end
  return x + 0
end

-- a op b on 32-bit unsigned words, op "&" or "|", four bits at a time by a table.
local NIBBLE = { ["&"] = {}, ["|"] = {} }
for x = 0, 15 do
  for y = 0, 15 do
    local both, either, bit = 0, 0, 1
    for k = 0, 3 do
      local bx, by = floor(x / 2 ^ k) % 2, floor(y / 2 ^ k) % 2
      both = both + ((bx == 1 and by == 1) and bit or 0)
      either = either + ((bx == 1 or by == 1) and bit or 0)
      bit = bit * 2
    end
    NIBBLE["&"][x * 16 + y] = both
    NIBBLE["|"][x * 16 + y] = either
  end
end

local function word(op, a, b)
  local tbl, r, scale = NIBBLE[op], 0, 1
  for _ = 1, 8 do
    local x, y = a % 16, b % 16
    r = r + tbl[x * 16 + y] * scale
    a, b, scale = (a - x) / 16, (b - y) / 16, scale * 16
  end
  return r
end

---left op right for op in & | << >>, as SQLite's OP_BitAnd ... OP_ShiftRight
---(vdbe.c:2104) on 64-bit integers: NULL with a NULL operand; a shift by a negative
---amount shifts the other way, by 64 or more gives 0 (-1 for >> of a negative value).
---@param op "&"|"|"|"<<"|">>"
---@param left flatql.Value
---@param right flatql.Value
---@return flatql.Value
function M.bitwise(op, left, right)
  if left == NULL or right == NULL then
    return NULL
  end
  local ah, al = int64(left)
  if op == "&" or op == "|" then
    local bh, bl = int64(right)
    local h = word(op, ah % TWO32, bh % TWO32)
    if h >= TWO32 / 2 then
      h = h - TWO32
    end
    return from64(h, word(op, al, bl))
  end
  local nh, nl = int64(right)
  local n = nh * TWO32 + nl -- exact enough: only its sign and whether it is under 64
  if n == 0 then
    return from64(ah, al)
  elseif n < 0 then
    op = op == "<<" and ">>" or "<<"
    n = n > -64 and -n or 64
  end
  if n >= 64 then
    return (op == "<<" or ah >= 0) and 0 or -1
  end
  -- Each step exact in doubles: every product has at most 32 significant bits.
  if op == ">>" then -- arithmetic: floor(x / 2^n)
    if n >= 32 then
      return floor(ah / 2 ^ (n - 32)) + 0
    end
    local p = 2 ^ n
    return from64(floor(ah / p), floor(al / p) + (ah % p) * 2 ^ (32 - n))
  end
  -- x * 2^n modulo 2^64, as signed.
  local hi, lo
  if n >= 32 then
    hi, lo = (al * 2 ^ (n - 32)) % TWO32, 0
  else
    local p = 2 ^ n
    local shifted = al * p
    lo = shifted % TWO32
    hi = ((ah % TWO32) * p % TWO32 + floor(shifted / TWO32)) % TWO32
  end
  if hi >= TWO32 / 2 then
    hi = hi - TWO32
  end
  return from64(hi, lo)
end

---~v (OP_BitNot, vdbe.c:2757): -v - 1 of its 64-bit integer; NULL for NULL.
function M.bitnot(v)
  if v == NULL then
    return NULL
  end
  local h, l = int64(v)
  return from64(-h - 1, TWO32 - 1 - l)
end

---Unary minus: 0 - v, as SQLite codes it (expr.c, TK_UMINUS).
function M.negate(v)
  if getmetatable(v) == DT_MT then
    return dt().negate(v)
  elseif getmetatable(v) == DF_MT then
    return F.negate(v)
  end
  return M.arith("-", 0, v)
end

-- Numbers to text --------------------------------------------------------------------

---An INTEGER as text.
---@param n number
---@return string
function M.format_integer(n)
  return format("%d", n)
end

-- tonumber of digits * 10^e: sqlite3Fp10Convert2, correctly rounded by the C library.
local function fp10(digits, e)
  return tonumber(digits .. "e" .. e)
end

---How many significant digits "%!.17g" shows of x > 0: 17, fewer when they round-trip,
---decided as SQLite decides (sqlite3FpDecode's iRound==17 case, util.c:1487) on 18
---digits of the double.
---@param x number
---@return integer
function M.digits17(x)
  local lead, rest, ex = format("%.17e", x):match("^(%d)%.(%d+)e([%+%-]%d+)$")
  local z = lead .. rest -- 18 digits, value = z * 10^exp
  local n = #z
  local iDP = tonumber(ex) + 1
  local exp = iDP - n
  local iRound = 17
  local function at(k) -- z[k], 0-based as in util.c
    return sub(z, k + 1, k + 1)
  end
  if at(15) == "9" and at(14) == "9" then
    local jj = 14
    while jj > 0 and at(jj - 1) == "9" do
      jj = jj - 1
    end
    local v2
    if jj == 0 then
      v2 = "1"
    else
      v2 = format("%.0f", tonumber(sub(z, 1, jj)) + 1)
    end
    if x == fp10(v2, exp + n - jj) then
      iRound = jj + 1
    end
  elseif iDP >= n or (at(15) == "0" and at(14) == "0" and at(13) == "0") then
    local jj = 13
    while at(jj - 1) == "0" do
      jj = jj - 1
    end
    if x == fp10(sub(z, 1, jj), exp + n - jj) then
      iRound = jj + 1
    end
  end
  return iRound
end

---A REAL as text, with SQLite's rules for "%!.17g" (vdbeMemRenderNum, vdbemem.c:107) but
---correctly rounded digits (design 13.4): 17 significant digits, fewer when they
---round-trip (sqlite3FpDecode's iRound==17 case, util.c:1487),
---trailing zeros removed but ".0" kept (the "!" flag, printf.c:738), exponent form below
---1e-4 and from 1e17.
---@param r number
---@return string
function M.format_real(r)
  if r ~= r then
    return "NaN"
  elseif r == huge then
    return "Inf"
  elseif r == -huge then
    return "-Inf"
  elseif r == 0 then
    return "0.0"
  end
  local neg = r < 0
  local x = neg and -r or r
  local iRound = M.digits17(x)
  -- The digits themselves: the double correctly rounded to iRound digits (the C library),
  -- the closest text of that length. SQLite rounds its own approximate 18 digits instead
  -- and is one off in the last digit for about 1.6% of values (design 13.4).
  local l2, r2, e2 = format("%." .. (iRound - 1) .. "e", x):match("^(%d)%.?(%d*)e([%+%-]%d+)$")
  local iDP = tonumber(e2) + 1
  local d = { byte(l2 .. r2, 1, -1) }
  local digits = string.char(unpack(d)):gsub("0+$", "")
  if digits == "" then
    digits = "0"
  end
  local nd = #digits
  -- printf.c etGENERIC with precision 17: exponent form when exp < -4 or exp > 16.
  local e = iDP - 1
  local out
  if e < -4 or e > 16 then
    local frac = sub(digits, 2)
    out = sub(digits, 1, 1) .. "." .. (frac == "" and "0" or frac)
    out = out .. (e < 0 and "e-" or "e+") .. format("%02d", e < 0 and -e or e)
  elseif e < 0 then
    out = "0." .. string.rep("0", -e - 1) .. digits
  elseif nd > e + 1 then
    out = sub(digits, 1, e + 1) .. "." .. sub(digits, e + 2)
  else
    out = digits .. string.rep("0", e + 1 - nd) .. ".0"
  end
  return neg and ("-" .. out) or out
end

---Any value as text, as SQLite stringifies it (concatenation, CAST AS TEXT): NULL stays
---NULL; booleans are 'true' / 'false' (design 13.10).
---@param v flatql.Value
---@return string|table
function M.totext(v)
  local t = type(v)
  if t == "string" then
    return v
  elseif t == "number" then
    return format("%d", v)
  elseif t == "boolean" then
    return v and "true" or "false"
  elseif v == NULL then
    return NULL
  elseif getmetatable(v) == REAL_MT then
    return M.format_real(v.n)
  end
  return v.s
end

-- Comparison and hashing -------------------------------------------------------------

-- Lua compares strings with strcoll: in a locale other than C, that is not byte order.
local function c_locale()
  local l = os.setlocale(nil, "collate")
  return l == "C" or l == "POSIX"
end
local fast_strcmp = c_locale()

---Check the collation locale again (a host may call setlocale): the executor does it once
---per statement.
function M.refresh_locale()
  fast_strcmp = c_locale()
end

---Compare two strings byte by byte (memcmp, then length): -1, 0 or 1.
---@param a string
---@param b string
---@return integer
function M.strcmp(a, b)
  if a == b then
    return 0
  end
  if fast_strcmp and not find(a, "%z") and not find(b, "%z") then
    return a < b and -1 or 1
  end
  local n = #a < #b and #a or #b
  local i = 1
  while i <= n do
    local j = i + 63 > n and n or i + 63
    if sub(a, i, j) ~= sub(b, i, j) then
      for k = i, j do
        local x, y = byte(a, k), byte(b, k)
        if x ~= y then
          return x < y and -1 or 1
        end
      end
    end
    i = j + 1
  end
  return #a < #b and -1 or (#a > #b and 1 or 0)
end

local function class(v)
  local t = type(v)
  if t == "number" or t == "boolean" then
    return 1
  elseif t == "string" then
    return 2
  elseif v == NULL then
    return 0
  end
  local mt = getmetatable(v)
  if mt == REAL_MT or mt == DEC_MT or mt == DF_MT then
    return 1
  elseif mt == JSON_MT then
    return 4
  elseif mt == DT_MT then
    return dt().CLASS[v.k]
  elseif mt == ARRAY_MT then
    return 8
  elseif mt == MULTISET_MT then
    return 9
  elseif mt == ROW_MT then
    return 10
  elseif mt == XML_MT then
    M.no_xml()
  end
  return 3
end

---Compare two values in SQLite's order (sqlite3MemCompare): NULL < numbers (BOOLEAN as
---1 / 0; decimals exactly, beside a REAL as doubles; a DECFLOAT exactly, beside a REAL too, which
---is the number M.shortest is) < text < blobs; text by the collation's
---compare (bytes by default); then JSON, then dates and timestamps (one time line), times,
---intervals, then arrays, then multisets (of which two that are the same give 0; they have no
---order, and what needs one refuses them before), then rows. -1, 0 or 1.
---@param a flatql.Value
---@param b flatql.Value
---@param collate (fun(a: string, b: string): integer)?
---@return integer
function M.compare(a, b, collate)
  local ca, cb = class(a), class(b)
  if ca ~= cb then
    return ca < cb and -1 or 1
  end
  if ca == 1 then
    if type(a) == "table" or type(b) == "table" then
      local ma, mb = getmetatable(a), getmetatable(b)
      if ma == DF_MT or mb == DF_MT then
        if ma == REAL_MT then
          if a.n == huge or a.n == -huge then
            return a.n > 0 and 1 or -1
          end
          a = M.shortest(a.n)
        elseif mb == REAL_MT then
          if b.n == huge or b.n == -huge then
            return b.n > 0 and -1 or 1
          end
          b = M.shortest(b.n)
        end
        return F.compare(as_int(a), as_int(b))
      elseif ma == DEC_MT and mb ~= REAL_MT or mb == DEC_MT and ma ~= REAL_MT then
        return N.compare(as_int(a), as_int(b))
      end
    end
    local x, y = M.realvalue(a), M.realvalue(b)
    return x < y and -1 or (x > y and 1 or 0)
  elseif ca == 2 then
    return (collate or M.strcmp)(a --[[@as string]], b --[[@as string]])
  elseif ca == 3 then
    return M.strcmp(a.s, b.s)
  elseif ca == 4 then
    return jsonvalue.compare(M.json_tree(a), M.json_tree(b))
  elseif ca == 8 then
    return arrays().compare(a --[[@as table]], b --[[@as table]])
  elseif ca == 9 then
    return multisets().compare(a --[[@as table]], b --[[@as table]])
  elseif ca == 10 then
    return rows().compare(a --[[@as table]], b --[[@as table]])
  elseif ca >= 5 then
    return dt().compare(a, b)
  end
  return 0
end

---compare, but 0 only for values of one key(): a decimal beside a REAL is compared exactly, with
---the number M.shortest is. So it is an order (compare says that 2^53 as a REAL equals two decimals
---that differ), and sorting by it brings the values of a group together.
---@param a flatql.Value
---@param b flatql.Value
---@param collate (fun(a: string, b: string): integer)?
---@return integer
function M.compare_keys(a, b, collate)
  local c = M.compare(a, b, collate)
  if c == 0 and type(a) == "table" and type(b) == "table" then
    local ma, mb = getmetatable(a), getmetatable(b)
    if ma == REAL_MT and mb == DEC_MT then
      return N.compare(as_int(M.shortest(a.n)), b)
    elseif ma == DEC_MT and mb == REAL_MT then
      return N.compare(a, as_int(M.shortest(b.n)))
    end
  end
  return c
end

---A Lua table key for a value, equal for values SQL finds equal (design 13.6): numbers
---(1, 1.0 and true share a key), text and blobs apart, NULL itself. A decimal that is not the
---number M.shortest of a REAL has a key of its own, though it may compare equal to it (numeric.lua
---key).
---@param v flatql.Value
---@return any
function M.key(v)
  local t = type(v)
  if t == "number" then
    return v
  elseif t == "string" then
    if byte(v, 1) == 255 then
      return "\255t" .. v
    end
    return v
  elseif t == "boolean" then
    return v and 1 or 0
  elseif v == NULL then
    return NULL
  end
  local mt = getmetatable(v)
  if mt == REAL_MT then
    return v.n
  elseif mt == DEC_MT then
    return N.key(v)
  elseif mt == JSON_MT then
    return "\255j" .. jsonvalue.key(M.json_tree(v))
  elseif mt == DT_MT then
    return dt().key(v)
  elseif mt == DF_MT then
    return F.key(v)
  elseif mt == ARRAY_MT then
    return arrays().key(v)
  elseif mt == MULTISET_MT then
    return multisets().key(v)
  elseif mt == ROW_MT then
    return rows().key(v)
  elseif mt == XML_MT then
    M.no_xml()
  end
  return "\255b" .. v.s
end

---One string key for several values (a row of a UNIQUE index, a GROUP BY or DISTINCT
---key): equal exactly when every value is equal as key() sees it; text first goes through
---its collation's key function, when there is one.
---@param vals flatql.Value[]
---@param n integer
---@param keyfns (fun(s: string): string)[]? per value
---@return string
function M.tuple_key(vals, n, keyfns)
  local parts = {}
  for i = 1, n do
    local v = vals[i]
    if keyfns and keyfns[i] and type(v) == "string" then
      v = keyfns[i](v)
    end
    local k = M.key(v)
    local t = type(k)
    if t == "number" then
      parts[i] = k == 0 and "n0" or ("n" .. format("%.17g", k))
    elseif t == "string" then
      parts[i] = "s" .. #k .. ":" .. k
    else
      parts[i] = "z"
    end
  end
  return table.concat(parts, "|")
end

-- Declared types ---------------------------------------------------------------------

-- PostgreSQL's date/time type names (without their precision), and the type each is.
local DATETIME_TYPES = {
  DATE = "DATE",
  TIME = "TIME",
  ["TIME WITHOUT TIME ZONE"] = "TIME",
  TIMETZ = "TIMETZ",
  ["TIME WITH TIME ZONE"] = "TIMETZ",
  TIMESTAMP = "TIMESTAMP",
  ["TIMESTAMP WITHOUT TIME ZONE"] = "TIMESTAMP",
  TIMESTAMPTZ = "TIMESTAMPTZ",
  ["TIMESTAMP WITH TIME ZONE"] = "TIMESTAMPTZ",
  INTERVAL = "INTERVAL",
}

-- INTERVAL with its fields: INTERVAL DAY, INTERVAL DAY TO SECOND (datetime.qualifier_of).
local INTERVALS = {}
do
  local fields = { "YEAR", "MONTH", "DAY", "HOUR", "MINUTE", "SECOND" }
  for i, from in ipairs(fields) do
    INTERVALS["INTERVAL " .. from] = "INTERVAL"
    for k = i + 1, #fields do
      if (i == 1) == (k == 2) then -- YEAR TO MONTH, or fields from DAY down
        INTERVALS["INTERVAL " .. from .. " TO " .. fields[k]] = i ~= 2 and "INTERVAL" or nil
      end
    end
  end
end

local datetime_names = {} -- name -> its type or false (CAST asks for each row)

---The date/time type a declared type name names (TIMESTAMP(3) WITH TIME ZONE is
---TIMESTAMPTZ), or nil.
---@param name string?
---@return string?
function M.datetime_type(name)
  if not name then
    return nil
  end
  local known = datetime_names[name]
  if known == nil then
    local u = name:upper():gsub("%s*%b()%s*", " "):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
    known = DATETIME_TYPES[u] or INTERVALS[u] or false
    datetime_names[name] = known
  end
  return known or nil
end

-- A date/time declared type's kind (typeof's name).
local KINDS = {
  DATE = "date",
  TIME = "time",
  TIMETZ = "timetz",
  TIMESTAMP = "timestamp",
  TIMESTAMPTZ = "timestamptz",
  INTERVAL = "interval",
}
M.DATETIME_KINDS = KINDS

-- Whether a multiset was named or made: only then are expressions checked for one in a wrong place.
M.multisets = false

-- name -> { its elements' type, its maximum cardinality or false, its kind } or false
local collection_names = {}

---The type of the elements of the array or multiset type a declared type name names, its maximum
---cardinality if it has one (INTEGER ARRAY[3]; PostgreSQL's INT[3], INT[]), and which of the two
---it is, "ARRAY" or "MULTISET"; nil for another type.
---@param name string?
---@return string? of, integer? max, string? kind
function M.collection_type(name)
  if not name then
    return nil
  end
  local known = collection_names[name]
  if known == nil then
    known = false
    local of, max = name:match("^%s*(.-)%s*%[%s*(%d*)%s*%]%s*$")
    of = of or name
    local before = of:match("^(.-)%s+[aA][rR][rR][aA][yY]%s*$")
    if (before or max) and (before or of) ~= "" then
      known = { before or of, tonumber(max) or false, "ARRAY" }
    elseif not max then
      before = name:match("^%s*(.-)%s+[mM][uU][lL][tT][iI][sS][eE][tT]%s*$")
      known = before and before ~= "" and { before, false, "MULTISET" } or false
      M.multisets = M.multisets or known ~= false
    end
    collection_names[name] = known
  end
  if known then
    return known[1], known[2] or nil, known[3]
  end
  return nil
end

-- name -> its row type or false
local row_types = {}

---Whether a type name of a row, or a row value, was met since the start.
M.rows = false

---Whether a character set was named in a type, or by SET NAMES, since the start: only then have
---expressions one to look for (charset.of).
M.charsets = false

-- The name at i in a row type's name, quoted or not, and where it ends.
local function field_name(s, i)
  if sub(s, i, i) ~= '"' then
    local _, e, name = find(s, "^([^%s,()]+)%s", i)
    return name, e
  end
  local j = i + 1
  while true do
    local e = find(s, '"', j, true)
    if not e then
      return nil
    elseif sub(s, e + 1, e + 1) ~= '"' then
      return (sub(s, i + 1, e - 1):gsub('""', '"')), e + 1
    end
    j = e + 2
  end
end

local ref_types = {} -- by their names, false: a name of none

---Whether a type name of a reference was met since the start.
M.refs = false

---REF(t) [SCOPE s] as a type is written: t and s's parts quoted where they need to be.
---@param of string the type, as other declared types are
---@param scope string[]? { schema or false, name }
---@return string
function M.make_ref_type(of, scope)
  local catalog = require("flatql.catalog")
  local at, name = catalog.type_parts(of)
  local quote = catalog.quote_name
  local text = "REF(" .. (at and quote(at) .. "." or "") .. quote(name or of) .. ")"
  if scope then
    text = text .. " SCOPE " .. (scope[1] and quote(scope[1]) .. "." or "") .. quote(scope[2])
  end
  M.refs = true
  return text
end

---What the type REF(t) [SCOPE s] (the standard's S041; reference.lua) names: { of = t, scope? = {
---schema or false, name } }; nil for another type.
---@param name string?
---@return table?
function M.ref_type(name)
  if not name then
    return nil
  end
  local r = ref_types[name]
  if r == nil then
    r = false
    local open = find(name, "^%s*[rR][eE][fF]%s*%(") and find(name, "(", 1, true)
    if open then
      -- a[.b] at i, each quoted or not, and where it ends
      local function part(i)
        if sub(name, i, i) == '"' then
          return field_name(name, i)
        end
        local _, e, text = find(name, '^([^%s,()."]+)', i)
        return text, e and e + 1
      end
      local function dotted(i)
        local a, e = part(find(name, "%S", i) or #name + 1)
        if a and e and sub(name, e, e) == "." then
          local b, after = part(e + 1)
          return b and { a, b }, after
        end
        return a and { false, a }, e
      end
      ---@type table?, integer?
      local of, e = dotted(open + 1)
      local close = of and find(name, "^%s*%)", e) and find(name, ")", e, true)
      local rest = close and sub(name, close + 1)
      local at = rest and rest:match("^%s*[sS][cC][oO][pP][eE]%s+()")
      local scope, stop
      if at then
        scope, stop = dotted(close + at --[[@as integer]])
      end
      if of and rest and (scope and not find(name, "%S", stop) or not find(rest, "%S")) then
        r = { of = (of[1] and of[1] .. "." or "") .. of[2], scope = scope or nil }
        M.refs = true
      end
    end
    ref_types[name] = r
  end
  return r or nil
end

---The row type of these fields, known by its name from now on.
---@param names string[]
---@param types string[] the names of the fields' types, or their designators (overload.lua)
---@return table ty { n, name, names, types, pad = { [i] = whether it is CHAR(n) } }
function M.make_row_type(names, types)
  local quote, parts = require("flatql.catalog").quote_name, {}
  for i, name in ipairs(names) do
    parts[i] = quote(name) .. " " .. types[i]
  end
  local name = "ROW(" .. table.concat(parts, ", ") .. ")"
  local ty = row_types[name]
  if not ty then
    local pad = {}
    for i, t in ipairs(types) do
      pad[i] = M.padded(t) or nil
    end
    ty = { n = #names, name = name, names = names, types = types, pad = pad }
    row_types[name] = ty
    M.rows = true
  end
  return ty
end

local objects = 0

---A structured type's ty (structured.lua) known by a name made for it, its name.
---@param ty table
function M.object_type(ty)
  objects = objects + 1
  ty.name = ("=OBJECT %d"):format(objects)
  row_types[ty.name] = ty
  M.rows = true
end

---The row type a type's name names, ROW(x INTEGER, y VARCHAR(5)); nil for another type.
---@param name string?
---@return table? ty make_row_type's
function M.row_type(name)
  if not name then
    return nil
  end
  local ty = row_types[name]
  if ty == nil then
    ty = false
    local open = find(name, "^%s*[rR][oO][wW]%s*%(") and find(name, "(", 1, true)
    if open and find(name, "%)%s*$") then
      local names, types, i, good = {}, {}, open + 1, true
      local stop = #name:match("^(.*)%)%s*$")
      while good and i <= stop do
        i = find(name, "%S", i) --[[@as integer]]
        local field, e = field_name(name, i)
        local from, depth, quoted = (e or 0) + 1, 0, nil ---@type integer, integer, string?
        local j = from
        while field and j <= stop do
          local c = sub(name, j, j)
          if (c == '"' or c == "'") and (not quoted or quoted == c) then
            quoted = not quoted and c or nil -- (a name, or a URI in XML's modifiers)
          elseif not quoted and c == "(" then
            depth = depth + 1
          elseif not quoted and c == ")" then
            depth = depth - 1
          elseif not quoted and c == "," and depth == 0 then
            break
          end
          j = j + 1
        end
        local of = field and sub(name, from, j - 1):match("^%s*(.-)%s*$") or ""
        good = of ~= "" and depth == 0
        names[#names + 1], types[#types + 1] = field, of
        i = j + 1
      end
      ty = good and #names > 0 and M.make_row_type(names, types) or false
    end
    row_types[name] = ty
  end
  return ty or nil
end

---An error: a multiset where an order or a grouping of values is needed (9075-2 9.12 SR 3, 9.14 SR
---3).
---@param what string the clause or the operator
function M.no_multiset(what)
  require("flatql.error").raise("ERROR", "%s cannot be used with a multiset", what)
end

---That error for a column whose type is a multiset's, or an array's with multisets in it.
---@param col table { type, domain }
---@param what string
function M.groupable(col, what)
  local key = col.domain and col.domain.key or col.type
  if rows().orderings and not (col.domain and col.domain.ref) then
    require("flatql.ordering").check(key, what, true)
  end
  if M.xml and M.has_xml(col.domain and col.domain.base or col.type) then
    M.no_xml(what)
  end
  local name = M.multisets and (col.domain and col.domain.base or col.type) or nil ---@type string?
  while name do
    local of, _, kind = M.collection_type(name)
    if kind == "MULTISET" then
      M.no_multiset(what)
    end
    for _, t in ipairs(not of and (M.row_type(name) or {}).types or {}) do
      M.groupable({ type = t }, what)
    end
    name = of or nil
  end
end

---Whether a type is XML, or a collection or a row with XML in it.
---@param name string?
---@return boolean
function M.has_xml(name)
  local of = M.collection_type(name)
  while of do
    name, of = of, (M.collection_type(of))
  end
  for _, t in ipairs((M.row_type(name) or {}).types or {}) do
    if M.has_xml(t) then
      return true
    end
  end
  return M.affinity(name) == "XML"
end

---What messages call an array type (PostgreSQL's integer[]), with its maximum cardinality, or a
---multiset type (integer multiset).
---@param name string
---@return string
function M.collection_name(name)
  local of, max, kind = M.collection_type(name)
  if not of then
    return name
  end
  of = M.collection_type(of) and M.collection_name(of) or M.row_type(of) and of or of:lower()
  return of .. (kind == "MULTISET" and " multiset" or ("[%s]"):format(max or ""))
end

-- The binary string types (upper case) and the names errors give them; BINARY's length is
-- fixed (1 when it is not written), the others' a limit.
local BINARY = {
  ["BINARY"] = "binary",
  ["BINARY VARYING"] = "binary varying",
  ["VARBINARY"] = "binary varying",
  ["BINARY LARGE OBJECT"] = "blob",
  ["BLOB"] = "blob",
}

---The flatql type of a declared type name (design 7.7): BOOLEAN / BOOL, JSON, ANY and
---PostgreSQL's date/time types (DATE, TIME and TIMESTAMP [WITH TIME ZONE], TIMETZ, TIMESTAMPTZ,
---INTERVAL) by name, then SQLite's affinity rules (datatype3.html, 3.1): INT -> INTEGER;
---CHAR, CLOB, TEXT -> TEXT; BLOB, and the standard's BINARY and VARBINARY -> BLOB; REAL,
---FLOA, DOUB -> REAL; the standard's DECIMAL, DEC and NUMERIC -> DECIMAL, exact, and DECFLOAT;
---any other name (DATETIME, ...) -> NUMERIC; no type -> ANY (SQLite's BLOB affinity: no
---conversion). An array type -> ARRAY, a multiset type -> MULTISET (collection_type), a row type ->
---ROW (row_type).
---@param name string? the type name, with its parameters (VARCHAR(20))
---@return string
function M.affinity(name)
  local _, _, collection = M.collection_type(name)
  if collection then
    return collection
  end
  local row = M.row_type(name)
  if row then
    return row.object and "OBJECT" or "ROW"
  end
  local dtype = M.datetime_type(name)
  if dtype then
    return dtype
  end
  local u = (name or ""):upper():gsub("%s*%(.*$", "")
  if find(u, " SET ", 1, true) and name then -- (a character set's name says nothing)
    u = charset().split(name):upper():gsub("%s*%(.*$", "")
  end
  if u == "BOOLEAN" or u == "BOOL" then
    return "BOOLEAN"
  elseif u == "JSON" or u == "JSONB" then
    return "JSON"
  elseif u == "ANY" or u == "" then
    return "ANY"
  elseif u == "XML" then
    M.xml = true
    return "XML"
  elseif u == "DECIMAL" or u == "NUMERIC" or u == "DEC" then
    return "DECIMAL"
  elseif u == "DECFLOAT" then
    return "DECFLOAT"
  elseif find(u, "INT", 1, true) then
    return "INTEGER"
  elseif find(u, "CHAR", 1, true) or find(u, "CLOB", 1, true) or find(u, "TEXT", 1, true) then
    return "TEXT"
  elseif find(u, "BLOB", 1, true) or BINARY[u:gsub("%s+", " ")] then
    return "BLOB"
  elseif find(u, "REAL", 1, true) or find(u, "FLOA", 1, true) or find(u, "DOUB", 1, true) then
    return "REAL"
  end
  return "NUMERIC"
end

local fit_of -- below
local limit_of ---@type fun(name: string): (fun(v: any, cast: boolean?, loose: boolean?): any)|false

local function integral(x)
  return x == floor(x) and x <= MAXINT and x >= -MAXINT
end

-- A REAL as the decimal it is beside a DECFLOAT, the shortest that gives it back; an infinity
-- is an error.
local function shortest(x)
  if x ~= x or x == huge or x == -huge then
    return F.overflow()
  end
  return N.parse(N.shortest(x)) --[[@as flatql.Decimal]]
end
M.shortest = shortest

---A REAL as a decimal: the digits of its text, the fewest that give it back; nil for an
---infinity.
---@param x number
---@return flatql.Decimal?
function M.real_to_decimal(x)
  if x ~= x or x == huge or x == -huge then
    return nil
  end
  return N.parse((M.format_real(x):gsub("%.0$", ""):gsub("%.0e", "e")))
end

local precisions = {} -- name -> the precision of the DECFLOAT it names

-- DECFLOAT's precision, 34 when none is written.
local function precision_of(name)
  local p = precisions[name]
  if not p then
    local args = name:match("%((.*)%)")
    p = args and tonumber(args:match("^%s*(%d+)%s*$")) or not args and 34
    if not p or not F.precision(p) then
      require("flatql.error").raise("ERROR", "DECFLOAT precision must be 16 or 34")
    end
    precisions[name] = p
  end
  return p
end

-- A value as a DECFLOAT(p), or nil when it is no number: a REAL the number M.shortest is (lit:
-- as a file has it).
local function to_decfloat(v, p)
  local t = type(v)
  if t == "string" then
    return F.parse(v:match("^%s*(.-)%s*$"), p)
  elseif t == "number" then
    return F.from(v, p)
  elseif t == "boolean" then
    return F.from(v and 1 or 0, p)
  end
  local mt = getmetatable(v)
  if mt == REAL_MT then
    if v.lit then
      return F.parse(v.lit, p)
    end
    return F.from(shortest(v.n), p)
  elseif mt == DEC_MT or mt == DF_MT then
    return F.from(v, p)
  end
  return nil
end

---A DECFLOAT as a double; one beyond the doubles is an error.
---@param v flatql.Decfloat
---@return number
function M.to_double(v)
  local n = v.n
  if n == huge or n == -huge then
    require("flatql.error").raise("ERROR", '"%s" is out of range for type double precision', v.s)
  end
  return n
end

---A value converted, without loss, to a declared type (STRICT tables, stricttables.html;
---design 7.7 and 13.10 for BOOLEAN): the converted value, or nil when it cannot be.
---NULL converts to NULL (NOT NULL is checked elsewhere).
---A date/time type takes text it reads as one, a value of it, a date as a timestamp, a
---time or a timestamp with or without a zone as the other (datetime.coerce).
---@param v flatql.Value
---@param decl string an affinity (T.affinity)
---@return flatql.Value?
function M.coerce(v, decl)
  local t = type(v)
  if t == "table" and rawget(v, "stored") then -- CURRENT_TIME, CURRENT_TIMESTAMP
    if decl == "TEXT" then
      return v.stored
    end
    v = dt().plain(v)
  end
  if t == "table" and M.is_collection(v) then
    if decl == M.typeof(v):upper() then
      return v
    elseif decl == "MULTISET" then
      return v.given and v or nil -- (a Lua list: array.lua of_lua)
    elseif decl == "JSON" then
      return M.json(arrays().json_text(v))
    end
    return decl == "TEXT" and v.s or nil
  elseif t == "table" and getmetatable(v) == ROW_MT then
    if decl == "ROW" or decl == "OBJECT" then
      return v
    elseif decl == "JSON" then
      return M.json(rows().text(v, require("flatql.json").value_text))
    end
    return decl == "TEXT" and v.s or nil
  elseif v == NULL or decl == "ANY" then
    return v
  elseif decl == "XML" or t == "table" and getmetatable(v) == XML_MT then
    -- (a text is looked at when it is stored, limit_of, not when it is read from a file)
    if decl == "XML" then
      return t == "string" and require("flatql.xmlvalue").raw(v)
        or getmetatable(v) == XML_MT and v
        or M.is_json(v) and require("flatql.xmlvalue").of_json(M.json_tree(v)) -- (a sequence's)
        or nil
    end
    return decl == "TEXT" and v.s
      or decl == "JSON" and M.json(require("flatql.jsonvalue").quote(v.s))
      or nil
  elseif decl == "ARRAY" or decl == "MULTISET" or decl == "ROW" or decl == "OBJECT" then
    -- (its type's name says what of: array.lua and rowvalue.lua store)
    return (t == "string" or getmetatable(v) == JSON_MT) and v or nil
  end
  local kind = KINDS[decl]
  if kind then
    return dt().coerce(v, kind)
  end
  local real = t == "table" and getmetatable(v) == REAL_MT
  if t == "table" and getmetatable(v) == DEC_MT then
    if decl == "DECIMAL" then
      return v
    elseif decl == "INTEGER" then
      return N.integer(v)
    elseif decl == "REAL" then
      -- not by M.real: LuaJIT, compiling it from here, gives up at the caller's loop, and after
      -- some rows never compiles it again, nor what calls it
      return setmetatable({ n = v.n }, REAL_MT)
    elseif decl == "NUMERIC" then
      return N.integer(v) or M.real(v.n)
    elseif decl == "BOOLEAN" then
      v = N.integer(v) or 2
      t = "number"
    elseif decl == "JSON" then
      return M.json(v.s)
    end
  elseif t == "table" and getmetatable(v) == DF_MT then
    if decl == "JSON" then
      return M.json(v.s)
    elseif decl == "REAL" then
      return M.real(M.to_double(v))
    elseif decl ~= "TEXT" and decl ~= "DECFLOAT" then
      return M.coerce(F.decimal(v --[[@as flatql.Decfloat]]), decl)
    end
  end
  if decl == "DECIMAL" then
    if t == "number" then
      return N.from_integer(v)
    elseif t == "boolean" then
      return N.from_integer(v and 1 or 0)
    elseif real then
      return M.real_to_decimal(v.n)
    end
    return t == "string" and M.decimal(v) or nil
  elseif decl == "DECFLOAT" then
    return to_decfloat(v, 34)
  elseif decl == "INTEGER" then
    if t == "number" then
      return v
    elseif t == "boolean" then
      return v and 1 or 0
    elseif real then
      return integral(v.n) and v.n + 0 or nil
    elseif t == "string" then
      local r, full, _, nonint = M.atof(v)
      if not full then
        return nil
      end
      if not nonint then
        local ix, rc = M.atoi(v)
        if rc == 0 then
          return ix
        end
      end
      return integral(r) and r + 0 or nil
    end
    return nil
  elseif decl == "REAL" then
    if t == "number" then
      return M.real(v)
    elseif t == "boolean" then
      return M.real(v and 1 or 0)
    elseif real then
      return v
    elseif t == "string" then
      local r, full = M.atof(v)
      return full and M.real(r) or nil
    end
    return nil
  elseif decl == "NUMERIC" then
    -- SQLite's NUMERIC affinity (applyAffinity, vdbe.c; sqlite3VdbeIntegerAffinity,
    -- vdbemem.c): an integer when the value is one, else a REAL; text must be a number.
    if t == "number" then
      return v
    elseif t == "boolean" then
      return v and 1 or 0
    elseif real then
      return integral(v.n) and v.n + 0 or v
    elseif t == "string" then
      local r, full, _, nonint = M.atof(v)
      if not full then
        return nil
      end
      if not nonint then
        local ix, rc = M.atoi(v)
        if rc == 0 then
          return ix
        end
      end
      return integral(r) and r + 0 or M.real(r)
    end
    return nil
  elseif decl == "TEXT" then
    if t == "table" and getmetatable(v) == BLOB_MT then
      return nil -- (a JSON or date/time value becomes its text)
    end
    return M.totext(v)
  elseif decl == "JSON" then
    -- Design 13.11: JSON as it is, text that is JSON, numbers and booleans as JSON scalars.
    if t == "table" and getmetatable(v) == JSON_MT then
      return v
    elseif t == "table" and getmetatable(v) == DT_MT then
      return M.json('"' .. dt().json_text(v) .. '"') -- a JSON string, as PostgreSQL's to_json
    elseif t == "string" then
      return M.parse_json(v)
    elseif t == "number" then
      return M.json(M.format_integer(v))
    elseif t == "boolean" then
      return M.json(v and "true" or "false")
    elseif real and v.n == v.n and v.n ~= huge and v.n ~= -huge then
      return M.json(M.format_real(v.n))
    end
    return nil
  elseif decl == "BLOB" then
    return (t == "table" and getmetatable(v) == BLOB_MT) and v or nil
  elseif decl == "BOOLEAN" then
    if t == "boolean" then
      return v
    elseif t == "number" or real then
      local x = real and v.n or v
      if x == 1 then
        return true
      elseif x == 0 then
        return false
      end
      return nil
    elseif t == "string" then
      local l = v:lower()
      if l == "true" then
        return true
      elseif l == "false" then
        return false
      end
    end
    return nil
  end
  error("unknown declared type " .. tostring(decl), 2)
end

---Text (or a blob's bytes) as NUMERIC casts it (sqlite3VdbeMemNumerify, vdbemem.c:923):
---an integer when the text is one, or its numeric prefix is a REAL that is one; else a REAL
---(0 when no prefix is a number).
---@param s string
---@return flatql.Value
local function numerify(s)
  local r, _, _, nonint = M.atof(s)
  if not nonint then
    local ix, rc = M.atoi(s)
    if rc < 2 then
      return ix
    end
  end
  if integral(r) then
    return r + 0
  end
  return M.real(r)
end

-- The character types (upper case): of a fixed length (n is 1 when it is not written), and
-- those whose length is a limit. Other names with CHAR or TEXT in them are TEXT of any length.
local FIXED = {
  ["CHARACTER"] = true,
  ["CHAR"] = true,
  ["NATIONAL CHARACTER"] = true,
  ["NATIONAL CHAR"] = true,
  ["NCHAR"] = true,
}
local VARYING = {
  ["CHARACTER VARYING"] = true,
  ["CHAR VARYING"] = true,
  ["VARCHAR"] = true,
  ["NATIONAL CHARACTER VARYING"] = true,
  ["NATIONAL CHAR VARYING"] = true,
  ["NCHAR VARYING"] = true,
  ["NVARCHAR"] = true,
  ["CHARACTER LARGE OBJECT"] = true,
  ["CHAR LARGE OBJECT"] = true,
  ["NATIONAL CHARACTER LARGE OBJECT"] = true,
  ["NCHAR LARGE OBJECT"] = true,
  ["CLOB"] = true,
  ["NCLOB"] = true,
}
---Whether a type is a character type, of no character set said: not NCHAR and the like, which are
---Unicode's.
---@param name string
---@return boolean
function M.is_character(name)
  local plain, set = charset().split(name)
  local u = plain:upper():gsub("%s*%b()%s*$", ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
  return not set and not find(u, "^N") and (u == "TEXT" or (FIXED[u] or VARYING[u]) == true)
end

-- The letters after a large object's length: K is 1024, each next one 1024 times more.
local MULTIPLIERS = { K = 1, M = 2, G = 3, T = 4, P = 5 }
local SMALL = { SMALLINT = true, INT2 = true }

---What may stand after the number of a type's length: a large object's multiplier (K, M, G, T,
---P), then a character type's unit (CHARACTERS, OCTETS).
---@param list table[] a statement's tokens
---@param n integer the position after the number
---@param base string the type's name without its length
---@return integer the position after them
function M.length_end(list, n, base)
  local u = base:upper():gsub("%s+", " ")
  local function mark()
    local t = list[n]
    return t.type == "id" and not t.quoted and t.value:upper()
  end
  local large = find(u, "LARGE OBJECT$") or u == "BLOB" or u == "CLOB" or u == "NCLOB"
  if large and MULTIPLIERS[mark()] then
    n = n + 1
  end
  if (FIXED[u] or VARYING[u]) and (mark() == "CHARACTERS" or mark() == "OCTETS") then
    n = n + 1
  end
  return n
end

---The length in a type's parentheses, its multiplier applied.
---@param args string? what is between the parentheses, upper case
---@return integer? n nil when it is no length
---@return boolean? octets counted in octets (OCTETS), not characters
function M.length_of(args)
  local digits, rest = (args or ""):match("^%s*(%d+)%s*(.-)%s*$")
  if not digits then
    return nil
  end
  local letter, unit = rest:match("^([KMGTP]?)%s*(%a*)$")
  if not letter or unit ~= "" and unit ~= "CHARACTERS" and unit ~= "OCTETS" then
    return nil
  end
  local max = 9007199254740991 -- 2^53 - 1: no value is as long
  local n = tonumber(digits) --[[@as integer]]
  for _ = 1, MULTIPLIERS[letter] or 0 do
    n = n > max / 1024 and max or n * 1024
  end
  return n > max and max or n, unit == "OCTETS"
end

local CUT = { blob = true, json = true } -- the kinds besides text whose text a CAST cuts

-- What limit_of gives for a length in OCTETS that are not UTF-8's (charset.lua units); nil for
-- another type. A character is not split, nor is a space: CHAR(5 OCTETS) of UTF16 has 4.
local function octet_limit(name, units)
  local base, args = name:upper():match("^%s*([^%(]-)%s*%((.*)%)%s*$")
  local n, octets = M.length_of(args)
  if not n or not octets or n == 0 or not (FIXED[base] or VARYING[base]) then
    return nil
  end
  local fixed = FIXED[base]
  local what = ("%s(%d octets)"):format(fixed and "character" or "character varying", n)
  return function(v, cast, loose)
    local len = units.length(v)
    if len > n and not loose then
      local i = units.at(v, n + 1)
      if not cast and find(v, "[^ ]", i) then
        require("flatql.error").raise("MISMATCH", "value too long for type %s", what)
      end
      v = sub(v, 1, i - 1)
      len = units.length(v)
    end
    return fixed and len < n and v .. rep(" ", math.floor((n - len) / units.space)) or v
  end
end

local limits = {} -- name -> what limit_of gives

-- What a type's length or range does to a value of it (converted already, not NULL): a
-- function(v, cast, loose), or false when it has none. A character string of CHAR(n) is
-- padded with spaces to n characters (bytes, with OCTETS). A longer one loses the spaces
-- after its first n, and is an error when they are not all spaces; a CAST cuts it to n. A
-- binary string is treated so by BINARY(n), VARBINARY(n) and BLOB(n), with X'00' for the
-- space. An integer beyond SMALLINT's range and a JSON text longer than JSON(n) are errors.
-- A DECIMAL(p, s) is rounded to s digits after the point; more than p - s before it are an
-- error. loose: no error, and nothing cut (what a file holds).
function limit_of(name)
  local limit = limits[name] ---@type any
  if limit ~= nil then
    return limit
  end
  limit = false
  local E = require("flatql.error")
  local plain, set = charset().split(name)
  if set then
    local x = charset().named(set)
    local units = charset().units(x)
    ---@diagnostic disable-next-line: need-check-nil
    local own = units and octet_limit(plain, units) or limit_of(plain)
    limit = function(v, cast, loose)
      v = own and own(v, cast, loose) or v
      if not loose then
        charset().check(v, x)
      end
      return v
    end
    limits[name] = limit
    return limit
  end
  local base, args = name:upper():match("^%s*([^%(]-)%s*%((.*)%)%s*$")
  base = base or name:upper():match("^%s*(.-)%s*$")
  local n, octets = M.length_of(args)
  if FIXED[base] or VARYING[base] then
    local fixed = FIXED[base]
    n = n or fixed and not args and 1 or nil
    if n and n > 0 then
      local U8 = require("flatql.utf8util")
      local type_name = ("%s(%d%s)"):format(
        fixed and "character" or "character varying",
        n,
        octets and " octets" or ""
      )
      limit = function(v, cast, loose)
        local bytes = #v
        if bytes <= n and not fixed then
          return v
        end
        local len = octets and bytes or U8.length(v)
        if len <= n then
          return fixed and len < n and v .. rep(" ", n - len) or v
        elseif loose then
          return v
        end
        local i = 1 -- the byte after the first n characters, or after those n bytes hold
        if octets then
          i = U8.start_of(v, n + 1)
        else
          for _ = 1, n do
            i = U8.skip(v, i)
          end
        end
        if not cast and find(v, "[^ ]", i) then
          E.raise("MISMATCH", "value too long for type %s", type_name)
        end
        return sub(v, 1, i - 1) .. (octets and fixed and rep(" ", n + 1 - i) or "")
      end
    end
  elseif M.affinity(name) == "DECIMAL" and args then
    local p, s = args:match("^%s*([+-]?%d+)%s*$"), "0"
    if not p then
      p, s = args:match("^%s*([+-]?%d+)%s*,%s*([+-]?%d+)%s*$")
    end
    local precision, scale = tonumber(p), tonumber(s)
    if not precision then
      E.raise("ERROR", "invalid NUMERIC type modifier")
    elseif precision < 1 or precision > 1000 then
      E.raise("ERROR", "NUMERIC precision %s must be between 1 and 1000", p)
    elseif scale < -1000 or scale > 1000 then
      E.raise("ERROR", "NUMERIC scale %s must be between -1000 and 1000", s)
    end
    ---@cast scale integer
    local shown = scale < 0 and 0 or scale
    local top = precision <= 15 and scale >= 0 and 10 ^ precision or nil
    local whole = precision - scale -- the most digits before the point
    local least = whole < 0 and N.parse("1e" .. whole) or nil
    limit = function(v, _, loose)
      if getmetatable(v) ~= DEC_MT then
        return v -- an extension's type of this name, in its own storage
      elseif loose then
        return v.e < shown and N.round(v, shown) or v
      end
      local r = N.round(v, scale)
      local c = r.c
      local fits
      if top and c then
        fits = c < top and c > -top
      elseif least then
        fits = N.compare(N.abs(r), least) < 0
      else
        fits = N.whole_digits(r) <= whole
      end
      if not fits then
        E.raise("MISMATCH", "numeric field overflow")
      end
      return r
    end
  elseif BINARY[base] then
    local fixed = base == "BINARY"
    n = n or fixed and not args and 1 or nil
    if n and n > 0 then
      limit = function(v, cast, loose)
        local s = v.s
        local len = #s
        if len <= n then
          return fixed and len < n and M.blob(s .. rep("\0", n - len)) or v
        elseif loose then
          return v
        elseif not cast and find(s, "[^%z]", n + 1) then
          E.raise("MISMATCH", "value too long for type %s(%d)", BINARY[base], n)
        end
        return M.blob(sub(s, 1, n))
      end
    end
  elseif SMALL[base] then
    limit = function(v, _, loose)
      if (v > 32767 or v < -32768) and not loose then
        E.raise("MISMATCH", "smallint out of range")
      end
      return v
    end
  elseif base == "XML" then
    limit = require("flatql.xmlvalue").limit(args and args:match("^%a+"))
  elseif (base == "JSON" or base == "JSONB") and n then
    limit = function(v, _, loose)
      if not loose and require("flatql.utf8util").length(v.s) > n then
        E.raise("MISMATCH", "value too long for type json(%d)", n)
      end
      return v
    end
  end
  limits[name] = limit
  return limit
end

---An error when a declared type's length or precision is none it can have: a length of 0,
---FLOAT(0) or beyond a double's 53 bits, DECIMAL(0), DECFLOAT(20).
---@param name string
function M.check_parameters(name)
  local of, max = M.collection_type(name)
  if of then
    if max and (max < 1 or max > arrays().MAX) then
      require("flatql.error").raise(
        "ERROR",
        "maximum cardinality of type %s must be between 1 and %d",
        M.collection_name(name),
        arrays().MAX
      )
    end
    return M.check_parameters(of)
  end
  local row = M.row_type(name)
  if row then
    for _, t in ipairs(row.types) do
      M.check_parameters(t)
    end
    return
  end
  local plain, set = charset().split(name)
  if set then -- (what it names: usercharset.known)
    return M.check_parameters(plain)
  end
  local base, args = name:upper():match("^%s*([^%(]-)%s*%((.*)%)%s*$")
  if not base then
    return
  end
  local E = require("flatql.error")
  if FIXED[base] or VARYING[base] or BINARY[base] then
    if M.length_of(args) == 0 then
      E.raise("ERROR", "length for type %s must be at least 1", base:lower())
    end
  elseif base == "FLOAT" then
    local bits = tonumber(args)
    if bits and bits < 1 then
      E.raise("ERROR", "precision for type float must be at least 1 bit")
    elseif bits and bits > 53 then
      E.raise("ERROR", "precision for type float must be less than 54 bits")
    end
  elseif M.affinity(name) == "DECFLOAT" then
    precision_of(name)
  else
    limit_of(name)
  end
end

---Whether a type is CHAR(n), whose values compare without their trailing spaces.
---@param name string?
---@return boolean
function M.padded(name)
  local u = charset().split(name or ""):upper():gsub("%s*%(.*$", ""):match("^%s*(.-)$")
  return FIXED[u] == true
end

---The collation an index of a column records when it names none: the column's; BINARY for one of
---CHAR(n), whose own ("type:char") the catalog gives both when it reads them.
---@param col table
---@return string
function M.own_collation(col)
  return col.collation ~= "type:char" and (col.coll_name or col.collation) or "BINARY"
end

---Why a value a file holds is none of its column's type (PRAGMA integrity_check), or nil.
---@param v flatql.Value
---@param col table { type, domain }
---@return string?
function M.misfit(v, col)
  local name = col.domain and col.domain.base or col.type
  local limit = v ~= NULL and name and limit_of(name) ---@type function|false|nil
  if v ~= NULL and name and M.collection_type(name) then
    limit = function(x)
      return arrays().store(x, name)
    end
  elseif v ~= NULL and name and M.row_type(name) then
    limit = function(x)
      return rows().store(x, name)
    end
  end
  if limit then
    local ok, e = pcall(limit, v)
    if not ok then
      return e.message
    elseif getmetatable(v) == DEC_MT and N.compare(e, v) ~= 0 then
      return ("more than %d digits after the point"):format(e.e)
    elseif getmetatable(v) == BLOB_MT and #e.s ~= #v.s then
      return ("value of %d bytes, not %d, for type %s"):format(#v.s, #e.s, name:lower())
    end
  end
  return nil
end

local fits = {} -- name -> what fit_of gives

-- What a type's parameters do to a value: a function giving the value of the type (a text
-- read, a value of another kind converted), or false when it has none. TIME(p), TIMESTAMP(p)
-- and INTERVAL's fields and digits.
function fit_of(name)
  local fit = fits[name]
  if fit == nil and M.collection_type(name) then
    fit = function(v, loose)
      return arrays().store(v, name, loose)
    end
    fits[name] = fit
  elseif fit == nil and M.row_type(name) then
    fit = function(v, loose)
      return rows().store(v, name, loose)
    end
    fits[name] = fit
  elseif fit == nil then
    fit = false
    local kind = KINDS[M.affinity(name)]
    local range = kind == "interval" and dt().qualifier_of(name)
    local p = kind and dt().precision_of(name)
    if range then
      fit = function(v)
        if type(v) == "string" then
          return dt().parse_interval(v, range)
        end
        return dt().qualified(dt().cast(v, kind), range)
      end
    elseif p then
      fit = function(v)
        return dt().round(dt().cast(v, kind), p)
      end
    end
    fits[name] = fit
  end
  return fit
end

---A value as a column stores it: converted without loss to its declared type (M.coerce) and
---made to fit its parameters (fit_of), or nil. An error when it is too long or beyond the
---type's range (limit_of), unless loose: a value a file has, or is computed from one.
---@param v flatql.Value
---@param col table { type, affinity, domain }: a domain's type is its base's
---@param loose boolean?
---@return flatql.Value?
function M.store(v, col, loose)
  local name = col.domain and col.domain.base or col.type
  local fit = name and fit_of(name)
  if v == NULL then
    return v
  elseif col.affinity == "DECFLOAT" then
    return to_decfloat(v, name and precision_of(name) or 34)
  elseif not fit then
    local c = M.coerce(v, col.affinity)
    local limit = c ~= nil and name and limit_of(name)
    if limit then
      return limit(c, false, loose)
    end
    return c
  elseif type(v) == "string" then
    if col.affinity == "ARRAY" or col.affinity == "ROW" or col.affinity == "OBJECT" then
      return fit(v, loose)
    end
    local ok, x = pcall(fit, v) -- (an interval's text is read with its fields)
    return ok and x or nil
  end
  local c = M.coerce(v, col.affinity)
  return c ~= nil and fit(c, loose) or nil
end

-- A CAST's text that must be a number, all of it but spaces around it: its value; an error
-- names the type (PostgreSQL's words).
---@return number
local function number_text(s, type_name)
  local n, full = M.atof(s)
  if not full then
    require("flatql.error").raise("ERROR", 'invalid input syntax for type %s: "%s"', type_name, s)
  elseif (n == huge or n == -huge) and not find(s, "[iI]") then
    require("flatql.error").raise("ERROR", '"%s" is out of range for type %s', s, type_name)
  end
  return n
end

-- A CAST's number as an INTEGER, its fraction cut; s: the text it was, for the error.
local function to_integer(n, s)
  if n ~= n or n >= MAXINT + 1 or n <= -MAXINT - 1 then
    if s then
      s = s:match("^%s*(.-)%s*$")
      require("flatql.error").raise("ERROR", 'value "%s" is out of range for type integer', s)
    end
    require("flatql.error").raise("ERROR", "integer out of range")
  end
  return M.real_to_int(n)
end

-- A CAST but for the type's length or range.
local function cast(v, name, assign)
  if v == NULL then
    return NULL
  end
  local aff = M.affinity(name)
  local t = type(v)
  if aff == "ARRAY" or aff == "MULTISET" then
    return arrays().cast(v, name, assign)
  elseif aff == "ROW" or aff == "OBJECT" then
    return rows().cast(v, name, assign)
  elseif aff == "XML" then
    return require("flatql.xmlvalue").cast(v)
  elseif
    t == "table"
    and (M.is_collection(v) or getmetatable(v) == ROW_MT or getmetatable(v) == XML_MT)
    and aff ~= "TEXT"
    and aff ~= "JSON"
  then
    require("flatql.error").raise(
      "ERROR",
      "cannot cast type %s to %s",
      M.type_name(v),
      name:lower()
    )
  end
  local real = t == "table" and getmetatable(v) == REAL_MT
  local dec = t == "table" and getmetatable(v) == DEC_MT
  if t == "table" and getmetatable(v) == DF_MT then
    if aff == "REAL" then
      return M.real(M.to_double(v))
    elseif aff == "NUMERIC" or aff == "ANY" then
      return v
    elseif aff ~= "DECFLOAT" and aff ~= "TEXT" and aff ~= "BLOB" and aff ~= "JSON" then
      v, dec = F.decimal(v --[[@as flatql.Decfloat]]), true
    end
  end
  local kind = KINDS[aff]
  if kind then
    local fit = fit_of(name)
    return fit and fit(v) or dt().cast(v, kind)
  elseif t == "table" and getmetatable(v) == DT_MT and aff ~= "TEXT" and aff ~= "JSON" then
    -- PostgreSQL has no cast from a date/time type but to text (and to_json).
    local target = ({
      INTEGER = "integer",
      REAL = "double precision",
      BOOLEAN = "boolean",
      BLOB = "bytea",
      DECFLOAT = "decfloat",
    })[aff] or "numeric"
    require("flatql.error").raise("ERROR", "cannot cast type %s to %s", M.type_name(v), target)
  end
  if t == "table" and getmetatable(v) == JSON_MT and v.s == "null" and aff ~= "JSON" then
    if aff ~= "TEXT" and aff ~= "BLOB" then
      return NULL -- as PostgreSQL's
    end
  end
  if aff == "INTEGER" then
    if t == "number" then
      return v
    elseif t == "boolean" then
      return v and 1 or 0
    elseif real then
      return to_integer(v.n)
    elseif dec then
      return N.trunc(v, 0).c or to_integer(huge)
    end
    local s = t == "string" and v or v.s
    local ix, rc = M.atoi(s)
    if rc == 0 then
      return ix
    end
    return to_integer(number_text(s, "integer"), s)
  elseif aff == "REAL" then
    if t == "string" or t == "table" and not real and not dec then
      return M.real(number_text(t == "string" and v or v.s, "double precision"))
    end
    return M.real(M.realvalue(v))
  elseif aff == "DECIMAL" then
    if t ~= "string" and (t ~= "table" or real or dec) then
      return M.coerce(v, "DECIMAL")
        or require("flatql.error").raise("ERROR", "value overflows numeric format")
    end
    local s = t == "string" and v or v.s
    return M.decimal(s)
      or require("flatql.error").raise("ERROR", 'invalid input syntax for type numeric: "%s"', s)
  elseif aff == "DECFLOAT" then
    local p = precision_of(name) --[[@as integer]]
    return to_decfloat(v, p)
      or F.parse(v.s and v.s:match("^%s*(.-)%s*$") or "", p)
      or require("flatql.error").raise(
        "ERROR",
        'invalid input syntax for type decfloat: "%s"',
        type(v) == "string" and v or v.s
      )
  elseif aff == "NUMERIC" or aff == "ANY" then
    if t == "number" or real or dec then
      return v
    elseif t == "boolean" then
      return v and 1 or 0
    end
    local s = t == "string" and v or v.s
    number_text(s, "numeric")
    return numerify(s)
  elseif aff == "TEXT" then
    return M.totext(v)
  elseif aff == "BLOB" then
    if t == "table" and getmetatable(v) == BLOB_MT then
      return v
    end
    return M.blob(M.totext(v) --[[@as string]])
  elseif aff == "BOOLEAN" then
    -- Numbers: not 0; 'true' / 'false' in any case, spaces around them; text that is a
    -- number as the number (design 13.10).
    if t == "boolean" then
      return v
    end
    local s = t == "string" and v or (not real and not dec and t == "table" and v.s)
    if s then
      local l = s:lower():match("^%s*(.-)%s*$")
      if l == "true" then
        return true
      elseif l == "false" then
        return false
      end
      return number_text(s, "boolean") ~= 0
    end
    return M.truth(v) == true
  end
  -- JSON
  if t == "table" and getmetatable(v) == BLOB_MT then
    require("flatql.error").raise("MISMATCH", "cannot CAST a BLOB AS JSON")
  end
  local j = M.coerce(v, "JSON")
  if j == nil then
    require("flatql.error").raise("ERROR", "malformed JSON")
  end
  return j --[[@as flatql.Value]]
end

---A value converted by CAST (sqlite3VdbeMemCast, vdbemem.c:956), which, unlike a column's
---type, converts whatever it loses: the type name gives an affinity as a column's does
---(T.affinity), ANY being NUMERIC as in SQLite (build.c:1748). BOOLEAN and JSON are
---flatql's (design 13.10, 13.11); text that is no JSON raises an error.
---@param v flatql.Value
---@param name string the type name
---@param assign boolean? a string too long is an error, as a column's, not cut
---@return flatql.Value
function M.cast(v, name, assign)
  local r = cast(v, name, assign)
  local limit = r ~= NULL and limit_of(name)
  if limit then
    -- (only a string is cut, 9075-2 6.13: a number's or a date's text too long is an error)
    r = limit(r, not assign and (type(v) == "string" or CUT[M.typeof(v)]) or nil)
  end
  return r --[[@as flatql.Value]]
end

-- The API boundary -------------------------------------------------------------------

local tointeger = rawget(math, "tointeger") -- Lua 5.3+

---A value as the API gives it to Lua code (design 13.7): REAL and BLOB unboxed, INTEGER
---an integer number on Lua 5.3+.
---@param v flatql.Value
---@return any
function M.tolua(v)
  local t = type(v)
  if t == "number" then
    return tointeger and tointeger(v) or v
  elseif t == "table" then
    local mt = getmetatable(v)
    if mt == REAL_MT then
      return v.n
    elseif mt == ARRAY_MT or mt == MULTISET_MT then
      return arrays().tolua(v)
    elseif mt == ROW_MT then
      return rows().tolua(v)
    elseif
      mt == BLOB_MT
      or mt == JSON_MT
      or mt == DT_MT
      or mt == DEC_MT
      or mt == DF_MT
      or mt == XML_MT
    then
      return v.s -- JSON, a date/time, a decimal, a DECFLOAT: its text (design 13.7)
    end
  end
  return v
end

---A value given by Lua code (a bound parameter, design 13.7): numbers by math.type on 5.3+,
---else integral and in range -> INTEGER; REAL / BLOB boxes and NULL as they are. Raises
---for anything else.
---@param v any
---@return flatql.Value
function M.fromlua(v)
  local t = type(v)
  if t == "number" then
    if v ~= v then
      return NULL
    end
    local mtype = rawget(math, "type") -- Lua 5.3+
    if mtype then
      if mtype(v) == "integer" then
        if v > MAXINT or v < -MAXINT then
          require("flatql.error").raise(
            "RANGE",
            "integer %d is outside flatql's range (+-(2^53-1))",
            v
          )
        end
        return v
      end
      return M.real(v)
    end
    if integral(v) then
      return v
    end
    return M.real(v)
  elseif t == "string" or t == "boolean" or v == NULL then
    return v
  elseif t == "table" then
    local mt = getmetatable(v)
    if mt == BLOB_MT or mt == JSON_MT or mt == DT_MT or mt == ROW_MT or mt == XML_MT then
      return v
    elseif M.is_boxed(v) or M.is_collection(v) then
      return v
    end
    -- Any other table is JSON (design 13.7, 13.11), but a list with a value JSON has not (a BLOB,
    -- a decimal, an infinity), which is an array.
    local list = arrays().of_lua(v)
    if list then
      return list
    end
    local text, err = jsonvalue.from_lua(v, NULL)
    if not text then
      require("flatql.error").raise("MISUSE", "a table parameter is not JSON: %s", tostring(err))
    end
    return M.json(text --[[@as string]])
  end
  require("flatql.error").raise("MISUSE", "cannot bind a Lua %s", t)
  return NULL
end

return M
