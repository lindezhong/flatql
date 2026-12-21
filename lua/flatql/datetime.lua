-- Dates and times as values (PostgreSQL's date.c, timestamp.c, datetime.c, with no time
-- zone database): DATE, TIME, TIMESTAMP, TIMESTAMPTZ and INTERVAL. A value is a table of
-- T.DATETIME_MT with its kind (k), its text as PostgreSQL gives it (s: DateStyle ISO,
-- IntervalStyle postgres, the session's time zone UTC) and its exact fields:
--   date          d (days since 1970-01-01, proleptic Gregorian; +-math.huge: infinity)
--   time          us (microseconds of the day, 0 to 86400000000)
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

-- The text of a value: PostgreSQL's (ISO), or xsd: what its JSON gives (T between the date
-- and the time, an offset +00:00), as files hold it.
local function text_of(v, xsd)
  local k = v.k
  if k == "time" then
    return time_text(v.us)
  elseif k == "interval" then
    return M.interval_text(v.m, v.d, v.us)
  elseif v.d == huge or v.d == -huge then
    return infinite(v.d)
  end
  local date, bc = day_text(v.d)
  local s = date
  if k ~= "date" then
    s = s .. (xsd and "T" or " ") .. time_text(v.us)
    if k == "timestamptz" then
      s = s .. (xsd and "+00:00" or "+00")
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
  v.s = text_of(v, false)
  return setmetatable(v, DT_MT)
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
-- (PostgreSQL's date_cmp_timestamp, timestamp_cmp_timestamptz in the session's zone, UTC);
-- time; interval.
local CLASS = { date = 5, timestamp = 5, timestamptz = 5, time = 6, interval = 7 }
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
    local h, mi, tail = rest:match("^(%d%d?):(%d%d)(.*)$")
    if h then
      local sec, frac, tail2 = tail:match("^:(%d%d)%.?(%d*)(.*)$")
      if sec then
        tail = tail2
      end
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

---A value of a kind from its text (date_in, time_in, timestamp_in, timestamptz_in,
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
    if kind == "time" then
      if sp ~= "allballs" then
        bad(kind, s)
      end
      return M.time(0)
    elseif sp == "allballs" then
      bad(kind, s)
    end
    local d = sp == "epoch" and 0 or (sp == "infinity" and huge or -huge)
    if kind == "date" then
      return M.date(d)
    end
    return stamp(kind, d, 0)
  end
  if kind == "time" then
    if r.h == nil then
      bad(kind, s)
    end
    return M.time(us_of(r, s))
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
  if kind == "timestamptz" and r.zone then
    us = us - r.zone * US_SEC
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
  for w in names:gmatch("%S+") do
    UNITS[w] = { field, n }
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

---An interval from its text (interval_in, DecodeInterval and DecodeISO8601Interval):
---numbers with units ("1 year 2 mons", "1.5 hours", "3d"), a time ("-01:30:00"), "@"
---first and "ago" last as PostgreSQL's verbose style, or ISO 8601's "P1Y2M3DT4H"; a number
---alone is seconds, or the qualifier's smallest field. range: { from, to } of INTERVAL
---'...' DAY TO SECOND; the value then keeps no field below to.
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
    local i, any = 1, false
    while i <= #t do
      local j = t:match("^%s+()", i)
      if j then
        i = j
      end
      if i > #t then
        break
      end
      -- a time: [+-]h:m[:s[.f]]
      local sign, h, mi, rest = t:match("^([+-]?)(%d+):(%d+)()", i)
      if sign then
        local sec, frac, k2 = t:match("^:(%d+)%.?(%d*)()", rest)
        local k = k2 or rest
        local hv, mv, sv = tonumber(h), tonumber(mi), tonumber(sec) or 0
        if range and range.from == "minute" and not sec then
          hv, mv, sv = 0, hv, mv -- MINUTE TO SECOND: m:s
        end
        if mv > 59 or sv > 59 then
          E.raise("ERROR", 'interval field value out of range: "%s"', s)
        end
        local us = hv * US_HOUR + mv * US_MIN + sv * US_SEC + fraction(frac)
        acc.us = acc.us + (sign == "-" and -us or us)
        i, any = k, true
      else
        local sg, int, frac, k1 = t:match("^([+-]?)(%d*)%.?(%d*)()", i)
        if int == "" and frac == "" then
          bad("interval", s)
        end
        local word, k3 = t:match("^%s*(%a+)()", k1)
        local u
        if word then
          u = UNITS[word]
          if not u then
            bad("interval", s)
          end
          i = k3
        else
          -- no unit: seconds, or the qualifier's smallest field (DecodeInterval
          -- DTK_NUMBER)
          u = range and QUNIT[range.to or range.from] or UNITS.second
          i = k1
        end
        local w, f = number(sg, int, frac)
        add(acc, u, w, f)
        any = true
      end
      if i <= #t and not t:find("^%s", i) and not t:find("^[+-]", i) then
        bad("interval", s)
      end
    end
    if not any then
      bad("interval", s)
    end
    if ago then
      acc.m, acc.d, acc.us = -acc.m, -acc.d, -acc.us
    end
  end
  if range then
    -- AdjustIntervalForTypmod: no field below the qualifier's smallest.
    local low = ORDER[range.to or range.from]
    if low <= 1 then
      acc.m, acc.d, acc.us = trunc(acc.m / 12) * 12, 0, 0
    elseif low == 2 then
      acc.d, acc.us = 0, 0
    elseif low == 3 then
      acc.us = 0
    elseif low == 4 then
      acc.us = trunc(acc.us / US_HOUR) * US_HOUR
    elseif low == 5 then
      acc.us = trunc(acc.us / US_MIN) * US_MIN
    end
  end
  return M.interval(acc.m, acc.d, acc.us)
end

-- Conversions ---------------------------------------------------------------------------

---A value converted to another kind as CAST does (PostgreSQL's casts between them): text
---is read; date <-> timestamp(tz) <-> time, time <-> interval; else "cannot cast type x to
---y".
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
  if from == "date" and (kind == "timestamp" or kind == "timestamptz") then
    return stamp(kind, v.d, 0)
  elseif (from == "timestamp" or from == "timestamptz") and kind == "date" then
    return M.date(v.d)
  elseif (from == "timestamp" or from == "timestamptz") and kind == "time" then
    if v.d == huge or v.d == -huge then
      return M.time(0)
    end
    return M.time(v.us)
  elseif
    (from == "timestamp" and kind == "timestamptz")
    or (from == "timestamptz" and kind == "timestamp")
  then
    return stamp(kind, v.d, v.us) -- the session's zone is UTC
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
---its kind; text it reads as; a date as a timestamp; a timestamp as one with a zone and
---back.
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
---infinite one stays so. sign -1: minus.
local function plus_interval(v, iv, sign)
  if not finite(v.d) then
    return v
  end
  local d, us = v.d, v.us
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
  us = us + iv.us * sign
  local carry = floor(us / US_DAY)
  return stamp(v.k, d + carry, us - carry * US_DAY)
end

-- A time plus microseconds, in the day (time_pl_interval: around midnight).
local function time_plus(v, us)
  return M.time((v.us + us) % US_DAY)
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
  elseif T.is_real(x) then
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
---timestamp.c): date +- integer, date - date (an integer), date + time, a point in time
---+- interval, timestamp - timestamp (an interval, its hours justified), time - time,
---interval +- interval, interval * / number. A date beside a timestamp is one; a timestamp
---beside a timestamptz is one in UTC.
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
      -- a date beside a timestamp is one (date2timestamp); a timestamp beside a
      -- timestamptz one in UTC
      if ka == "date" and (kb == "timestamp" or kb == "timestamptz") then
        a, ka = stamp(kb, a.d, 0), kb
      elseif kb == "date" and (ka == "timestamp" or ka == "timestamptz") then
        b, kb = stamp(ka, b.d, 0), ka
      elseif ka == "timestamp" and kb == "timestamptz" then
        a, ka = stamp(kb, a.d, a.us), kb
      elseif ka == "timestamptz" and kb == "timestamp" then
        b, kb = stamp(ka, b.d, b.us), ka
      end
      if kb == "interval" then
        if ka == "interval" then
          return add_intervals(a, b, sign)
        elseif ka == "date" then
          return plus_interval(stamp("timestamp", a.d, 0), b, sign)
        elseif ka == "time" then
          return time_plus(a, sign * b.us)
        end
        return plus_interval(a, b, sign)
      elseif ka == "interval" and op == "+" then
        return M.arith("+", b, a)
      elseif op == "+" and ka == "date" and kb == "time" then
        return stamp("timestamp", a.d, b.us)
      elseif op == "+" and ka == "time" and kb == "date" then
        return stamp("timestamp", b.d, a.us)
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

---The text SQLite's date functions read for a value: ISO 8601 with its offset.
function M.sqlite_text(v)
  if v.k == "timestamptz" then
    return v.s:gsub("%+00$", "+00:00")
  end
  return v.s
end

return M
