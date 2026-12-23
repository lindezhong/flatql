-- Dates and times as values (PostgreSQL's date.c, timestamp.c, datetime.c, with no time
-- zone database): DATE, TIME, TIMETZ, TIMESTAMP, TIMESTAMPTZ and INTERVAL. A value is a table of
-- T.DATETIME_MT with its kind (k), its text as PostgreSQL gives it (s: DateStyle ISO,
-- IntervalStyle postgres; a timestamptz's in the session's time zone, T.east seconds east of
-- UTC, made when it is asked for) and its exact fields:
--   date          d (days since 1970-01-01, proleptic Gregorian; +-math.huge: infinity)
--   time          us (microseconds of the day, 0 to 86400000000)
--   timetz        us (as a time's, its local time) and zone (its seconds east of UTC)
--   timestamp     d, us (the day and the microseconds of it)
--   timestamptz   d, us, in UTC
--   interval      m (months), d (days), us (microseconds), each of its own sign
-- Every field is an integer within +-(2^53-1), so arithmetic on them is exact; an interval's
-- microseconds are limited to that (some 285 years, where PostgreSQL's go to 292 thousand).
local E = require("flatql.error")
local T = require("flatql.types")

local M = {}

local floor, huge, format = math.floor, math.huge, string.format
local DT_MT = T.DATETIME_MT

local US_SEC = 1000000
local US_MIN = 60 * US_SEC
local US_HOUR = 60 * US_MIN
local US_DAY = 24 * US_HOUR
M.US_DAY, M.US_HOUR, M.US_MIN, M.US_SEC = US_DAY, US_HOUR, US_MIN, US_SEC

-- Calendar ------------------------------------------------------------------------------

---Days since 1970-01-01 of a proleptic Gregorian date (year 0 is 1 BC): H. Hinnant's
---days_from_civil, in integers.
function M.days(y, m, d)
  if m <= 2 then
    y = y - 1
  end
  local era = floor(y / 400)
  local yoe = y - era * 400
  local doy = floor((153 * (m > 2 and m - 3 or m + 9) + 2) / 5) + d - 1
  local doe = yoe * 365 + floor(yoe / 4) - floor(yoe / 100) + doy
  return era * 146097 + doe - 719468
end

---The year, month and day of a day number (civil_from_days).
function M.civil(z)
  z = z + 719468
  local era = floor(z / 146097)
  local doe = z - era * 146097
  local yoe = floor((doe - floor(doe / 1460) + floor(doe / 36524) - floor(doe / 146096)) / 365)
  local y = yoe + era * 400
  local doy = doe - (365 * yoe + floor(yoe / 4) - floor(yoe / 100))
  local mp = floor((5 * doy + 2) / 153)
  local d = doy - floor((153 * mp + 2) / 5) + 1
  local m = mp < 10 and mp + 3 or mp - 9
  return m <= 2 and y + 1 or y, m, d
end

local function leap(y)
  return y % 4 == 0 and (y % 100 ~= 0 or y % 400 == 0)
end

local MDAYS = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
function M.days_in_month(y, m)
  return (m == 2 and leap(y)) and 29 or MDAYS[m]
end

-- PostgreSQL's ranges (datatype-datetime.html): from 4714-11-24 BC (Julian day 0) to
-- 5874897-12-31 for a date, 294276-12-31 for a timestamp.
local DAY_MIN = M.days(-4713, 11, 24)
local DATE_MAX = M.days(5874897, 12, 31)
local TS_MAX = M.days(294276, 12, 31)
M.DAY_MIN, M.DATE_MAX, M.TS_MAX = DAY_MIN, DATE_MAX, TS_MAX

-- Text ----------------------------------------------------------------------------------

local function pad(n, w)
  return format("%0" .. w .. "d", n)
end

-- Seconds with their fraction, its trailing zeros dropped (datetime.c AppendSeconds).
local function seconds(sec, frac)
  local s = pad(sec, 2)
  if frac ~= 0 then
    s = s .. ("." .. pad(frac, 6)):gsub("0+$", "")
  end
  return s
end

local function time_text(us)
  local h = floor(us / US_HOUR)
  us = us - h * US_HOUR
  local mi = floor(us / US_MIN)
  us = us - mi * US_MIN
  local sec = floor(us / US_SEC)
  return pad(h, 2) .. ":" .. pad(mi, 2) .. ":" .. seconds(sec, us - sec * US_SEC)
end

-- A day's text and whether it is BC (EncodeDateOnly: the year of a BC date counted from 1).
local function day_text(d)
  local y, m, dd = M.civil(d)
  local bc = y <= 0
  return pad(bc and 1 - y or y, 4) .. "-" .. pad(m, 2) .. "-" .. pad(dd, 2), bc
end

local function infinite(d)
  return d == huge and "infinity" or "-infinity"
end

-- An offset east of UTC in seconds as text: +02, -03:30, +05:30:15 (EncodeTimezone); long: with
-- its minutes always.
local function offset_text(east, long)
  local a = east < 0 and -east or east
  local h, mi, s = floor(a / 3600), floor(a / 60) % 60, a % 60
  local text = (east < 0 and "-" or "+") .. pad(h, 2)
  if long or mi ~= 0 or s ~= 0 then
    text = text .. ":" .. pad(mi, 2)
  end
  return s ~= 0 and text .. ":" .. pad(s, 2) or text
end
M.offset_text = offset_text

-- The day and the microseconds of it at an offset east of a timestamptz's UTC.
local function at_east(d, us, east)
  if east == 0 or d == huge or d == -huge then
    return d, us
  end
  us = us + east * US_SEC
  local carry = floor(us / US_DAY)
  return d + carry, us - carry * US_DAY
end

-- The text of a value: PostgreSQL's (ISO), or xsd: what its JSON gives (T between the date
-- and the time, an offset +00:00), as files hold it; a timestamptz's at an offset (nil: UTC).
local function text_of(v, xsd, east)
  local k = v.k
  if k == "time" then
    return time_text(v.us)
  elseif k == "timetz" then
    return time_text(v.us) .. offset_text(v.zone, xsd)
  elseif k == "interval" then
    return M.interval_text(v.m, v.d, v.us)
  elseif v.d == huge or v.d == -huge then
    return infinite(v.d)
  end
  east = k == "timestamptz" and east or 0
  local day, us = at_east(v.d, v.us, east)
  local date, bc = day_text(day)
  local s = date
  if k ~= "date" then
    s = s .. (xsd and "T" or " ") .. time_text(us)
    if k == "timestamptz" then
      s = s .. offset_text(east, xsd)
    end
  end
  return bc and (s .. " BC") or s
end

local function trunc(x)
  return x < 0 and -floor(-x) or floor(x)
end

-- An interval's text, IntervalStyle postgres (datetime.c EncodeInterval,
-- AddPostgresIntPart): its years, months, days, then [-]hh:mm:ss when they are not 0 or all
-- is; a field after a negative one gets a + when positive.
function M.interval_text(months, days, us)
  local year = trunc(months / 12)
  local mon = months - year * 12
  local parts, is_zero, is_before = {}, true, false
  local function part(value, unit)
    if value == 0 then
      return
    end
    parts[#parts + 1] = format(
      "%s%s%d %s%s",
      is_zero and "" or " ",
      (is_before and value > 0) and "+" or "",
      value,
      unit,
      value ~= 1 and "s" or ""
    )
    is_before, is_zero = value < 0, false
  end
  part(year, "year")
  part(mon, "mon")
  part(days, "day")
  if is_zero or us ~= 0 then
    local a = us < 0 and -us or us
    local h = floor(a / US_HOUR)
    a = a - h * US_HOUR
    local mi = floor(a / US_MIN)
    a = a - mi * US_MIN
    local sec = floor(a / US_SEC)
    parts[#parts + 1] = (is_zero and "" or " ")
      .. (us < 0 and "-" or (is_before and "+" or ""))
      .. pad(h, 2)
      .. ":"
      .. pad(mi, 2)
      .. ":"
      .. seconds(sec, a - sec * US_SEC)
  end
  return table.concat(parts)
end

---The text a file holds for a value (PostgreSQL's JSON of it, USE_XSD_DATES).
function M.xsd(v)
  return text_of(v, true)
end

-- Values --------------------------------------------------------------------------------

local function make(v)
  if v.k ~= "timestamptz" then
    v.s = text_of(v, false)
  end
  return setmetatable(v, DT_MT)
end

---The text of a timestamptz in the session's zone (its s); that in UTC is kept (utc).
function M.zoned_text(v)
  if T.east ~= 0 then
    return text_of(v, false, T.east)
  end
  local s = rawget(v, "utc")
  if not s then
    s = text_of(v, false)
    v.utc = s
  end
  return s
end

---A value whose text no longer depends on the session's zone: what a statement gives.
function M.shown(v)
  local c = {}
  for k, x in pairs(v) do
    c[k] = x
  end
  c.s = v.s
  return setmetatable(c, DT_MT)
end

---The text a value has in JSON (PostgreSQL's to_json): a timestamptz's in the session's zone, a
---timetz's its own text.
function M.json_text(v)
  if v.k == "timetz" then
    return v.s
  end
  return text_of(v, true, T.east)
end

function M.date(d)
  if d ~= huge and d ~= -huge and (d < DAY_MIN or d > DATE_MAX) then
    E.raise("ERROR", "date out of range")
  end
  return make({ k = "date", d = d })
end

function M.time(us)
  return make({ k = "time", us = us })
end

-- A timestamp's day and microseconds made canonical (us within the day), in range.
local function stamp(k, d, us)
  if d ~= huge and d ~= -huge then
    local carry = floor(us / US_DAY)
    d, us = d + carry, us - carry * US_DAY
    if d < DAY_MIN or d > TS_MAX then
      E.raise("ERROR", "timestamp out of range")
    end
  else
    us = 0
  end
  return make({ k = k, d = d, us = us })
end

function M.timestamp(d, us)
  return stamp("timestamp", d, us)
end

function M.timestamptz(d, us)
  return stamp("timestamptz", d, us)
end

---A time of day (microseconds) at an offset (seconds east of UTC).
function M.timetz(us, zone)
  return make({ k = "timetz", us = us, zone = zone })
end

-- A timetz's microseconds since midnight in UTC, those before it negative.
local function utc_us(v)
  return v.us - v.zone * US_SEC
end

---The fractional seconds precision of a TIME(p), TIMESTAMP(p) or TIMESTAMPTZ(p) type's
---name (above 6: 6, as PostgreSQL warns), or nil.
---@param name string?
---@return integer?
function M.precision_of(name)
  if not name then
    return nil
  end
  local w, p = name:upper():match("^%s*(TIME%a*)%s*%(%s*(%d+)%s*%)")
  if w ~= "TIME" and w ~= "TIMETZ" and w ~= "TIMESTAMP" and w ~= "TIMESTAMPTZ" then
    return nil
  end
  local n = tonumber(p) --[[@as integer]]
  return n > 6 and 6 or n
end

local qualifiers = {} -- name -> its qualifier or false (CAST asks for each row)

---What an INTERVAL type's name says of its values: { from, to } (its fields, in lower case;
---to nil for one), p (the digits of its seconds: INTERVAL(2), DAY TO SECOND(3)) and lead (the
---most digits of its first field: DAY(3), SECOND(3, 2)); nil for INTERVAL alone, or another
---type.
---@param name string
---@return table?
function M.qualifier_of(name)
  local q = qualifiers[name]
  if q == nil then
    q = false
    local rest = name:lower():match("^%s*interval%s*(%A?.*)$")
    if rest and rest ~= "" then
      local lead, frac = rest:match("^second%s*%(%s*(%d+)%s*,%s*(%d+)")
      local p = tonumber(frac or rest:match("^%((%s*%d+)") or rest:match("second%s*%(%s*(%d+)"))
      if not lead and not rest:find("^second") then
        lead = rest:match("^%a+%s*%(%s*(%d+)")
      end
      local from, to = rest:gsub("%s*%b()", ""):match("^(%a*)%s*t?o?%s*(%a*)$")
      from, to = from ~= "" and from or nil, to ~= "" and to or nil
      q = { from = from, to = to, p = p and (p > 6 and 6 or p), lead = tonumber(lead) }
    end
    qualifiers[name] = q
  end
  return q or nil
end

---A time or timestamp rounded to p fractional digits of seconds, halfway cases away from
---zero (PostgreSQL's AdjustTimeForTypmod, AdjustTimestampForTypmod); another value as it
---is.
function M.round(v, p)
  if getmetatable(v) ~= DT_MT or p >= 6 then
    return v
  end
  local k = v.k
  if k ~= "time" and k ~= "timetz" and k ~= "timestamp" and k ~= "timestamptz" then
    return v
  end
  local scale = 10 ^ (6 - p)
  local us = floor((v.us + scale / 2) / scale) * scale
  if us == v.us then
    return v
  elseif k == "time" then
    return M.time(us)
  elseif k == "timetz" then
    return M.timetz(us, v.zone)
  end
  return stamp(k, v.d, us)
end

---LOCALTIME and LOCALTIMESTAMP: the statement's time (ms since 1970) in the session's zone as a
---time or a timestamp, rounded to p digits when p is given.
function M.local_now(ms, kind, p)
  ms = ms + T.east * 1000
  local day = floor(ms / 86400000)
  local us = (ms - day * 86400000) * 1000
  if kind == "date" then
    return M.date(day)
  end
  local v = kind == "time" and M.time(us) or M.timestamp(day, us)
  return p and M.round(v, p) or v
end

---CURRENT_DATE, CURRENT_TIME, CURRENT_TIMESTAMP: the statement's time (ms since 1970) as a
---date, a time with time zone or a timestamp with time zone, rounded to p digits when p is
---given. Without p it keeps SQLite's text of it, in UTC and to the second (stored), for a TEXT
---column: what the column's rows from before hold (types.coerce).
function M.current(ms, kind, p)
  if kind == "date" then
    return M.local_now(ms, kind)
  end
  local utc = T.in_utc(M.local_now, ms, "timestamp", p)
  local v = kind == "timetz" and M.timetz(M.local_now(ms, "time", p).us, T.east)
    or M.timestamptz(utc.d, utc.us)
  if not p then
    local s = utc.s:match("^[^.]*")
    v.stored = kind == "timetz" and s:match("%S+$") or s
  end
  return v
end

---A value without the text CURRENT_TIMESTAMP keeps (another as it is).
function M.plain(v)
  if v.k == "timetz" then
    return M.timetz(v.us, v.zone)
  end
  return M.timestamptz(v.d, v.us)
end

local INT32 = 2147483647
function M.interval(months, days, us)
  if
    months > INT32
    or months < -INT32 - 1
    or days > INT32
    or days < -INT32 - 1
    or us > T.MAXINT
    or us < -T.MAXINT
  then
    E.raise("ERROR", "interval out of range")
  end
  return make({ k = "interval", m = months, d = days, us = us })
end

-- Comparison ----------------------------------------------------------------------------

-- The classes values compare within: date, timestamp and timestamptz on one time line
-- (PostgreSQL's date_cmp_timestamp, timestamp_cmp_timestamptz; in another session's zone than
-- UTC, types.alike makes the two so first); time; timetz (types.alike makes a time one);
-- interval.
local CLASS = { date = 5, timestamp = 5, timestamptz = 5, time = 6, timetz = 6.5, interval = 7 }
M.CLASS = CLASS

-- An interval as days and microseconds of a day (interval_cmp_value: a month is 30 days).
local function span(v)
  local days = v.m * 30 + v.d
  local carry = floor(v.us / US_DAY)
  return days + carry, v.us - carry * US_DAY
end

---Compare two values of one class: -1, 0 or 1.
function M.compare(a, b)
  local x1, y1, x2, y2
  if a.k == "time" then
    x1, y1, x2, y2 = a.us, 0, b.us, 0
  elseif a.k == "timetz" then
    -- timetz_cmp: by UTC; of two the same time the one farther west is the greater
    x1, y1, x2, y2 = utc_us(a), -a.zone, utc_us(b), -b.zone
  elseif a.k == "interval" then
    x1, y1 = span(a)
    x2, y2 = span(b)
  else
    x1, y1, x2, y2 = a.d, a.us or 0, b.d, b.us or 0
  end
  if x1 ~= x2 then
    return x1 < x2 and -1 or 1
  elseif y1 ~= y2 then
    return y1 < y2 and -1 or 1
  end
  return 0
end

---A key equal for values that compare equal.
function M.key(v)
  if v.k == "time" then
    return "\255T" .. format("%.17g", v.us)
  elseif v.k == "timetz" then
    return "\255z" .. format("%.17g:%.17g", v.us, v.zone)
  elseif v.k == "interval" then
    local d, us = span(v)
    return "\255i" .. format("%.17g:%.17g", d, us)
  end
  return "\255d" .. format("%.17g:%.17g", v.d, v.us or 0)
end

-- Input ---------------------------------------------------------------------------------

local NAMES = {
  date = "date",
  time = "time without time zone",
  timetz = "time with time zone",
  timestamp = "timestamp without time zone",
  timestamptz = "timestamp with time zone",
  interval = "interval",
}
M.NAMES = NAMES

local function bad(kind, s)
  E.raise("ERROR", 'invalid input syntax for type %s: "%s"', NAMES[kind], s)
end

local function overflow(s)
  E.raise("ERROR", 'date/time field value out of range: "%s"', s)
end

-- Microseconds of a fraction's digits (".5" -> 500000), rounded half to even past six.
local function fraction(digits)
  if digits == nil or digits == "" then
    return 0
  end
  local six = (digits .. "000000"):sub(1, 6)
  local us = tonumber(six) --[[@as integer]]
  local rest = digits:sub(7)
  if rest ~= "" then
    local first = rest:byte(1) - 48
    local more = rest:sub(2):find("[1-9]") ~= nil
    if first > 5 or (first == 5 and (more or us % 2 == 1)) then
      us = us + 1
    end
  end
  return us
end

-- A zone's offset east of UTC in seconds, from its text (Z, UTC, GMT, +08, +08:00, +0800,
-- -03:30:15); a name is no zone flatql knows (it has no time zone database).
local function zone_offset(z, s)
  local lz = z:lower()
  if lz == "z" or lz == "utc" or lz == "gmt" or lz == "zulu" or lz == "ut" then
    return 0
  end
  local sign, rest = z:match("^([+-])(.+)$")
  if not sign then
    E.raise("ERROR", 'time zone "%s" not recognized', z)
  end
  local h, mi, sec = rest:match("^(%d%d?):(%d%d):(%d%d)$")
  if not h then
    h, mi = rest:match("^(%d%d?):(%d%d)$")
  end
  if not h then
    h, mi = rest:match("^(%d%d)(%d%d)$")
  end
  if not h then
    h = rest:match("^(%d%d?)$")
  end
  if not h then
    E.raise("ERROR", 'invalid input syntax for type timestamp with time zone: "%s"', s)
  end
  h, mi, sec = tonumber(h), tonumber(mi) or 0, tonumber(sec) or 0
  if h > 15 or mi > 59 or sec > 59 then -- datetime.c DecodeTimezone: MAX_TZDISP_HOUR 15
    E.raise("ERROR", 'time zone displacement out of range: "%s"', s)
  end
  local off = h * 3600 + mi * 60 + sec
  return sign == "-" and -off or off
end

-- The fields of a date/time text: { y, m, d } (the date, nil when it has none), us (the
-- time, nil when none), zone (seconds east, nil when none), special ("epoch", "infinity",
-- "-infinity", "allballs"). PostgreSQL's DecodeDateTime takes more forms; these are ISO
-- 8601's and its own: [date] [T| ][time] [zone] [BC|AD].
local function fields(kind, s)
  local t = s:match("^%s*(.-)%s*$")
  local lt = t:lower()
  if lt == "epoch" or lt == "infinity" or lt == "-infinity" or lt == "allballs" then
    return { special = lt }
  elseif lt == "+infinity" then
    return { special = "infinity" }
  end
  local r = {}
  local rest = t
  -- the era last
  local body, era = rest:match("^(.-)%s+([BbAa][Cc])$")
  if not body then
    body, era = rest:match("^(.-)%s+([Aa][Dd])$")
  end
  if body then
    rest = body
    r.bc = era:lower() == "bc"
  end
  -- the date
  local y, m, d, after = rest:match("^(%d+)%-(%d%d?)%-(%d%d?)(.*)$")
  if not y then
    y, m, d, after = rest:match("^(%d%d%d%d)(%d%d)(%d%d)(.*)$")
    if y and after ~= "" and not after:find("^[Tt%s]") then
      y = nil
    end
  end
  if y then
    r.y, r.m, r.d = tonumber(y), tonumber(m), tonumber(d)
    rest = after
    if rest:find("^[Tt]%d") then
      rest = rest:sub(2)
    else
      rest = rest:match("^%s*(.*)$")
    end
  end
  -- the time
  if rest ~= "" then
    local h, mi, tail = rest:match("^(%d%d?):(%d%d?)(.*)$")
    if h then
      local sec, tail2 = tail:match("^:(%d%d?)(.*)$")
      local frac, tail3 = (tail2 or tail):match("^%.(%d*)(.*)$")
      if frac and not sec then
        h, mi, sec = "0", h, mi -- DecodeTimeCommon: hh:mm with a fraction is mm:ss.ff
      end
      tail = tail3 or tail2 or tail
      r.h, r.mi, r.sec, r.frac = tonumber(h), tonumber(mi), tonumber(sec) or 0, frac
      rest = tail:match("^%s*(.*)$")
    elseif not y then
      bad(kind, s)
    end
  end
  -- the zone
  if rest ~= "" then
    if not rest:find("^[%a+-][%w:/_+-]*$") then
      bad(kind, s)
    end
    if r.h == nil and rest:find("^[+-]") and y then
      bad(kind, s) -- an offset needs a time
    end
    r.zone = zone_offset(rest, s)
  end
  if r.y == nil and r.h == nil then
    bad(kind, s)
  end
  return r
end

-- The day number of the fields' date, checked (ValidateDate).
local function day_of(r, s)
  local y = r.y
  if r.bc then
    if y == 0 then
      overflow(s)
    end
    y = 1 - y
  elseif y == 0 then
    overflow(s)
  end
  if r.m < 1 or r.m > 12 or r.d < 1 or r.d > M.days_in_month(y, r.m) then
    overflow(s)
  end
  return M.days(y, r.m, r.d)
end

-- The microseconds of the fields' time, checked (24:00:00 is the day's end; :60 a leap
-- second, the next minute).
local function us_of(r, s)
  if r.h == nil then
    return 0
  end
  local h, mi, sec = r.h, r.mi, r.sec
  local frac = fraction(r.frac)
  if mi > 59 or sec > 60 or h > 24 or (h == 24 and (mi > 0 or sec > 0 or frac > 0)) then
    overflow(s)
  end
  return h * US_HOUR + mi * US_MIN + sec * US_SEC + frac
end

---A value of a kind from its text (date_in, time_in, timetz_in, timestamp_in, timestamptz_in,
---interval_in); raises PostgreSQL's errors.
---@param kind string
---@param s string
---@param range table? an interval's fields (INTERVAL '...' DAY TO SECOND)
---@return table
function M.parse(kind, s, range)
  if kind == "interval" then
    return M.parse_interval(s, range)
  end
  local r = fields(kind, s)
  local sp = r.special
  if sp then
    if kind == "time" or kind == "timetz" then
      if sp ~= "allballs" then
        bad(kind, s)
      end
      return kind == "time" and M.time(0) or M.timetz(0, 0)
    elseif sp == "allballs" then
      bad(kind, s)
    end
    local d = sp == "epoch" and 0 or (sp == "infinity" and huge or -huge)
    if kind == "date" then
      return M.date(d)
    end
    return stamp(kind, d, 0)
  end
  if kind == "time" or kind == "timetz" then
    if r.h == nil then
      bad(kind, s)
    end
    local us = us_of(r, s)
    return kind == "time" and M.time(us) or M.timetz(us, r.zone or T.east)
  end
  if r.y == nil then
    bad(kind, s)
  end
  local d = day_of(r, s)
  if kind == "date" then
    if d < DAY_MIN or d > DATE_MAX then
      E.raise("ERROR", 'date out of range: "%s"', s)
    end
    return M.date(d)
  end
  local us = us_of(r, s)
  if kind == "timestamptz" then
    us = us - (r.zone or T.east) * US_SEC
  end
  local carry = floor(us / US_DAY)
  d, us = d + carry, us - carry * US_DAY
  if d < DAY_MIN or d > TS_MAX then
    E.raise("ERROR", 'timestamp out of range: "%s"', s)
  end
  return stamp(kind, d, us)
end

-- Intervals -----------------------------------------------------------------------------

-- Units (datetime.c deltatktbl): the field each counts and how many of it.
local UNITS = {}
local function units(names, field, n)
  local unit = { field, n, names:match("^%a+") } -- the field's name, for DecodeInterval
  for w in names:gmatch("%S+") do
    UNITS[w] = unit
  end
end
units("microsecond microseconds microsecon us usec usecs useconds", "us", 1)
units("millisecond milliseconds millisecon ms msec msecs mseconds", "us", 1000)
units("second seconds s sec secs", "us", US_SEC)
units("minute minutes m min mins", "us", US_MIN)
units("hour hours h hr hrs", "us", US_HOUR)
units("day days d", "d", 1)
units("week weeks w", "d", 7)
units("month months mon mons", "m", 1)
units("year years y yr yrs", "m", 12)
units("decade decades dec decs", "m", 120)
units("century centuries c cent", "m", 1200)
units("millennium millennia mil mils", "m", 12000)
M.UNITS = UNITS

local function rint(x)
  local f = floor(x)
  local diff = x - f
  if diff > 0.5 or (diff == 0.5 and f % 2 == 1) then
    return f + 1
  end
  return f
end

-- Add n (an integer part and a fraction, of one sign) of a unit to the sums
-- (DecodeInterval: a fraction of a month is 30 days, of a day 86400 seconds; of a year,
-- decade... months, rounded).
local function add(acc, unit, whole, frac)
  local field, n = unit[1], unit[2]
  if field == "us" then
    acc.us = acc.us + whole * n + rint(frac * n)
  elseif field == "d" then
    acc.d = acc.d + whole * n
    local fd = frac * n
    local wd = trunc(fd)
    acc.d = acc.d + wd
    acc.us = acc.us + rint((fd - wd) * US_DAY)
  elseif n == 1 then -- months
    acc.m = acc.m + whole
    local fd = frac * 30
    local wd = trunc(fd)
    acc.d = acc.d + wd
    acc.us = acc.us + rint((fd - wd) * US_DAY)
  else
    acc.m = acc.m + whole * n + rint(frac * n)
  end
end

-- A number's integer part and fraction, of its sign ("-1.5" -> -1, -0.5).
local function number(sign, int, frac)
  local w = tonumber(int ~= "" and int or "0") --[[@as number]]
  local f = frac ~= "" and tonumber("0." .. frac) or 0
  if sign == "-" then
    return -w, -f
  end
  return w, f
end

-- The fields of an INTERVAL qualifier, largest to smallest.
local ORDER = { year = 1, month = 2, day = 3, hour = 4, minute = 5, second = 6 }
local QUNIT = {
  year = UNITS.year,
  month = UNITS.month,
  day = UNITS.day,
  hour = UNITS.hour,
  minute = UNITS.minute,
  second = UNITS.second,
}

-- ISO 8601's format with designators: P[nY][nM][nW][nD][T[nH][nM][nS]].
local function iso8601(s, t, acc)
  local i, timepart = 2, false
  local any = false
  while i <= #t do
    local c = t:sub(i, i)
    if c == "t" and not timepart then
      timepart, i = true, i + 1
    else
      local sign, int, frac, unit, j = t:match("^([+-]?)(%d*)%.?(%d*)(%a)()", i)
      if not sign or (int == "" and frac == "") then
        bad("interval", s)
      end
      local u
      if timepart then
        u = ({ h = UNITS.hour, m = UNITS.minute, s = UNITS.second })[unit]
      else
        u = ({ y = UNITS.year, m = UNITS.month, w = UNITS.week, d = UNITS.day })[unit]
      end
      if not u then
        bad("interval", s)
      end
      local w, f = number(sign, int, frac)
      add(acc, u, w, f)
      any, i = true, j
    end
  end
  if not any then
    bad("interval", s)
  end
end

---An interval as its type's qualifier has it (AdjustIntervalForTypmod): no field below the
---smallest, the seconds rounded to p digits, halfway cases away from zero. An error when its
---first field needs more digits than lead (the standard's interval field overflow).
---@param v table
---@param range table qualifier_of's
---@return table
function M.qualified(v, range)
  local m, d, us = v.m, v.d, v.us
  local low = ORDER[range.to or range.from or "second"]
  if low == 1 then
    m, d, us = trunc(m / 12) * 12, 0, 0
  elseif low == 2 then
    d, us = 0, 0
  elseif low == 3 then
    us = 0
  elseif low == 4 then
    us = trunc(us / US_HOUR) * US_HOUR
  elseif low == 5 then
    us = trunc(us / US_MIN) * US_MIN
  elseif range.p and range.p < 6 then
    local scale = 10 ^ (6 - range.p)
    local n = floor((math.abs(us) + scale / 2) / scale) * scale
    us = us < 0 and -n or n
  end
  if range.lead then
    local from = ORDER[range.from]
    local first
    if from <= 2 then
      first = trunc(m / (from == 1 and 12 or 1))
    else
      local days = m * 30 + d
      local unit = from == 3 and US_DAY or from == 4 and US_HOUR or from == 5 and US_MIN or US_SEC
      first = days * (US_DAY / unit) + trunc(us / unit)
    end
    if #("%.0f"):format(math.abs(first)) > range.lead then
      E.raise(
        "ERROR",
        'interval field value out of range: "%s" has more than %d digit%s',
        M.interval(m, d, us).s,
        range.lead,
        range.lead == 1 and "" or "s"
      )
    end
  end
  return M.interval(m, d, us)
end

---An interval from its text (interval_in, DecodeInterval and DecodeISO8601Interval):
---numbers with units ("1 year 2 mons", "1.5 hours", "3d"), a time ("-01:30:00"), "@"
---first and "ago" last as PostgreSQL's verbose style, or ISO 8601's "P1Y2M3DT4H"; a number
---alone is seconds, or the qualifier's smallest field. range: the type's qualifier
---(qualifier_of), which the value is cut to.
function M.parse_interval(s, range)
  local t = s:match("^%s*(.-)%s*$"):lower()
  local acc = { m = 0, d = 0, us = 0 }
  if t:sub(1, 1) == "p" then
    iso8601(s, t, acc)
  else
    if t:sub(1, 1) == "@" then
      t = t:sub(2):match("^%s*(.*)$")
    end
    local ago = false
    local body = t:match("^(.-)%s*ago$")
    if body then
      t, ago = body, true
    end
    -- Its fields (parts) left to right: a time, years-months, a number, a unit's word.
    local parts = {}
    local i = 1
    while i <= #t do
      local j = t:match("^%s+()", i)
      if j then
        i = j
      end
      if i > #t then
        break
      end
      local sign, h, mi, rest = t:match("^([+-]?)(%d+):(%d+)()", i)
      local ys, y, mo, k = t:match("^([+-]?)(%d+)%-(%d+)()", i)
      if sign then
        local sec, frac, k2 = t:match("^:(%d+)%.?(%d*)()", rest)
        if not sec and t:find("^%.", rest) then
          h, mi, sec, frac, k2 = "0", h, mi, t:match("^%.(%d*)()", rest) -- mm:ss.ff
        end
        parts[#parts + 1] = { "time", sign, h, mi, sec, frac }
        i = k2 or rest
      elseif ys then
        parts[#parts + 1] = { "ym", ys, y, mo }
        i = k
      elseif t:find("^%a", i) then
        local word, k3 = t:match("^(%a+)()", i)
        parts[#parts + 1] = { "unit", UNITS[word] or bad("interval", s) }
        i = k3
      else
        local sg, int, frac, k1 = t:match("^([+-]?)(%d*)%.?(%d*)()", i)
        if int == "" and frac == "" then
          bad("interval", s)
        end
        parts[#parts + 1] = { "number", sg, int, frac }
        i = k1
      end
      if i <= #t and not t:find("^[%s%a]", i) and not t:find("^[+-]", i) then
        bad("interval", s)
      end
    end
    if #parts == 0 then
      bad("interval", s)
    end
    -- Read right to left (DecodeInterval): a number takes the unit after it; with none, DAY
    -- after a time or an HOUR, else the qualifier's smallest field (seconds without one).
    -- A field given twice is an error.
    local unit, seen = nil, {}
    local function once(name)
      if seen[name] then
        bad("interval", s)
      end
      seen[name] = true
    end
    for n = #parts, 1, -1 do
      local f = parts[n]
      local kind = f[1]
      if kind == "unit" then
        if unit and unit.word then
          bad("interval", s) -- two units in a row
        end
        unit = { u = f[2], word = true }
      else
        local u = unit and unit.u
          or (range and range.from and QUNIT[range.to or range.from])
          or UNITS.second
        if kind == "time" then
          if unit and unit.word then
            bad("interval", s)
          end
          local sign, h, mi, sec, frac = f[2], f[3], f[4], f[5], f[6]
          local hv, mv, sv = tonumber(h), tonumber(mi), tonumber(sec) or 0
          if range and range.from == "minute" and not sec then
            hv, mv, sv = 0, hv, mv -- MINUTE TO SECOND: m:s
          end
          if mv > 59 or sv > 59 then
            E.raise("ERROR", 'interval field value out of range: "%s"', s)
          end
          once("hour")
          once("minute")
          once("second")
          local us = hv * US_HOUR + mv * US_MIN + sv * US_SEC + fraction(frac)
          acc.us = acc.us + (sign == "-" and -us or us)
          unit = { u = UNITS.day }
        elseif kind == "ym" then
          -- SQL's years-months: '1-2' is 1 year 2 months, the sign both's
          local yv, mv = tonumber(f[3]), tonumber(f[4])
          if mv > 11 then
            E.raise("ERROR", 'interval field value out of range: "%s"', s)
          end
          once("month")
          local m = yv * 12 + mv
          acc.m = acc.m + (f[2] == "-" and -m or m)
          unit = { u = UNITS.month }
        else
          once(u[3])
          local w, fr = number(f[2], f[3], f[4])
          add(acc, u, w, fr)
          unit = { u = u[3] == "hour" and UNITS.day or u }
        end
      end
    end
    if unit and unit.word then
      bad("interval", s) -- a unit with no number
    end
    if ago then
      acc.m, acc.d, acc.us = -acc.m, -acc.d, -acc.us
    end
  end
  local v = M.interval(acc.m, acc.d, acc.us)
  return range and M.qualified(v, range) or v
end

-- Conversions ---------------------------------------------------------------------------

---A value converted to another kind as CAST does (PostgreSQL's casts between them): text
---is read; date <-> timestamp(tz) <-> time, time <-> interval; else "cannot cast type x to
---y". An infinite timestamp's time is NULL. A time becomes a timetz in the session's zone; a
---timetz's time is that of its own zone.
---@param v any
---@param kind string
---@return table
function M.cast(v, kind)
  if type(v) == "string" then
    return M.parse(kind, v)
  end
  local from = getmetatable(v) == DT_MT and v.k or T.typeof(v)
  if from == kind then
    return v
  end
  if kind == "timetz" and (from == "time" or from == "timestamptz") then
    local x = M.cast(v, "time")
    return x == T.NULL and x or M.timetz(x.us, T.east)
  elseif from == "timetz" and kind == "time" then
    return M.time(v.us)
  end
  if from == "timestamptz" and T.east ~= 0 then
    -- its local time in the session's zone
    local d, us = at_east(v.d, v.us, T.east)
    v = stamp("timestamp", d, us)
    if kind == "timestamp" then
      return v
    end
  elseif kind == "timestamptz" and (from == "date" or from == "timestamp") then
    return stamp(kind, v.d, (v.us or 0) - T.east * US_SEC)
  end
  if from == "date" and kind == "timestamp" then
    return stamp(kind, v.d, 0)
  elseif (from == "timestamp" or from == "timestamptz") and kind == "date" then
    return M.date(v.d)
  elseif (from == "timestamp" or from == "timestamptz") and kind == "time" then
    if v.d == huge or v.d == -huge then
      return T.NULL -- (timestamp_time: it has no time of day)
    end
    return M.time(v.us)
  elseif from == "timestamptz" and kind == "timestamp" then
    return stamp(kind, v.d, v.us)
  elseif from == "time" and kind == "interval" then
    return M.interval(0, 0, v.us)
  elseif from == "interval" and kind == "time" then
    -- interval_time: its time part, in a day
    local us = v.us % US_DAY
    return M.time(us)
  end
  E.raise("ERROR", "cannot cast type %s to %s", T.type_name(v), NAMES[kind])
  return v
end

---A value of a kind from a value a column of it is given (STRICT: without loss), or nil:
---its kind; text it reads as; a date as a timestamp; a time or a timestamp as one with a zone
---and back.
function M.coerce(v, kind)
  if type(v) == "string" then
    local ok, x = pcall(M.parse, kind, v)
    return ok and x or nil
  elseif getmetatable(v) ~= DT_MT then
    return nil
  end
  local from = v.k
  if from == kind then
    return v
  elseif
    (from == "date" and (kind == "timestamp" or kind == "timestamptz"))
    or (from == "timestamp" and kind == "timestamptz")
    or (from == "timestamptz" and kind == "timestamp")
    or (from == "time" and kind == "timetz")
    or (from == "timetz" and kind == "time")
  then
    return M.cast(v, kind)
  end
  return nil
end

-- Operators ---------------------------------------------------------------------------

local function op_error(op, a, b)
  if b == nil then
    E.raise("ERROR", "operator does not exist: %s %s", op, T.type_name(a))
  end
  E.raise("ERROR", "operator does not exist: %s %s %s", T.type_name(a), op, T.type_name(b))
end

local function finite(d)
  return d ~= huge and d ~= -huge
end

---A timestamp (or timestamptz) plus an interval (timestamp_pl_interval): its months on the
---calendar (the day kept, or the month's last), then its days, then its microseconds; an
---infinite one stays so. sign -1: minus. A timestamptz's calendar is that of its local time in
---the session's zone (timestamptz_pl_interval).
local function plus_interval(v, iv, sign)
  if not finite(v.d) then
    return v
  end
  local east = v.k == "timestamptz" and T.east or 0
  local d, us = at_east(v.d, v.us, east)
  local months = iv.m * sign
  if months ~= 0 then
    local y, m, dd = M.civil(d)
    local total = y * 12 + (m - 1) + months
    y = floor(total / 12)
    m = total - y * 12 + 1
    local last = M.days_in_month(y, m)
    d = M.days(y, m, dd > last and last or dd)
  end
  d = d + iv.d * sign
  us = us + iv.us * sign - east * US_SEC
  local carry = floor(us / US_DAY)
  return stamp(v.k, d + carry, us - carry * US_DAY)
end

-- A time plus microseconds, in the day (time_pl_interval, timetz_pl_interval: around midnight,
-- in the same zone).
local function time_plus(v, us)
  us = (v.us + us) % US_DAY
  return v.k == "time" and M.time(us) or M.timetz(us, v.zone)
end

-- Days and microseconds of one sign (interval_justify_hours on a difference).
local function justified(days, us)
  if days > 0 and us < 0 then
    days, us = days - 1, us + US_DAY
  elseif days < 0 and us > 0 then
    days, us = days + 1, us - US_DAY
  end
  return days, us
end

local function tsround(x)
  return rint(x * 1e6) / 1e6
end

-- An interval times or over a number (interval_mul, interval_div): each field's fraction
-- carried down, a month as 30 days, a day as 86400 seconds.
local function scale(iv, f, div)
  local function by(x)
    if div then
      return x / f
    end
    return x * f
  end
  if div and f == 0 then
    E.raise("ERROR", "division by zero")
  end
  if f ~= f or f == huge or f == -huge then
    E.raise("ERROR", "interval out of range")
  end
  local mm = trunc(by(iv.m))
  local dd = trunc(by(iv.d))
  local mrd = tsround((by(iv.m) - mm) * 30)
  local secr = tsround((by(iv.d) - dd + mrd - trunc(mrd)) * 86400)
  if math.abs(secr) >= 86400 then
    dd = dd + trunc(secr / 86400)
    secr = secr - trunc(secr / 86400) * 86400
  end
  dd = dd + trunc(mrd)
  local us = rint(by(iv.us) + secr * US_SEC)
  return M.interval(mm, dd, us)
end
M.scale = scale

local function add_intervals(a, b, sign)
  return M.interval(a.m + sign * b.m, a.d + sign * b.d, a.us + sign * b.us)
end
M.add_intervals = add_intervals

---Negation (interval_um); only an interval has one.
function M.negate(v)
  if v.k ~= "interval" then
    op_error("-", v)
  end
  return M.interval(-v.m, -v.d, -v.us)
end

-- A number of an operand (an integer, a REAL, or text that is one), or nil.
local function num(x)
  if type(x) == "number" then
    return x
  elseif T.is_real(x) or T.is_decimal(x) then
    return x.n
  elseif type(x) == "string" then
    local r, full = T.atof(x)
    return full and r or nil
  end
  return nil
end

-- Text beside a date/time value, read as PostgreSQL resolves an unknown literal: the other
-- side's type when the operator takes two of it, else an interval (+ and - on a point in
-- time); a number for * and /.
local SAME = {
  ["-"] = { date = true, time = true, timestamp = true, timestamptz = true, interval = true },
  ["+"] = { interval = true },
}
local function resolve(op, known, text)
  if op == "*" or op == "/" then
    return text
  elseif SAME[op] and SAME[op][known.k] then
    return M.parse(known.k, text)
  end
  return M.parse("interval", text)
end

---a op b where either is a date/time value (PostgreSQL's operators of date.c and
---timestamp.c): date +- integer, date - date (an integer), date + time, date + timetz (a
---timestamptz), a point in time +- interval, timestamp - timestamp (an interval, its hours
---justified), time - time, timetz +- time (as an interval),
---interval +- interval, interval * / number. A date beside a timestamp is one; a timestamp
---beside a timestamptz is one in the session's zone.
function M.arith(op, a, b)
  local am, bm = getmetatable(a) == DT_MT, getmetatable(b) == DT_MT
  if am and type(b) == "string" then
    b, bm = resolve(op, a, b), true
  elseif bm and type(a) == "string" then
    a, am = resolve(op, b, a), true
  end
  local ka, kb = am and a.k or nil, bm and b.k or nil ---@type string?, string?
  if op == "+" or op == "-" then
    local sign = op == "+" and 1 or -1
    if ka and kb then
      -- a date beside a timestamp is one (date2timestamp); either beside a timestamptz is
      -- one in the session's zone
      if kb == "timestamptz" and (ka == "date" or ka == "timestamp") then
        a, ka = M.cast(a, kb), kb
      elseif ka == "timestamptz" and (kb == "date" or kb == "timestamp") then
        b, kb = M.cast(b, ka), ka
      elseif ka == "date" and kb == "timestamp" then
        a, ka = stamp(kb, a.d, 0), kb
      elseif kb == "date" and ka == "timestamp" then
        b, kb = stamp(ka, b.d, 0), ka
      end
      if ka == "timetz" and kb == "time" then
        return time_plus(a, sign * b.us) -- (a time is an interval there)
      elseif ka == "time" and kb == "timetz" and op == "+" then
        return time_plus(b, a.us)
      end
      if kb == "interval" then
        if ka == "interval" then
          return add_intervals(a, b, sign)
        elseif ka == "date" then
          return plus_interval(stamp("timestamp", a.d, 0), b, sign)
        elseif ka == "time" or ka == "timetz" then
          return time_plus(a, sign * b.us)
        end
        return plus_interval(a, b, sign)
      elseif ka == "interval" and op == "+" then
        return M.arith("+", b, a)
      elseif op == "+" and ka == "date" and kb == "time" then
        return stamp("timestamp", a.d, b.us)
      elseif op == "+" and ka == "time" and kb == "date" then
        return stamp("timestamp", b.d, a.us)
      elseif op == "+" and ka == "date" and kb == "timetz" then
        return stamp("timestamptz", a.d, utc_us(b)) -- (datetimetz_timestamptz)
      elseif op == "+" and ka == "timetz" and kb == "date" then
        return stamp("timestamptz", b.d, utc_us(a))
      elseif op == "-" and ka == kb then
        if ka == "date" then
          if not (finite(a.d) and finite(b.d)) then
            E.raise("ERROR", "cannot subtract infinite dates")
          end
          return a.d - b.d -- date_mi: an integer
        elseif ka == "time" then
          return M.interval(0, 0, a.us - b.us)
        elseif ka == "timestamp" or ka == "timestamptz" then
          if not (finite(a.d) and finite(b.d)) then
            E.raise("ERROR", "interval out of range")
          end
          local days, us = justified(a.d - b.d, a.us - b.us)
          return M.interval(0, days, us)
        end
      end
      op_error(op, a, b)
    end
    -- one date/time, one number
    if ka == "date" and type(b) == "number" then
      if not finite(a.d) then
        return a
      end
      return M.date(a.d + sign * b)
    elseif kb == "date" and type(a) == "number" and op == "+" then
      return M.arith("+", b, a)
    end
    op_error(op, a, b)
  elseif op == "*" then
    if ka == "interval" and not kb then
      local f = num(b)
      if f then
        return scale(a, f, false)
      end
    elseif kb == "interval" and not ka then
      local f = num(a)
      if f then
        return scale(b, f, false)
      end
    end
  elseif op == "/" then
    if ka == "interval" and not kb then
      local f = num(b)
      if f then
        return scale(a, f, true)
      end
    end
  end
  op_error(op, a, b)
end

---(a - b) and an interval qualifier (9075-2 6.33): the difference of two datetimes in the
---fields of a type; in years or months, those between the two dates' years or months. Two
---times with a time zone are subtracted in UTC (PostgreSQL has no such difference).
---@param a any
---@param b any
---@param name string INTERVAL and its fields
---@return table
function M.difference(a, b, name)
  local range = M.qualifier_of(name) --[[@as table]]
  local v
  if
    getmetatable(a) == DT_MT
    and a.k == "timetz"
    and getmetatable(b) == DT_MT
    and b.k == "timetz"
  then
    v = M.interval(0, 0, utc_us(a) - utc_us(b))
  else
    v = T.arith("-", a, b)
  end
  if type(v) == "number" and (getmetatable(a) == DT_MT or getmetatable(b) == DT_MT) then
    v = M.interval(0, v, 0) -- two dates
  end
  if ORDER[range.from] <= 2 then
    local function months(x, other)
      if type(x) == "string" then
        x = M.parse(other.k, x)
      end
      if x.k == "timestamptz" then
        x = M.cast(x, "timestamp")
      end
      return x.d and x.k ~= "interval" and finite(x.d) and { M.civil(x.d) } or nil
    end
    local ma, mb = months(a, b), months(b, a)
    if ma and mb then
      local m = (range.to or range.from) == "month" and ma[2] - mb[2] or 0
      v = M.interval((ma[1] - mb[1]) * 12 + m, 0, 0)
    end
  end
  return M.qualified(M.cast(v, "interval"), range)
end

-- Functions ------------------------------------------------------------------------------

-- A unit's name as PostgreSQL's DecodeUnits, then DecodeSpecial, read it (its first ten
-- letters, TOKMAXLEN, lower case): a field, "epoch", false for another reserved word
-- (infinity, now, ...: not supported), nil when it is none.
local FIELDS = {}
local function fields_of(names, f)
  for w in names:gmatch("%S+") do
    FIELDS[w] = f
  end
end
fields_of("microsecon us usec usecs useconds usecond", "microseconds")
fields_of("millisecon ms msec msecs mseconds millisecond", "milliseconds")
fields_of("second seconds s sec secs", "second")
fields_of("minute minutes m min mins", "minute")
fields_of("hour hours h hr hrs", "hour")
fields_of("day days d", "day")
fields_of("week weeks w", "week")
fields_of("month months mon mons", "month")
fields_of("quarter qtr", "quarter")
fields_of("year years y yr yrs", "year")
fields_of("decade decades dec decs", "decade")
fields_of("century centuries c cent", "century")
fields_of("millennium millennia mil mils", "millennium")
fields_of("timezone", "timezone")
fields_of("timezone_h", "timezone_hour")
fields_of("timezone_m", "timezone_minute")
fields_of("dow", "dow")
fields_of("doy", "doy")
fields_of("isodow", "isodow")
fields_of("isoyear", "isoyear")
fields_of("j jd julian", "julian")
fields_of("mm", "minute")
fields_of("epoch", "epoch")
fields_of("infinity +infinity -infinity allballs now today tomorrow yesterday", false)

local function field_of(name)
  local low = name:lower()
  return FIELDS[low:sub(1, 10)], low
end

local PG_TYPE = {
  date = "date",
  time = "time without time zone",
  timetz = "time with time zone",
  timestamp = "timestamp without time zone",
  timestamptz = "timestamp with time zone",
  interval = "interval",
}
local function unit_error(low, k, why)
  E.raise(
    why == "recognized" and "ERROR" or "UNSUPPORTED",
    'unit "%s" not %s for type %s',
    low,
    why,
    PG_TYPE[k]
  )
end

-- C's integer division (toward zero).
local function cdiv(a, b)
  return trunc(a / b)
end

-- The day of the week of a day number, 0 Sunday (1970-01-01 was a Thursday).
local function dow(d)
  return (d + 4) % 7
end

-- The ISO 8601 year and week of a day number: those of its week's Thursday.
local function isoweek(d)
  local thursday = d - (dow(d) + 6) % 7 + 3
  local y = M.civil(thursday)
  return y, floor((thursday - M.days(y, 1, 1)) / 7) + 1
end

-- The julian day number of a day (date2j): 2440588 is 1970-01-01.
local JULIAN_1970 = 2440588

-- A number w + f / den, f of w's sign (|f| < den), as EXTRACT gives it (PostgreSQL's
-- numeric: an INTEGER when whole, else a decimal, exact but for a part of a day, which has 20
-- digits after the point) or date_part (float8: a REAL). The digits of f / den are made
-- exactly, by long division, so the REAL is correctly rounded.
local function number_of(w, f, den, numeric)
  if f == 0 and numeric and w >= -T.MAXINT and w <= T.MAXINT then
    return w
  end
  local neg = w < 0 or f < 0
  local digits = {}
  local r = f < 0 and -f or f
  for _ = 1, 40 do
    if r == 0 then
      break
    end
    r = r * 10
    local q = floor(r / den)
    digits[#digits + 1] = q
    r = r - q * den
  end
  if r ~= 0 then
    digits[#digits + 1] = 1 -- sticky: not a tie
  end
  local text = format(
    "%s%.0f.%s",
    neg and "-" or "",
    w < 0 and -w or w,
    #digits > 0 and table.concat(digits) or "0"
  )
  if numeric then
    local v = assert(T.decimal(text))
    return #digits > 20 and require("flatql.numeric").round(v, 20) or v
  end
  return T.real((T.atof(text)))
end

-- An infinite date or timestamp's field (NonFiniteTimestampTzPart): +-infinity for those
-- that grow with time, NULL for those that cycle (microseconds to doy, the time zone's).
local GROWING = {
  year = true,
  decade = true,
  century = true,
  millennium = true,
  julian = true,
  isoyear = true,
  epoch = true,
}

-- A year's field of a proleptic year (year 0 is 1 BC): timestamp_part_common.
local function year_field(f, y)
  if f == "year" then
    return y > 0 and y or y - 1 -- there is no year 0
  elseif f == "decade" then
    return y >= 0 and cdiv(y, 10) or -cdiv(8 - (y - 1), 10)
  elseif f == "century" then
    return y > 0 and cdiv(y + 99, 100) or -cdiv(99 - (y - 1), 100)
  end
  return y > 0 and cdiv(y + 999, 1000) or -cdiv(999 - (y - 1), 1000) -- millennium
end

-- A field of a day and the microseconds of it (timestamp_part_common, extract_date).
local function stamp_part(f, d, us, numeric)
  local y, m, dd = M.civil(d)
  local sec_us = us % US_MIN
  if f == "microseconds" then
    return number_of(sec_us, 0, 1, numeric)
  elseif f == "milliseconds" then
    return number_of(floor(sec_us / 1000), sec_us % 1000, 1000, numeric)
  elseif f == "second" then
    return number_of(floor(sec_us / US_SEC), sec_us % US_SEC, US_SEC, numeric)
  elseif f == "minute" then
    return number_of(floor(us / US_MIN) % 60, 0, 1, numeric)
  elseif f == "hour" then
    return number_of(floor(us / US_HOUR), 0, 1, numeric)
  elseif f == "day" then
    return number_of(dd, 0, 1, numeric)
  elseif f == "month" then
    return number_of(m, 0, 1, numeric)
  elseif f == "quarter" then
    return number_of(cdiv(m - 1, 3) + 1, 0, 1, numeric)
  elseif f == "week" then
    local _, w = isoweek(d)
    return number_of(w, 0, 1, numeric)
  elseif f == "year" or f == "decade" or f == "century" or f == "millennium" then
    return number_of(year_field(f, y), 0, 1, numeric)
  elseif f == "julian" then
    return number_of(d + JULIAN_1970, us, US_DAY, numeric)
  elseif f == "isoyear" then
    local iy = isoweek(d)
    return number_of(iy <= 0 and iy - 1 or iy, 0, 1, numeric)
  elseif f == "dow" then
    return number_of(dow(d), 0, 1, numeric)
  elseif f == "isodow" then
    local w = dow(d)
    return number_of(w == 0 and 7 or w, 0, 1, numeric)
  elseif f == "doy" then
    return number_of(d - M.days(y, 1, 1) + 1, 0, 1, numeric)
  elseif f == "epoch" then
    return number_of(d * 86400 + floor(us / US_SEC), us % US_SEC, US_SEC, numeric)
  end
  return nil
end

-- An offset (the session's, a timetz's) as EXTRACT gives it: all its seconds, its hours or its
-- minutes, of its sign (timestamptz_part_common).
local function zone_part(f, east, numeric)
  local n = east
  if f == "timezone_hour" then
    n = cdiv(east, 3600)
  elseif f == "timezone_minute" then
    n = cdiv(east - cdiv(east, 3600) * 3600, 60)
  end
  return number_of(n, 0, 1, numeric)
end

-- A field of an interval (interval_part_common; interval2itm's fields keep their signs).
local function interval_part(f, v, numeric, low)
  local years, months = cdiv(v.m, 12), v.m - cdiv(v.m, 12) * 12
  local hours = cdiv(v.us, US_HOUR)
  local rest = v.us - hours * US_HOUR
  local mins = cdiv(rest, US_MIN)
  local sec_us = rest - mins * US_MIN
  if f == "microseconds" then
    return number_of(sec_us, 0, 1, numeric)
  elseif f == "milliseconds" then
    return number_of(cdiv(sec_us, 1000), sec_us - cdiv(sec_us, 1000) * 1000, 1000, numeric)
  elseif f == "second" then
    local s = cdiv(sec_us, US_SEC)
    return number_of(s, sec_us - s * US_SEC, US_SEC, numeric)
  elseif f == "minute" then
    return number_of(mins, 0, 1, numeric)
  elseif f == "hour" then
    return number_of(hours, 0, 1, numeric)
  elseif f == "day" then
    return number_of(v.d, 0, 1, numeric)
  elseif f == "week" then
    return number_of(cdiv(v.d, 7), 0, 1, numeric)
  elseif f == "month" then
    return number_of(months, 0, 1, numeric)
  elseif f == "quarter" then
    local q = v.m >= 0 and cdiv(months, 3) + 1 or -(cdiv(-v.m % 12, 3) + 1)
    return number_of(q, 0, 1, numeric)
  elseif f == "year" then
    return number_of(years, 0, 1, numeric)
  elseif f == "decade" then
    return number_of(cdiv(years, 10), 0, 1, numeric)
  elseif f == "century" then
    return number_of(cdiv(years, 100), 0, 1, numeric)
  elseif f == "millennium" then
    return number_of(cdiv(years, 1000), 0, 1, numeric)
  elseif f == "epoch" then
    -- a year of 365.25 days, a month of 30 (interval_part_common)
    local secs = (1461 * years + 120 * months + 4 * v.d) * 21600
    local s = cdiv(v.us, US_SEC)
    local w, r = secs + s, v.us - s * US_SEC
    if w > 0 and r < 0 then
      w, r = w - 1, r + US_SEC
    elseif w < 0 and r > 0 then
      w, r = w + 1, r - US_SEC
    end
    return number_of(w, r, US_SEC, numeric)
  end
  unit_error(low, "interval", "supported")
end

local TIME_FIELDS =
  { microseconds = true, milliseconds = true, second = true, minute = true, hour = true }
local DATE_FIELDS = {
  day = true,
  month = true,
  quarter = true,
  week = true,
  year = true,
  decade = true,
  century = true,
  millennium = true,
  julian = true,
  isoyear = true,
  dow = true,
  isodow = true,
  doy = true,
  epoch = true,
}

-- A value a function of a date/time takes: text read as a timestamptz (PostgreSQL resolves
-- an unknown literal there to its preferred type of the category).
-- Another value is PostgreSQL's "function f(text, integer) does not exist" (sig: the
-- signature with %s for v's type).
local function point(v, sig)
  if type(v) == "string" then
    return M.parse("timestamptz", v)
  elseif getmetatable(v) ~= DT_MT then
    E.raise("ERROR", "function " .. sig .. " does not exist", T.type_name(v))
  end
  return v
end

---EXTRACT(field FROM v) (numeric: PostgreSQL's extract, an INTEGER when whole) or
---date_part(field, v) (a REAL): timestamp_part_common, extract_date, time_part_common,
---interval_part_common. A date's EXTRACT has only a date's fields; its date_part reads it
---as a timestamp.
function M.part(name, v, numeric)
  v = point(v, numeric and "extract(text, %s)" or "date_part(text, %s)")
  local f, low = field_of(name)
  local k = v.k
  if k == "date" and not numeric then
    v, k = stamp("timestamp", v.d, 0), "timestamp"
  end
  if f == nil then
    unit_error(low, k, "recognized")
  elseif k == "interval" or k == "time" or k == "timetz" then
    if f == false then
      unit_error(low, k, "recognized") -- only epoch of the reserved words
    elseif k == "interval" then
      return interval_part(f, v, numeric, low)
    elseif f == "epoch" then
      local us = k == "timetz" and utc_us(v) or v.us
      local w = cdiv(us, US_SEC)
      return number_of(w, us - w * US_SEC, US_SEC, numeric)
    elseif k == "timetz" and f:find("^timezone") then
      return zone_part(f, v.zone, numeric)
    elseif not TIME_FIELDS[f] then
      unit_error(low, k, "supported")
    end
    return stamp_part(f, 0, v.us, numeric)
  end
  if not f or (k == "date" and not DATE_FIELDS[f]) then
    unit_error(low, k, "supported")
  elseif not finite(v.d) then
    if GROWING[f] then
      return T.real(v.d)
    end
    return T.NULL -- a field that cycles
  elseif k == "timestamp" and f:find("^timezone") then
    unit_error(low, k, "supported")
  elseif f:find("^timezone") then
    return zone_part(f, T.east, numeric)
  elseif k == "timestamptz" and f ~= "epoch" then
    local d, us = at_east(v.d, v.us, T.east)
    return stamp_part(f, d, us, numeric)
  end
  return stamp_part(f, v.d, v.us or 0, numeric)
end

local TRUNC_FIELDS = {
  microseconds = true,
  milliseconds = true,
  second = true,
  minute = true,
  hour = true,
  day = true,
  week = true,
  month = true,
  quarter = true,
  year = true,
  decade = true,
  century = true,
  millennium = true,
}

-- A year truncated to the start of its decade, century or millennium (timestamp_trunc).
local function trunc_year(f, y)
  if f == "millennium" then
    return y > 0 and cdiv(y + 999, 1000) * 1000 - 999 or -cdiv(999 - (y - 1), 1000) * 1000 + 1
  elseif f == "century" then
    return y > 0 and cdiv(y + 99, 100) * 100 - 99 or -cdiv(99 - (y - 1), 100) * 100 + 1
  end
  return y > 0 and cdiv(y, 10) * 10 or -cdiv(8 - (y - 1), 10) * 10 -- decade
end

-- A day and its microseconds truncated to a field.
local function trunc_stamp(f, d, us)
  if f == "microseconds" then
    return d, us
  elseif f == "milliseconds" then
    return d, us - us % 1000
  elseif f == "second" then
    return d, us - us % US_SEC
  elseif f == "minute" then
    return d, us - us % US_MIN
  elseif f == "hour" then
    return d, us - us % US_HOUR
  elseif f == "day" then
    return d, 0
  elseif f == "week" then
    return d - (dow(d) + 6) % 7, 0 -- its Monday
  end
  local y, m = M.civil(d)
  if f == "month" then
    return M.days(y, m, 1), 0
  elseif f == "quarter" then
    return M.days(y, 3 * cdiv(m - 1, 3) + 1, 1), 0
  elseif f == "year" then
    return M.days(y, 1, 1), 0
  end
  return M.days(trunc_year(f, y), 1, 1), 0
end

---date_trunc(field, v [, zone]) (timestamp_trunc, timestamptz_trunc_zone, interval_trunc):
---v to the start of its field; a date (or text) as a timestamptz; a zone (an offset) for
---a timestamptz's local time there, else the session's.
function M.trunc(name, v, zone)
  v = point(v, "date_trunc(text, %s)")
  if v.k == "date" or (v.k == "timestamp" and zone ~= nil) then
    -- a date is a timestamptz; with a zone, a timestamp too (only that form takes one)
    v = M.cast(v, "timestamptz")
  end
  local f, low = field_of(name)
  local k = v.k
  if k == "time" or k == "timetz" then
    E.raise("ERROR", "function date_trunc(unknown, %s) does not exist", PG_TYPE[k])
  end
  -- DecodeUnits alone: a unit of deltatktbl; timezone ones are not supported
  if not f or not (TRUNC_FIELDS[f] or f:find("^timezone")) or low:sub(1, 10) == "mm" then
    unit_error(low, k, "recognized")
  elseif not TRUNC_FIELDS[f] or (k == "interval" and f == "week") then
    unit_error(low, k, "supported") -- an interval's months have fractional weeks
  end
  if k == "interval" then
    local years, months = cdiv(v.m, 12), v.m - cdiv(v.m, 12) * 12
    local days, us = v.d, v.us
    if f == "millennium" then
      years = cdiv(years, 1000) * 1000
    elseif f == "century" then
      years = cdiv(years, 100) * 100
    elseif f == "decade" then
      years = cdiv(years, 10) * 10
    end
    local order = { "millennium", "century", "decade", "year", "quarter", "month", "day" }
    local at = 8
    for i, o in ipairs(order) do
      if o == f then
        at = i
      end
    end
    if at <= 4 then
      months = 0
    elseif at == 5 then
      months = 3 * cdiv(months, 3)
    end
    if at <= 6 then
      days = 0
    end
    if at <= 7 then
      us = 0
    elseif f == "hour" then
      us = cdiv(us, US_HOUR) * US_HOUR
    elseif f == "minute" then
      us = cdiv(us, US_MIN) * US_MIN
    elseif f == "second" then
      us = cdiv(us, US_SEC) * US_SEC
    elseif f == "milliseconds" then
      us = cdiv(us, 1000) * 1000
    end
    return M.interval(years * 12 + months, days, us)
  end
  if not finite(v.d) then
    return v
  end
  local east = 0
  if k == "timestamptz" then
    east = zone ~= nil and M.zone_east(zone) or T.east
  end
  local local_us = v.us + east * US_SEC
  local d, us = trunc_stamp(f, v.d + floor(local_us / US_DAY), local_us % US_DAY)
  return stamp(k, d, us - east * US_SEC)
end

---age(a, b) (timestamp_age): a - b in years, months, days and time, field by field, each
---borrow from the month before the later one.
function M.age(a, b)
  a, b = point(a, "age(%s, ...)"), point(b, "age(..., %s)")
  if a.k == "date" then
    a = M.cast(a, "timestamptz")
  end
  if b.k == "date" then
    b = M.cast(b, "timestamptz")
  end
  if a.k ~= b.k and a.k:find("^timestamp") and b.k:find("^timestamp") then
    a, b = M.cast(a, "timestamptz"), M.cast(b, "timestamptz")
  end
  if
    (a.k ~= "timestamp" and a.k ~= "timestamptz") or (b.k ~= "timestamp" and b.k ~= "timestamptz")
  then
    E.raise("ERROR", "function age(%s, %s) does not exist", T.type_name(a), T.type_name(b))
  end
  if not (finite(a.d) and finite(b.d)) then
    E.raise("ERROR", "interval out of range") -- flatql's intervals are finite
  end
  if a.k == "timestamptz" then
    a, b = M.cast(a, "timestamp"), M.cast(b, "timestamp") -- their local times
  end
  local y1, m1, d1 = M.civil(a.d)
  local y2, m2, d2 = M.civil(b.d)
  local us = a.us - b.us
  local mday, mon, year = d1 - d2, m1 - m2, y1 - y2
  local before = a.d < b.d or (a.d == b.d and a.us < b.us)
  if before then
    us, mday, mon, year = -us, -mday, -mon, -year
  end
  if us < 0 then
    -- the time's borrow: whole days, as the loops over usec, sec, min, hour do
    us, mday = us + US_DAY, mday - 1
  end
  while mday < 0 do
    if before then
      mday = mday + M.days_in_month(y1, m1)
    else
      mday = mday + M.days_in_month(y2, m2)
    end
    mon = mon - 1
  end
  while mon < 0 do
    mon, year = mon + 12, year - 1
  end
  if before then
    us, mday, mon, year = -us, -mday, -mon, -year
  end
  return M.interval(year * 12 + mon, mday, us)
end

---justify_days, justify_hours, justify_interval (interval_justify_*): 30 days a month, 24
---hours a day, the fields then of one sign.
function M.justify(what, v)
  if getmetatable(v) ~= DT_MT or v.k ~= "interval" then
    local name = type(v) == "string" and "unknown" or T.type_name(v)
    if type(v) == "string" then
      v = M.parse_interval(v)
    else
      E.raise("ERROR", "function justify_%s(%s) does not exist", what, name)
    end
  end
  local m, d, us = v.m, v.d, v.us
  if what == "interval" and ((d > 0 and us > 0) or (d < 0 and us < 0)) then
    local wm = cdiv(d, 30)
    d, m = d - wm * 30, m + wm
  end
  if what ~= "days" then
    local wd = cdiv(us, US_DAY)
    us, d = us - wd * US_DAY, d + wd
  end
  if what ~= "hours" then
    local wm = cdiv(d, 30)
    d, m = d - wm * 30, m + wm
    if what == "interval" then
      if m > 0 and (d < 0 or (d == 0 and us < 0)) then
        d, m = d + 30, m - 1
      elseif m < 0 and (d > 0 or (d == 0 and us > 0)) then
        d, m = d - 30, m + 1
      end
    elseif m > 0 and d < 0 then
      d, m = d + 30, m - 1
    elseif m < 0 and d > 0 then
      d, m = d - 30, m + 1
    end
  end
  if what ~= "days" then
    if d > 0 and us < 0 then
      us, d = us + US_DAY, d - 1
    elseif d < 0 and us > 0 then
      us, d = us - US_DAY, d + 1
    end
  end
  return M.interval(m, d, us)
end

-- A whole number argument (an int32 of PostgreSQL's), or an error.
local function int_arg(fname, x)
  local n = num(x)
  if n == nil or n ~= floor(n) then
    E.raise("ERROR", "function %s(%s) does not exist", fname, T.type_name(x))
  end
  if n > INT32 or n < -INT32 - 1 then
    E.raise("ERROR", "integer out of range")
  end
  return n
end

local function sec_arg(fname, x)
  local n = num(x)
  if n == nil then
    E.raise("ERROR", "function %s(%s) does not exist", fname, T.type_name(x))
  end
  return n
end

-- %g of C, for the seconds in make_time's message.
local function g(x)
  local s = format("%g", x)
  if x >= 0 and x < 10 and not s:find("e") then
    s = "0" .. s
  end
  return s
end

-- A date's day number from make_date's fields (a negative year BC), or its error.
local function make_day(y, m, d)
  local text = format("%d-%02d-%02d", y, m, d)
  if y == 0 or m < 1 or m > 12 or d < 1 then
    E.raise("ERROR", "date field value out of range: %s", text)
  end
  local py = y < 0 and y + 1 or y -- 1 BC is year 0
  if d > M.days_in_month(py, m) then
    E.raise("ERROR", "date field value out of range: %s", text)
  end
  local day = M.days(py, m, d)
  if day < DAY_MIN or day > DATE_MAX then
    E.raise("ERROR", "date out of range: %s", text)
  end
  return day
end

-- The microseconds of make_time's fields (float_time_overflows), or nil when out of range.
local function make_us(h, mi, sec)
  if h < 0 or h > 24 or mi < 0 or mi >= 60 or sec ~= sec then
    return nil
  end
  local s = rint(sec * US_SEC)
  if s < 0 or s > 60 * US_SEC then
    return nil
  end
  local us = (h * 60 + mi) * US_MIN + s
  if us > US_DAY then
    return nil
  end
  return us
end

function M.make_date(y, m, d)
  return M.date(make_day(int_arg("make_date", y), int_arg("make_date", m), int_arg("make_date", d)))
end

function M.make_time(h, mi, sec)
  h, mi, sec = int_arg("make_time", h), int_arg("make_time", mi), sec_arg("make_time", sec)
  local us = make_us(h, mi, sec)
  if not us then
    E.raise("ERROR", "time field value out of range: %d:%02d:%s", h, mi, g(sec))
  end
  return M.time(us)
end

---make_timestamp(y, m, d, h, mi, sec) (make_timestamp_internal), and make_timestamptz
---with an optional zone (its fields the local time there, else in the session's).
function M.make_timestamp(kind, y, m, d, h, mi, sec, zone)
  local fname = "make_" .. kind
  y, m, d = int_arg(fname, y), int_arg(fname, m), int_arg(fname, d)
  h, mi, sec = int_arg(fname, h), int_arg(fname, mi), sec_arg(fname, sec)
  local day = make_day(y, m, d)
  local us = make_us(h, mi, sec)
  if not us then
    E.raise("ERROR", "time field value out of range: %d:%02d:%s", h, mi, g(sec))
  end
  if kind == "timestamptz" then
    us = us - (zone ~= nil and M.zone_east(zone) or T.east) * US_SEC
  end
  local carry = floor(us / US_DAY)
  day, us = day + carry, us - carry * US_DAY
  if day < DAY_MIN or day > TS_MAX then
    E.raise("ERROR", "timestamp out of range: %d-%02d-%02d %d:%02d:%s", y, m, d, h, mi, g(sec))
  end
  return stamp(kind, day, us)
end

---make_interval(years, months, weeks, days, hours, mins, secs), each 0 when left out.
function M.make_interval(...)
  local a = { ... }
  local v = {}
  for i = 1, 6 do
    v[i] = a[i] == nil and 0 or int_arg("make_interval", a[i])
  end
  local secs = a[7] == nil and 0 or sec_arg("make_interval", a[7])
  if secs ~= secs or secs == huge or secs == -huge then
    E.raise("ERROR", "interval out of range")
  end
  local m, d = v[1] * 12 + v[2], v[3] * 7 + v[4]
  return M.interval(m, d, v[5] * US_HOUR + v[6] * US_MIN + rint(secs * US_SEC))
end

---The offset east of UTC, in seconds, of a zone AT TIME ZONE takes (DecodeTimezoneName):
---UTC, GMT, Z, Zulu, UT; a POSIX time zone of a fixed offset (its sign west of Greenwich:
---'+08' is UTC-8, 'UTC-8' UTC+8); an interval (ISO's sign: INTERVAL '+08:00' is UTC+8).
---A zone's name is "not recognized": flatql has no time zone database.
function M.zone_east(zone)
  if getmetatable(zone) == DT_MT then
    if zone.k ~= "interval" then
      E.raise("ERROR", "function timezone(%s, ...) does not exist", T.type_name(zone))
    end
    if zone.m ~= 0 or zone.d ~= 0 then
      E.raise("ERROR", 'interval time zone "%s" must not include months or days', zone.s)
    end
    return cdiv(zone.us, US_SEC)
  elseif type(zone) ~= "string" then
    E.raise("ERROR", "function timezone(%s, ...) does not exist", T.type_name(zone))
  end
  local low = zone:lower()
  if low == "utc" or low == "gmt" or low == "z" or low == "zulu" or low == "ut" then
    return 0
  end
  -- POSIX: STD (letters, or <...>, or none) and an offset [+-]hh[:mm[:ss]], nothing else
  local rest = zone:match("^<[^>]*>(.*)$") or zone:match("^[^%d,+-]*(.*)$")
  local sign, h, tail = rest:match("^([+-]?)(%d%d?)(.*)$")
  local mi, s = 0, 0
  if h and tail ~= "" then
    local m2, t2 = tail:match("^:(%d%d)(.*)$")
    if m2 then
      mi, tail = tonumber(m2) or 0, t2
      local s2, t3 = tail:match("^:(%d%d)(.*)$")
      if s2 then
        s, tail = tonumber(s2) or 0, t3
      end
    end
  end
  h = tonumber(h)
  if not h or tail ~= "" or h > 167 or mi > 59 or s > 60 then
    E.raise("ERROR", 'time zone "%s" not recognized', zone)
  end
  local west = (h * 60 + mi) * 60 + s
  return sign == "-" and west or -west
end

---x AT TIME ZONE zone (timestamp_zone, timestamptz_zone): a timestamp's local time in the
---zone to a timestamptz, a timestamptz to the zone's local time (a timestamp); a date or
---text is a timestamptz; a timetz (a time is one in the session's zone) to the same time in the
---zone. AT LOCAL (zone nil): the session's zone.
function M.at_zone(v, zone)
  v = point(v, "timezone(text, %s)")
  local east = zone == nil and T.east or M.zone_east(zone)
  if v.k == "date" then
    v = M.cast(v, "timestamptz")
  end
  if v.k == "timestamp" then
    if not finite(v.d) then
      return stamp("timestamptz", v.d, 0)
    end
    return stamp("timestamptz", v.d, v.us - east * US_SEC)
  elseif v.k == "timestamptz" then
    if not finite(v.d) then
      return stamp("timestamp", v.d, 0)
    end
    return stamp("timestamp", v.d, v.us + east * US_SEC)
  elseif v.k == "time" or v.k == "timetz" then
    v = M.cast(v, "timetz")
    return M.timetz((utc_us(v) + east * US_SEC) % US_DAY, east)
  end
  E.raise("ERROR", "function timezone(text, %s) does not exist", T.type_name(v))
end

---The text SQLite's date functions read for a value: ISO 8601 with its offset.
function M.sqlite_text(v)
  if v.k == "timestamptz" then
    return (text_of(v, false):gsub("%+00$", "+00:00"))
  elseif v.k == "timetz" then
    return text_of(v, true)
  end
  return v.s
end

---The offset SET TIME ZONE gives the session, in seconds east of UTC: an interval or a text as
---AT TIME ZONE takes, or a number of hours (PostgreSQL's); within 14 hours (9075-2 19.4 GR 1).
---A text's offset with a colon has POSIX's sign ('+08:00' is west), as AT TIME ZONE's.
---@param v any
---@return integer
function M.session_east(v)
  local east
  local hours = type(v) == "string" and v:find("^%s*[+-]?%d*%.?%d*$") and tonumber(v)
  if hours then
    v = T.real(hours) -- (a text that is a number: hours too, its sign ISO's)
  end
  if type(v) == "number" or T.is_real(v) or T.is_decimal(v) then
    local h = type(v) == "number" and v or v.n
    east = trunc(h * 3600)
  elseif v ~= T.NULL then
    east = M.zone_east(v)
  end
  if not east or east ~= east or east > 14 * 3600 or east < -14 * 3600 then
    E.raise(
      "ERROR",
      'time zone displacement out of range: "%s"',
      v == T.NULL and "NULL" or T.totext(v)
    )
  end
  return east
end

return M
