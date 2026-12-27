-- Atomic values of XQuery and XML Schema (W3C XML Schema Part 2; XQuery 1.0 and XPath 2.0 Functions
-- and Operators, 17): { kind = "atomic", type = "integer", v = ... }, the type a name of xs:.
-- v by the primitive type:
--   string, anyURI, untypedAtomic   a string
--   boolean                         a boolean
--   decimal (integer is one)        decimal.lua's
--   double, float                   a number
--   dateTime, date, time, gYear ... { d = days since 1970-01-01, us = microseconds of the day,
--                                     tz = minutes east of UTC or nil }, local
--   duration                        { m = months, us = microseconds }
--   hexBinary, base64Binary         the bytes
--   QName                           { prefix or nil, local name, uri or nil }
local D = require("flatql.decimal")
local N = require("flatql.numeric")
local T = require("flatql.types")
local dt = require("flatql.datetime")

local M = {}

local floor, huge = math.floor, math.huge
local US_DAY, US_SEC = dt.US_DAY, dt.US_SEC

-- What each type is derived from.
local PARENT = {}
for line in
  ([[
anyAtomicType: untypedAtomic string boolean decimal double float dateTime date time gYear gYearMonth
anyAtomicType: gMonth gMonthDay gDay duration hexBinary base64Binary anyURI QName
string: normalizedString
normalizedString: token
token: language NMTOKEN Name
Name: NCName
NCName: ID IDREF ENTITY
decimal: integer
integer: nonPositiveInteger long nonNegativeInteger
nonPositiveInteger: negativeInteger
long: int
int: short
short: byte
nonNegativeInteger: unsignedLong positiveInteger
unsignedLong: unsignedInt
unsignedInt: unsignedShort
unsignedShort: unsignedByte
duration: dayTimeDuration yearMonthDuration
]]):gmatch("[^\n]+")
do
  local up, rest = line:match("^(%w+): (.*)$")
  for t in rest:gmatch("%w+") do
    PARENT[t] = up
  end
end
M.PARENT = PARENT

---Whether a type is another one or derived from it.
---@param t string?
---@param super string
---@return boolean
function M.is(t, super)
  while t do
    if t == super then
      return true
    end
    t = PARENT[t]
  end
  return super == "anyAtomicType"
end

-- The primitive type of each, untypedAtomic with them.
local PRIMITIVE = {}
for t in pairs(PARENT) do
  local p = t
  while PARENT[p] ~= "anyAtomicType" do
    p = PARENT[p]
  end
  PRIMITIVE[t] = p
end
M.PRIMITIVE = PRIMITIVE

local NUMERIC = { decimal = true, double = true, float = true }

---Whether a value is a number.
function M.is_number(a)
  return NUMERIC[PRIMITIVE[a.type]] == true
end

---@param t string
---@param v any
---@return table
local function new(t, v)
  return { kind = "atomic", type = t, v = v }
end
M.new = new

---@param n number a whole one
---@return table
function M.integer(n)
  return new("integer", D.new(("%.0f"):format(n)))
end

---A number's value as a Lua number.
function M.number(a)
  return type(a.v) == "number" and a.v or (tonumber(D.text(a.v)) or (0 / 0)) * 1.0
end

-- Text ------------------------------------------------------------------------------------

---A decimal's canonical text: 1.5, not 1.50.
local function decimal_text(v)
  local s = D.text(v)
  if s:find(".", 1, true) then
    s = s:gsub("0+$", ""):gsub("%.$", "")
  end
  return s == "-0" and "0" or s
end

-- The nearest number of single precision.
local function single(x)
  if x ~= x or x == huge or x == -huge or x == 0 then
    return x
  end
  local m, e
  if math.frexp then
    m, e = math.frexp(x)
  else -- (Lua 5.4 has none)
    e = floor(math.log(x < 0 and -x or x) / math.log(2)) + 1
    m = x / 2 ^ e
    if m >= 1 or m <= -1 then
      m, e = m / 2, e + 1
    elseif m < 0.5 and m > -0.5 then
      m, e = m * 2, e - 1
    end
  end
  local bits = e < -125 and 24 + (e + 125) or 24
  if bits < 0 then
    return 0
  end
  local scaled = m * 2 ^ bits
  local f = floor(scaled)
  local rest = scaled - f
  if rest > 0.5 or rest == 0.5 and f % 2 == 1 then
    f = f + 1
  end
  local y = f * 2 ^ (e - bits)
  return y >= 2 ^ 128 and huge or y <= -2 ^ 128 and -huge or y
end
M.single = single

local function shortest_single(x)
  for p = 1, 9 do
    local s = ("%." .. p .. "g"):format(x)
    if single(tonumber(s)) == x then
      return s
    end
  end
  return ("%.9g"):format(x)
end

-- F&O 17.1.2: a decimal's text from 0.000001 to 1000000, else 1.5E7.
local function double_text(x, float)
  if x ~= x then
    return "NaN"
  elseif x == huge or x == -huge then
    return x > 0 and "INF" or "-INF"
  elseif x == 0 then
    return 1 / x < 0 and "-0" or "0"
  end
  local s = float and shortest_single(x) or N.shortest(x)
  local a = tonumber(s) or x -- (a float's 0.000001 is less than the double)
  a = a < 0 and -a or a
  if a >= 1e-6 and a < 1e6 then
    return decimal_text(D.new(s))
  end
  local sign, mant, e = s:match("^(-?)([%d%.]+)[eE]?([+-]?%d*)$")
  local int, frac = mant:match("^(%d*)%.?(%d*)$")
  local digits = int .. frac
  local lead = #digits:match("^0*")
  local exp = #int + (tonumber(e) or 0) - lead - 1
  digits = digits:sub(lead + 1):gsub("0+$", "")
  return ("%s%s.%sE%d"):format(sign, digits:sub(1, 1), #digits > 1 and digits:sub(2) or "0", exp)
end

local function zone_text(tz)
  if not tz then
    return ""
  elseif tz == 0 then
    return "Z"
  end
  local a = tz < 0 and -tz or tz
  return ("%s%02d:%02d"):format(tz < 0 and "-" or "+", floor(a / 60), a % 60)
end

local function seconds_text(us)
  local s, f = floor(us / US_SEC), us % US_SEC
  return f == 0 and ("%d"):format(s) or ("%d.%06d"):format(s, f):gsub("0+$", ""), s
end

local function time_text(us)
  local s = floor(us / US_SEC)
  local text = (us % US_SEC == 0 and "" or (".%06d"):format(us % US_SEC):gsub("0+$", ""))
  return ("%02d:%02d:%02d%s"):format(floor(s / 3600), floor(s / 60) % 60, s % 60, text)
end

local function year_text(y)
  return y < 0 and ("-%04d"):format(-y) or ("%04d"):format(y)
end

local DATE_TEXT = {
  dateTime = function(y, m, d, v)
    return ("%s-%02d-%02dT%s"):format(year_text(y), m, d, time_text(v.us))
  end,
  date = function(y, m, d)
    return ("%s-%02d-%02d"):format(year_text(y), m, d)
  end,
  time = function(_, _, _, v)
    return time_text(v.us)
  end,
  gYear = year_text,
  gYearMonth = function(y, m)
    return ("%s-%02d"):format(year_text(y), m)
  end,
  gMonth = function(_, m)
    return ("--%02d"):format(m)
  end,
  gMonthDay = function(_, m, d)
    return ("--%02d-%02d"):format(m, d)
  end,
  gDay = function(_, _, d)
    return ("---%02d"):format(d)
  end,
}

local function duration_text(v, t)
  local neg = v.m < 0 or v.us < 0
  local m, us = neg and -v.m or v.m, neg and -v.us or v.us
  if m == 0 and us == 0 then
    return t == "yearMonthDuration" and "P0M" or "PT0S"
  end
  local out = { neg and "-P" or "P" }
  local function part(n, unit)
    if n ~= 0 then
      out[#out + 1] = ("%d"):format(n) .. unit
    end
  end
  part(floor(m / 12), "Y")
  part(m % 12, "M")
  part(floor(us / US_DAY), "D")
  local rest = us % US_DAY
  if rest ~= 0 then
    out[#out + 1] = "T"
    part(floor(rest / dt.US_HOUR), "H")
    part(floor(rest / dt.US_MIN) % 60, "M")
    rest = rest % dt.US_MIN
    if rest ~= 0 then
      out[#out + 1] = (seconds_text(rest)) .. "S"
    end
  end
  return table.concat(out)
end

---A value's text (xs:string of it).
---@param a table
---@return string
function M.text(a)
  local p, v = PRIMITIVE[a.type], a.v
  if type(v) == "string" then
    if p == "hexBinary" then
      return T.hex(v)
    elseif p == "base64Binary" then
      return require("flatql.storage.base64").encode(v)
    end
    return v
  elseif p == "boolean" then
    return v and "true" or "false"
  elseif p == "decimal" then
    return decimal_text(v)
  elseif p == "double" or p == "float" then
    return double_text(v, p == "float")
  elseif p == "duration" then
    return duration_text(v, a.type)
  elseif p == "QName" then
    return (v[1] and v[1] .. ":" or "") .. v[2]
  end
  local y, m, d = dt.civil(v.d)
  return DATE_TEXT[p](y, m, d, v) .. zone_text(v.tz)
end

-- Reading ---------------------------------------------------------------------------------

local function zone_of(s)
  if s == "" then
    return true, nil
  elseif s == "Z" then
    return true, 0
  end
  local sign, h, m = s:match("^([+-])(%d%d):(%d%d)$")
  h, m = tonumber(h), tonumber(m)
  if not h or m > 59 or h > 14 or h == 14 and m > 0 then
    return false
  end
  return true, (sign == "-" and -1 or 1) * (h * 60 + m)
end

local function year_of(s)
  local neg, digits = s:match("^(-?)(%d%d%d%d+)$")
  if not digits or #digits > 4 and digits:sub(1, 1) == "0" or #digits > 6 then
    return nil
  end
  return neg == "-" and -tonumber(digits) or tonumber(digits)
end

local function day_of(y, m, d)
  if not y or m < 1 or m > 12 or d < 1 or d > dt.days_in_month(y, m) then
    return nil
  end
  return dt.days(y, m, d)
end

-- hh:mm:ss[.fff] as microseconds; 24:00:00 is the end of the day.
local function time_of(s)
  local h, m, sec, frac = s:match("^(%d%d):(%d%d):(%d%d)(%.?%d*)$")
  if not h or frac == "." or frac ~= "" and frac:sub(1, 1) ~= "." then
    return nil
  end
  h, m, sec = tonumber(h), tonumber(m), tonumber(sec)
  local us = floor(tonumber("0" .. frac) * US_SEC + 0.5)
  if h > 24 or m > 59 or sec > 59 or h == 24 and (m > 0 or sec > 0 or us > 0) then
    return nil
  end
  return (h * 3600 + m * 60 + sec) * US_SEC + us
end

-- Each reads a text without spaces around it; nil when it is no value of the type.
local READ = {}

function READ.boolean(s)
  if s == "true" or s == "1" then
    return true
  elseif s == "false" or s == "0" then
    return false
  end
  return nil
end

function READ.decimal(s)
  if s:find("^[+-]?%d+%.?%d*$") or s:find("^[+-]?%.%d+$") then
    return D.new(s)
  end
  return nil
end

function READ.double(s)
  if s == "INF" or s == "+INF" then
    return huge
  elseif s == "-INF" then
    return -huge
  elseif s == "NaN" then
    return 0 / 0
  end
  local mant = s:match("^([^eE]+)[eE][+-]?%d+$") or s
  if not (mant:find("^[+-]?%d+%.?%d*$") or mant:find("^[+-]?%.%d+$")) then
    return nil
  end
  return tonumber(s:find("[.eE]") and s or s .. ".0") -- (Lua 5.4's whole numbers have no -0)
end

function READ.float(s)
  local x = READ.double(s)
  return x and single(x)
end

-- What each date type's text is: a pattern before the zone, and the fields of it.
local function dated(pattern, fields)
  return function(s)
    local head, zone = s:match("^(.-)(Z?)$")
    local h2, z2 = head:match("^(.-)([+-]%d%d:%d%d)$")
    if zone == "" and h2 and (h2:find(pattern)) then
      head, zone = h2, z2
    end
    local ok, tz = zone_of(zone)
    if not ok then
      return nil
    end
    local a, b, c, d = head:match(pattern)
    if not a then
      return nil
    end
    local day, us = fields(a, b, c, d)
    if not day or not us then
      return nil
    end
    return { d = day + floor(us / US_DAY), us = us % US_DAY, tz = tz }
  end
end

READ.dateTime = dated("^(-?%d%d%d%d+)-(%d%d)-(%d%d)T([%d:%.]+)$", function(y, m, d, t)
  return day_of(year_of(y), tonumber(m), tonumber(d)), time_of(t)
end)
READ.date = dated("^(-?%d%d%d%d+)-(%d%d)-(%d%d)$", function(y, m, d)
  return day_of(year_of(y), tonumber(m), tonumber(d)), 0
end)
local time_only = dated("^([%d:%.]+)$", function(t)
  return 0, time_of(t)
end)
function READ.time(s)
  local v = time_only(s)
  if v then
    v.d = 0 -- (24:00:00 is 00:00:00)
  end
  return v
end
READ.gYear = dated("^(-?%d%d%d%d+)$", function(y)
  return day_of(year_of(y), 1, 1), 0
end)
READ.gYearMonth = dated("^(-?%d%d%d%d+)-(%d%d)$", function(y, m)
  return day_of(year_of(y), tonumber(m), 1), 0
end)
READ.gMonth = dated("^%-%-(%d%d)$", function(m)
  return day_of(1972, tonumber(m), 1), 0
end)
READ.gMonthDay = dated("^%-%-(%d%d)-(%d%d)$", function(m, d)
  return day_of(1972, tonumber(m), tonumber(d)), 0
end)
READ.gDay = dated("^%-%-%-(%d%d)$", function(d)
  return day_of(1972, 1, tonumber(d)), 0
end)

function READ.duration(s)
  local neg, date, time = s:match("^(-?)P([%dYMD]*)(.*)$")
  if not neg or date == "" and time == "" then
    return nil
  end
  local y, mo, d
  y, date = (date:match("^(%d+)Y")), date:gsub("^%d+Y", "")
  mo, date = (date:match("^(%d+)M")), date:gsub("^%d+M", "")
  d, date = (date:match("^(%d+)D")), date:gsub("^%d+D", "")
  local h, mi, sec
  if time ~= "" then
    time = time:match("^T(.+)$")
    if not time then
      return nil
    end
    h, time = (time:match("^(%d+)H")), time:gsub("^%d+H", "")
    mi, time = (time:match("^(%d+)M")), time:gsub("^%d+M", "")
    sec = time:match("^(%d+%.?%d*)S$") or time:match("^(%.%d+)S$")
    if sec and sec:sub(-1) == "." or not sec and time ~= "" then
      return nil
    end
  end
  if date ~= "" then
    return nil
  end
  local m = (tonumber(y) or 0) * 12 + (tonumber(mo) or 0)
  local whole = (tonumber(d) or 0) * 86400 + (tonumber(h) or 0) * 3600 + (tonumber(mi) or 0) * 60
  local us = whole * US_SEC + floor((tonumber(sec) or 0) * US_SEC + 0.5)
  if m > T.MAXINT or us > T.MAXINT then
    return nil
  end
  local sign = neg == "-" and -1 or 1
  return { m = m == 0 and 0 or sign * m, us = us == 0 and 0 or sign * us }
end

function READ.hexBinary(s)
  if #s % 2 == 1 or s:find("%X") then
    return nil
  end
  return (s:gsub("%x%x", function(x)
    return string.char(tonumber(x, 16))
  end))
end

function READ.base64Binary(s)
  return require("flatql.storage.base64").decode((s:gsub(" ", "")))
end

function READ.anyURI(s)
  return s
end

-- What a derived type adds: a test of its value or text.
local function between(lo, hi)
  lo, hi = lo and D.new(lo), hi and D.new(hi)
  return function(v)
    return not (lo and D.compare(v, lo) < 0 or hi and D.compare(v, hi) > 0)
  end
end
local names = require("flatql.xmlparse")

local function nmtoken(s)
  return names.ncname("_" .. (s:gsub(":", "_")))
end

local TESTS = {
  nonPositiveInteger = between(nil, "0"),
  negativeInteger = between(nil, "-1"),
  nonNegativeInteger = between("0"),
  positiveInteger = between("1"),
  long = between("-9223372036854775808", "9223372036854775807"),
  int = between("-2147483648", "2147483647"),
  short = between("-32768", "32767"),
  byte = between("-128", "127"),
  unsignedLong = between("0", "18446744073709551615"),
  unsignedInt = between("0", "4294967295"),
  unsignedShort = between("0", "65535"),
  unsignedByte = between("0", "255"),
  language = function(s)
    local head, rest = s:match("^(%a+)(.*)$")
    if not head or #head > 8 then
      return false
    end
    for part in rest:gmatch("[^-]+") do
      if #part > 8 or part:find("%W") then
        return false
      end
    end
    return rest == "" or rest:find("^%-") ~= nil and not rest:find("%-%-") and rest:sub(-1) ~= "-"
  end,
  NMTOKEN = nmtoken,
  Name = function(s)
    return nmtoken(s) and (s:sub(1, 1) == ":" or names.ncname((s:gsub(":", "_"))))
  end,
  NCName = names.ncname,
  dayTimeDuration = function(v)
    return v.m == 0
  end,
  yearMonthDuration = function(v)
    return v.us == 0
  end,
}

local function collapsed(s)
  return (s:gsub("[ \t\r\n]+", " "):gsub("^ ", ""):gsub(" $", ""))
end
M.collapsed = collapsed

---A text as the value of a type (its lexical form, spaces around it aside); nil when it is none.
---@param s string
---@param t string
---@return table?
function M.read(s, t)
  local p = PRIMITIVE[t]
  local v
  if t == "string" or t == "untypedAtomic" then
    return new(t, s)
  elseif t == "normalizedString" then
    return new(t, (s:gsub("[\t\r\n]", " ")))
  end
  s = collapsed(s)
  if p == "string" then
    v = s
  elseif p == "decimal" and t ~= "decimal" then
    v = s:find("^[+-]?%d+$") and D.new(s) or nil
  elseif
    t == "yearMonthDuration" and s:find("[DT]")
    or t == "dayTimeDuration" and s:find("^-?P[^T]*[YM]")
  then
    v = nil
  elseif READ[p] then
    v = READ[p](s)
  end
  if v == nil then
    return nil
  end
  -- what it is derived from holds too
  local up = t ---@type string?
  while up do
    if TESTS[up] and not TESTS[up](v) then
      return nil
    end
    up = PARENT[up]
  end
  return new(t, v)
end

-- Casting ---------------------------------------------------------------------------------

local TIMES = { dateTime = true, date = true, time = true }

---A value cast to a type (F&O 17): nil and why when it cannot be, "type" (never) or "value".
---@param a table
---@param t string
---@return table?, string?
function M.cast(a, t)
  local from, to = PRIMITIVE[a.type], PRIMITIVE[t]
  if a.type == t then
    return a
  elseif from == "string" or from == "untypedAtomic" then
    local x = to ~= "QName" and M.read(a.v, t)
    return x or nil, to == "QName" and "type" or "value"
  elseif to == "string" or to == "untypedAtomic" then
    return M.read(M.text(a), t), "value"
  end
  local v = a.v
  if from == to then
    if to == "duration" then
      return new(
        t,
        t == "yearMonthDuration" and { m = v.m, us = 0 }
          or t == "dayTimeDuration" and { m = 0, us = v.us }
          or v
      )
    elseif to == "decimal" and M.is(t, "integer") then
      v = v.neg and D.ceil(v) or D.floor(v)
    end
  elseif NUMERIC[from] and NUMERIC[to] then
    local x = M.number(a)
    if to == "decimal" then
      if x ~= x or x == huge or x == -huge then
        return nil, "value"
      end
      v = D.new(N.shortest(x)) --[[@as table]]
      if M.is(t, "integer") then
        v = v.neg and D.ceil(v) or D.floor(v)
      end
    else
      v = to == "float" and single(x) or x
    end
  elseif to == "boolean" and NUMERIC[from] then
    local x = M.number(a)
    v = x == x and x ~= 0
  elseif from == "boolean" and NUMERIC[to] then
    v = to == "decimal" and D.new(v and "1" or "0") or (v and 1 or 0) * 1.0
  elseif
    from == "hexBinary" and to == "base64Binary" or from == "base64Binary" and to == "hexBinary"
  then
    v = a.v
  elseif from == "anyURI" or to == "anyURI" then
    return nil, "type"
  elseif (from == "dateTime" or from == "date") and to ~= "duration" and DATE_TEXT[to] then
    if to == "time" and from == "date" then
      return nil, "type"
    end
    local y, m, d = dt.civil(v.d)
    local day, us = v.d, 0
    if to == "dateTime" then
      us = v.us
    elseif to == "time" then
      day, us = 0, v.us
    elseif to == "gYear" then
      day = dt.days(y, 1, 1)
    elseif to == "gYearMonth" then
      day = dt.days(y, m, 1)
    elseif to == "gMonth" then
      day = dt.days(1972, m, 1)
    elseif to == "gMonthDay" then
      day = dt.days(1972, m, d)
    elseif to == "gDay" then
      day = dt.days(1972, 1, d)
    end
    v = { d = day, us = us, tz = v.tz }
  else
    return nil, "type"
  end
  local up = t ---@type string?
  while up do
    if TESTS[up] and not TESTS[up](v) then
      return nil, "value"
    end
    up = PARENT[up]
  end
  return new(t, v)
end

-- Comparison ------------------------------------------------------------------------------

-- The point in time of a date, a time or a dateTime, one without a zone in the session's.
local function instant(v)
  local east = v.tz and v.tz * 60 or T.east or 0
  local us = v.us - east * US_SEC
  return v.d + floor(us / US_DAY), us % US_DAY
end
M.instant = instant

local function order(a, b)
  return a < b and -1 or a > b and 1 or 0
end

---How two values compare: -1, 0, 1; nil when neither is less, equal nor greater (NaN); false when
---their types cannot be compared. equality: only that is asked (durations, binary, QName).
---@param a table
---@param b table
---@param equality boolean?
---@return integer|false|nil
function M.compare(a, b, equality)
  local p, q, v, w = PRIMITIVE[a.type], PRIMITIVE[b.type], a.v, b.v
  if NUMERIC[p] and NUMERIC[q] then
    if p == "decimal" and q == "decimal" then
      return D.compare(v, w)
    end
    v, w = M.number(a), M.number(b)
    if p ~= "double" and q ~= "double" then
      v, w = single(v), single(w)
    end
    return v == w and 0 or v < w and -1 or v > w and 1 or nil
  end
  local s, u = p == "untypedAtomic" or p == "anyURI", q == "untypedAtomic" or q == "anyURI"
  if (s or p == "string") and (u or q == "string") then
    return order(v, w)
  elseif p ~= q then
    return false
  elseif p == "boolean" then
    return v == w and 0 or v and 1 or -1
  elseif DATE_TEXT[p] then
    if not TIMES[p] and not equality then
      return false
    end
    local d1, u1 = instant(v)
    local d2, u2 = instant(w)
    return d1 ~= d2 and order(d1, d2) or order(u1, u2)
  elseif p == "duration" then
    if v.m == w.m and v.us == w.us then
      return 0
    elseif equality then
      return 1
    elseif a.type ~= b.type or a.type == "duration" then
      return false
    end
    return a.type == "yearMonthDuration" and order(v.m, w.m) or order(v.us, w.us)
  elseif p == "QName" then
    return equality and (v[2] == w[2] and (v[3] or "") == (w[3] or "") and 0 or 1) or false
  end
  return equality and (v == w and 0 or 1) or false -- (binary)
end

-- SQL's values ----------------------------------------------------------------------------

---An SQL value as an atomic one (9075-14 6.6, 9.8); nil when its type has none.
---@param v any not NULL, not XML
---@param hex boolean? binary strings are xs:hexBinary
---@return table?
function M.of_sql(v, hex)
  local t = T.typeof(v)
  if t == "text" then
    return new("string", v)
  elseif t == "integer" then
    return M.integer(v)
  elseif t == "boolean" then
    return new("boolean", v)
  elseif t == "real" then
    return new("double", v.n)
  elseif t == "decimal" then
    return new("decimal", D.new(v.s))
  elseif t == "decfloat" then
    local x = tonumber(v.s)
    if x == nil or x ~= x or x == huge and v.s:find("%a%a") then
      return new("double", READ.double(v.s:gsub("inity", ""):gsub("Inf", "INF")) or (0 / 0))
    end
    return new("decimal", D.new(v.s))
  elseif t == "blob" then
    return new(hex and "hexBinary" or "base64Binary", v.s)
  elseif t == "json" then
    return new("string", v.s)
  elseif t == "interval" then
    if v.m ~= 0 and v.d == 0 and v.us == 0 then
      return new("yearMonthDuration", { m = v.m, us = 0 })
    end
    local value = { m = v.m, us = v.d * US_DAY + v.us }
    return new(v.m == 0 and "dayTimeDuration" or "duration", value)
  elseif T.is_datetime(v) then
    local s = require("flatql.xmlmap").text(v) -- (an infinite one is an error)
    local kind = t == "date" and "date" or t:find("^timestamp") and "dateTime" or "time"
    return M.read(s, kind)
  end
  return nil
end

return M
