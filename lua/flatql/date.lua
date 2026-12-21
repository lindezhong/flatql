-- Dates and times: SQLite's date.c. A date is a DateTime table with the same fields as
-- SQLite's struct (date.c:66): iJD (the julian day times 86400000, an integer), Y M D,
-- h m s, tz and the valid* / rawS / isError / useSubsec / isUtc / isLocal flags. Integer
-- arithmetic follows C (division truncates toward zero); every value fits a double exactly
-- (iJD is at most 464269060799999).
local printf = require("flatql.printf")
local T = require("flatql.types")

local M = {}

local byte, sub, lower, format = string.byte, string.sub, string.lower, string.format
local floor, fmod = math.floor, math.fmod

local function trunc(x)
  if x >= 0 then
    return floor(x)
  end
  return -floor(-x)
end

-- C's a / b and a % b for integers.
local function idiv(a, b)
  return (a - fmod(a, b)) / b
end

-- sqlite3Isspace and sqlite3Isdigit, on a byte (nil past the end).
local function isspace(c)
  return c == 32 or (c ~= nil and c >= 9 and c <= 13)
end
local function isdigit(c)
  return c ~= nil and c >= 48 and c <= 57
end

-- The fields of a DateTime and their zero values (datetimeError clears them all).
local ZERO = {
  iJD = 0,
  Y = 0,
  M = 0,
  D = 0,
  h = 0,
  m = 0,
  tz = 0,
  s = 0,
  validJD = false,
  validYMD = false,
  validHMS = false,
  nFloor = 0,
  rawS = false,
  isError = false,
  useSubsec = false,
  isUtc = false,
  isLocal = false,
}

local function new()
  local p = {}
  for k, v in pairs(ZERO) do
    p[k] = v
  end
  return p
end

local function copy(p)
  local x = {}
  for k, v in pairs(p) do
    x[k] = v
  end
  return x
end

-- datetimeError (date.c:255).
local function datetime_error(p)
  for k, v in pairs(ZERO) do
    p[k] = v
  end
  p.isError = true
end

-- getDigits (date.c:112): the integers of z from byte i as fmt says, four characters an
-- integer (digits, minimum, maximum a..f, separator), the last one three. Returns how many
-- were converted and their values.
local MAX = { a = 12, b = 14, c = 24, d = 31, e = 59, f = 14712 }
local function get_digits(z, i, fmt)
  local vals, cnt, k = {}, 0, 1
  while true do
    local n = byte(fmt, k) - 48
    local min = byte(fmt, k + 1) - 48
    local max = MAX[sub(fmt, k + 2, k + 2)]
    local nextc = byte(fmt, k + 3)
    local val = 0
    for _ = 1, n do
      local c = byte(z, i)
      if not isdigit(c) then
        return cnt, vals
      end
      val = val * 10 + c - 48
      i = i + 1
    end
    if val < min or val > max or (nextc ~= nil and nextc ~= byte(z, i)) then
      return cnt, vals
    end
    cnt = cnt + 1
    vals[cnt] = val
    i = i + 1
    k = k + 4
    if nextc == nil then
      return cnt, vals
    end
  end
end

-- parseTimezone (date.c:166): (+/-)HH:MM or Z after a time, from byte i; true on an error.
local function parse_timezone(z, i, p)
  while isspace(byte(z, i)) do
    i = i + 1
  end
  p.tz = 0
  local c = byte(z, i)
  local sgn
  if c == 45 then -- -
    sgn = -1
  elseif c == 43 then -- +
    sgn = 1
  elseif c == 90 or c == 122 then -- Z z
    i = i + 1
    p.isLocal = false
    p.isUtc = true
  else
    return c ~= nil
  end
  if sgn then
    i = i + 1
    local cnt, v = get_digits(z, i, "20b:20e")
    if cnt ~= 2 then
      return true
    end
    i = i + 5
    p.tz = sgn * (v[2] + v[1] * 60)
    if p.tz == 0 then
      p.isLocal = false
      p.isUtc = true
    end
  end
  while isspace(byte(z, i)) do
    i = i + 1
  end
  return byte(z, i) ~= nil
end

-- parseHhMmSs (date.c:207): HH:MM, HH:MM:SS or HH:MM:SS.FFFF from byte i; true on an error.
local function parse_hhmmss(z, i, p, allow_tz)
  local cnt, v = get_digits(z, i, "20c:20e")
  if cnt ~= 2 then
    return true
  end
  local h, m, s = v[1], v[2], 0
  local ms = 0.0
  i = i + 5
  if byte(z, i) == 58 then -- :
    i = i + 1
    cnt, v = get_digits(z, i, "20e")
    if cnt ~= 1 then
      return true
    end
    s = v[1]
    i = i + 2
    if byte(z, i) == 46 and isdigit(byte(z, i + 1)) then
      local scale = 1.0
      i = i + 1
      while isdigit(byte(z, i)) do
        ms = ms * 10.0 + byte(z, i) - 48
        scale = scale * 10.0
        i = i + 1
      end
      ms = ms / scale
      -- Truncated, against sub-millisecond rounding (date.c:236).
      if ms > 0.999 then
        ms = 0.999
      end
    end
  end
  if h == 24 and (m ~= 0 or s ~= 0 or ms ~= 0.0) then
    return true
  end
  p.validJD = false
  p.rawS = false
  p.validHMS = true
  p.h, p.m, p.s = h, m, s + ms
  if not allow_tz then
    while isspace(byte(z, i)) do
      i = i + 1
    end
    if byte(z, i) ~= nil then
      return true
    end
  end
  return parse_timezone(z, i, p)
end

-- computeJD (date.c:266): YYYY-MM-DD HH:MM:SS to the julian day (Meeus page 61).
local function compute_jd(p)
  if p.validJD then
    return
  end
  local Y, Mo, D
  if p.validYMD then
    Y, Mo, D = p.Y, p.M, p.D
  else
    Y, Mo, D = 2000, 1, 1 -- no date: 2000-01-01
    if p.validHMS and p.h == 24 then
      p.h = 0
      D = 2
    end
  end
  if Y < -4713 or Y > 9999 or p.rawS then
    datetime_error(p)
    return
  end
  if Mo <= 2 then
    Y = Y - 1
    Mo = Mo + 12
  end
  local A = idiv(Y + 4800, 100)
  local B = 38 - A + idiv(A, 4)
  local X1 = idiv(36525 * (Y + 4716), 100)
  local X2 = idiv(306001 * (Mo + 1), 10000)
  p.iJD = trunc((X1 + X2 + D + B - 1524.5) * 86400000)
  p.validJD = true
  if p.validHMS then
    p.iJD = p.iJD + p.h * 3600000 + p.m * 60000 + trunc(p.s * 1000 + 0.5)
    if p.tz ~= 0 then
      p.iJD = p.iJD - p.tz * 60000
      p.validYMD = false
      p.validHMS = false
      p.tz = 0
      p.isUtc = true
      p.isLocal = false
    end
  end
end

-- daysOfMonth (date.c:313).
local function days_of_month(Y, Mo)
  if Mo == 2 then
    if Y % 4 == 0 and (Y % 100 ~= 0 or Y % 400 == 0) then
      return 29
    end
    return 28
  elseif Mo == 4 or Mo == 6 or Mo == 9 or Mo == 11 then
    return 30
  end
  return 31
end

-- computeFloor (date.c:331): the days past the end of the month, for "floor".
local function compute_floor(p)
  local mx = days_of_month(p.Y, p.M)
  p.nFloor = p.D > mx and p.D - mx or 0
end

-- parseYyyyMmDd (date.c:352): YYYY-MM-DD [HH:MM[:SS[.FFF]]]; true on an error.
local function parse_yyyymmdd(z, p)
  local i, neg = 1, false
  if byte(z, 1) == 45 then
    i, neg = 2, true
  end
  local cnt, v = get_digits(z, i, "40f-21a-21d")
  if cnt ~= 3 then
    return true
  end
  local Y, Mo, D = v[1], v[2], v[3]
  if neg then
    Y = -Y
  end
  i = i + 10
  while isspace(byte(z, i)) or byte(z, i) == 84 do -- T
    i = i + 1
  end
  if not parse_hhmmss(z, i, p, true) then
    if p.h == 24 then
      local mx = days_of_month(Y, Mo)
      p.h = 0
      D = D + 1
      if D > mx then
        D = D - mx
        Mo = Mo + 1
        if Mo > 12 then
          Mo = 1
          Y = Y + 1
        end
      end
    end
  elseif byte(z, i) == nil then
    p.validHMS = false
  else
    return true
  end
  p.validJD = false
  p.validYMD = true
  p.Y, p.M, p.D = Y, Mo, D
  compute_floor(p)
  if p.tz ~= 0 then
    compute_jd(p)
  end
  return false
end

local function clear_ymd_hms_tz(p)
  p.validYMD = false
  p.validHMS = false
  p.tz = 0
end

-- The clock: milliseconds since 1970 (sqlite3OsCurrentTimeInt64, less the julian day of
-- 1970); milliseconds with the ffi backend, else os.time()'s seconds.
function M.clock()
  return require("flatql.fs").clock()
end

-- 1970-01-01 as iJD.
local UNIX_JD = 210866760000000

-- sqlite3NotPureFunc (vdbeapi.c): the current time, local time or UTC are not allowed
-- where the result must not change (a CHECK constraint): ctx.not_pure raises there.
local function not_pure(ctx)
  if ctx.not_pure then
    ctx.not_pure()
  end
end

-- setDateTimeToCurrent (date.c:406): now is the statement's time (ctx.now(), milliseconds
-- since 1970), the same for all of a statement (sqlite3StmtCurrentTime).
local function set_now(ctx, p)
  p.iJD = ctx.now() + UNIX_JD
  if p.iJD > 0 then
    p.validJD = true
    p.isUtc = true
    p.isLocal = false
    clear_ymd_hms_tz(p)
    return false
  end
  return true
end

-- setRawDateNumber (date.c:425): a number, a julian day or seconds since 1970.
local function set_raw_number(p, r)
  p.s = r
  p.rawS = true
  if r >= 0.0 and r < 5373484.5 then
    p.iJD = trunc(r * 86400000.0 + 0.5)
    p.validJD = true
  end
end

local function iequal(a, b)
  return #a == #b and lower(a) == b
end

-- sqlite3AtoF(z) > 0: the whole of z (but whitespace) is a number.
local function atof(z)
  local r, full = T.atof(z)
  return full and r or nil
end

-- parseDateOrTime (date.c:450): true on an error.
local function parse_date_or_time(ctx, z, p)
  if not parse_yyyymmdd(z, p) then
    return false
  elseif not parse_hhmmss(z, 1, p, true) then
    return false
  elseif iequal(z, "now") then
    not_pure(ctx)
    return set_now(ctx, p)
  end
  local r = atof(z)
  if r then
    set_raw_number(p, r)
    return false
  elseif iequal(z, "subsec") or iequal(z, "subsecond") then
    not_pure(ctx)
    p.useSubsec = true
    return set_now(ctx, p)
  end
  return true
end

-- validJulianDay (date.c:488): 9999-12-31 23:59:59.999 at most.
local function valid_jd(iJD)
  return iJD >= 0 and iJD <= 464269060799999
end

-- computeYMD (date.c:495).
local function compute_ymd(p)
  if p.validYMD then
    return
  end
  if not p.validJD then
    p.Y, p.M, p.D = 2000, 1, 1
  elseif not valid_jd(p.iJD) then
    datetime_error(p)
    return
  else
    local Z = idiv(p.iJD + 43200000, 86400000)
    local alpha = trunc((Z + 32044.75) / 36524.25) - 52
    local A = Z + 1 + alpha - idiv(alpha + 100, 4) + 25
    local B = A + 1524
    local C = trunc((B - 122.1) / 365.25)
    local D = idiv(36525 * (C % 32768), 100)
    local E = trunc((B - D) / 30.6001)
    local X1 = trunc(30.6001 * E)
    p.D = B - D - X1
    p.M = E < 14 and E - 1 or E - 13
    p.Y = p.M > 2 and C - 4716 or C - 4715
  end
  p.validYMD = true
end

-- computeHMS (date.c:524).
local function compute_hms(p)
  if p.validHMS then
    return
  end
  compute_jd(p)
  local day_ms = fmod(p.iJD + 43200000, 86400000)
  p.s = fmod(day_ms, 60000) / 1000.0
  local day_min = idiv(day_ms, 60000)
  p.m = fmod(day_min, 60)
  p.h = idiv(day_min, 60)
  p.rawS = false
  p.validHMS = true
end

local function compute_ymd_hms(p)
  compute_ymd(p)
  compute_hms(p)
end

-- toLocaltime (date.c:638): a UTC time to local time, by os.date (localtime). Outside 1970
-- to 2037 the year is moved to one of 2000..2003 with the same leap years and back.
local function to_localtime(p)
  compute_jd(p)
  if not valid_jd(p.iJD) then
    datetime_error(p)
    return
  end
  local t, year_diff
  if p.iJD < 2108667600 * 100000 or p.iJD > 2130141456 * 100000 then
    local x = copy(p)
    compute_ymd_hms(x)
    year_diff = (2000 + fmod(x.Y, 4)) - x.Y
    x.Y = x.Y + year_diff
    x.validJD = false
    compute_jd(x)
    t = idiv(x.iJD, 1000) - 21086676 * 10000
  else
    year_diff = 0
    t = idiv(p.iJD, 1000) - 21086676 * 10000
  end
  local ok, tm = pcall(os.date, "*t", t)
  if not ok or type(tm) ~= "table" then
    require("flatql.error").raise("ERROR", "local time unavailable")
  end
  ---@cast tm osdate
  p.Y = tm.year - year_diff
  p.M = tm.month
  p.D = tm.day
  p.h = tm.hour
  p.m = tm.min
  p.s = tm.sec + fmod(p.iJD, 1000) * 0.001
  p.validYMD = true
  p.validHMS = true
  p.validJD = false
  p.rawS = false
  p.tz = 0
  p.isError = false
end

-- The "NNN days" modifiers (date.c:702): the name, the largest NNN (a C float) and the
-- seconds of one.
local XFORM = {
  { "second", 464269992787968.0, 1.0 },
  { "minute", 7737900007424.0, 60.0 },
  { "hour", 128969998336.0, 3600.0 },
  { "day", 5373485.0, 86400.0 },
  { "month", 176546.0, 2592000.0 },
  { "year", 14713.0, 31536000.0 },
}

-- autoAdjustDate (date.c:721).
local function auto_adjust(p)
  if not p.rawS or p.validJD then
    p.rawS = false
  elseif p.s >= -21086676 * 10000 and p.s <= 25340230 * 10000 + 799 then
    local r = p.s * 1000.0 + 210866760000000.0
    clear_ymd_hms_tz(p)
    p.iJD = trunc(r + 0.5)
    p.validJD = true
    p.rawS = false
  end
end

-- Normalize a month after adding to it (date.c:1083).
local function carry_month(p)
  local x = p.M > 0 and idiv(p.M - 1, 12) or idiv(p.M - 12, 12)
  p.Y = p.Y + x
  p.M = p.M - x * 12
end

-- The modifiers that are a number: NNN units, +/-HH:MM:SS.FFF, +/-YYYY-MM-DD [HH:MM]
-- (date.c:1031). true on an error.
local function numeric_modifier(z, p)
  local z0 = byte(z, 1)
  local n = 1 -- 0-based index of the end of the number, as in C
  while true do
    local c = byte(z, n + 1)
    if c == nil or c == 58 or isspace(c) then
      break
    end
    if c == 45 then
      if n == 5 and get_digits(z, 2, "40f") == 1 then
        break
      end
      if n == 6 and get_digits(z, 2, "50f") == 1 then
        break
      end
    end
    n = n + 1
  end
  local r = atof(sub(z, 1, n))
  if not r then
    return true
  end
  local o = 0 -- z[k] in C is byte(z, o + k + 1)
  local z2, n2 = 0, n -- z2 and n in C, for the HH:MM part
  if byte(z, n + 1) == 45 then
    -- (+|-)YYYY-MM-DD [HH:MM]: MM 0..11, DD 0..30.
    if z0 ~= 43 and z0 ~= 45 then
      return true
    end
    local cnt, v
    if n == 5 then
      cnt, v = get_digits(z, 2, "40f-20a-20d")
    else
      cnt, v = get_digits(z, 2, "50f-20a-20d")
      o = 1
    end
    if cnt ~= 3 then
      return true
    end
    local Y, Mo, D = v[1], v[2], v[3]
    if Mo >= 12 or D >= 31 then
      return true
    end
    compute_ymd_hms(p)
    p.validJD = false
    if z0 == 45 then
      p.Y = p.Y - Y
      p.M = p.M - Mo
      D = -D
    else
      p.Y = p.Y + Y
      p.M = p.M + Mo
    end
    carry_month(p)
    compute_floor(p)
    compute_jd(p)
    p.validHMS = false
    p.validYMD = false
    p.iJD = p.iJD + D * 86400000
    local c11 = byte(z, o + 12)
    if c11 == nil then
      return false
    end
    if isspace(c11) and get_digits(z, o + 13, "20c:20e") == 2 then
      z2, n2 = o + 12, 2
    else
      return true
    end
  end
  if byte(z, z2 + n2 + 1) == 58 then
    -- (+|-)HH:MM[:SS[.FFF]] adds or subtracts that time.
    local time_only = z2 == 0
    local i = z2 + 1
    if not isdigit(byte(z, i)) then
      i = i + 1
    end
    local tx = new()
    if parse_hhmmss(z, i, tx, false) then
      return true
    end
    local is24 = tx.h == 24
    compute_jd(tx)
    tx.iJD = tx.iJD - 43200000
    local day = idiv(tx.iJD, 86400000)
    tx.iJD = tx.iJD - day * 86400000
    if is24 then
      tx.iJD = tx.iJD + 86400000
    end
    if z0 == 45 then
      tx.iJD = -tx.iJD
    end
    compute_jd(p)
    clear_ymd_hms_tz(p)
    p.iJD = p.iJD + tx.iJD
    if time_only then
      p.nFloor = 0
    end
    return false
  end
  -- NNN units.
  local i = n + 1
  while isspace(byte(z, i)) do
    i = i + 1
  end
  local unit = sub(z, i)
  local len = #unit
  if len < 3 or len > 10 then
    return true
  end
  if lower(sub(unit, len)) == "s" then
    len = len - 1
  end
  unit = lower(sub(unit, 1, len))
  compute_jd(p)
  local rounder = r < 0 and -0.5 or 0.5
  p.nFloor = 0
  local rc = true
  for k, x in ipairs(XFORM) do
    if x[1] == unit and r > -x[2] and r < x[2] then
      if k == 5 then -- months
        compute_ymd_hms(p)
        p.M = p.M + trunc(r)
        carry_month(p)
        compute_floor(p)
        p.validJD = false
        r = r - trunc(r)
      elseif k == 6 then -- years
        compute_ymd_hms(p)
        p.Y = p.Y + trunc(r)
        compute_floor(p)
        p.validJD = false
        r = r - trunc(r)
      end
      compute_jd(p)
      p.iJD = p.iJD + trunc(r * 1000.0 * x[3] + rounder)
      rc = false
      break
    end
  end
  clear_ymd_hms_tz(p)
  return rc
end

-- parseModifier (date.c:765): apply modifier z, the idx-th argument; true on an error.
local function parse_modifier(z, p, idx)
  local lz = lower(z)
  local c = sub(lz, 1, 1)
  if c == "a" then
    if lz == "auto" then
      if idx > 1 then
        return true
      end
      auto_adjust(p)
      return false
    end
  elseif c == "c" then
    if lz == "ceiling" then
      compute_jd(p)
      clear_ymd_hms_tz(p)
      p.nFloor = 0
      return false
    end
  elseif c == "e" then
    if sub(lz, 1, 7) ~= "end of " then
      return true
    end
    if not p.validJD and not p.validYMD and not p.validHMS then
      return true
    end
    local what = sub(lz, 8)
    compute_ymd(p)
    p.validHMS = true
    p.h, p.m, p.s = 23, 59, 59.999
    p.rawS = false
    p.tz = 0
    p.validJD = false
    if what == "month" then
      p.D = days_of_month(p.Y, p.M)
      p.nFloor = 0
      return false
    elseif what == "year" then
      p.M, p.D = 12, 31
      p.nFloor = 0
      return false
    end
    return what ~= "day"
  elseif c == "f" then
    if lz == "floor" then
      compute_jd(p)
      p.iJD = p.iJD - p.nFloor * 86400000
      p.nFloor = 0
      clear_ymd_hms_tz(p)
      return false
    end
  elseif c == "j" then
    if lz == "julianday" then
      if idx > 1 then
        return true
      end
      if p.validJD and p.rawS then
        p.rawS = false
        return false
      end
    end
  elseif c == "l" then
    if lz == "localtime" then
      not_pure(p.ctx)
      if not p.isLocal then
        to_localtime(p)
      end
      p.isUtc = false
      p.isLocal = true
      return false
    end
  elseif c == "u" then
    if lz == "unixepoch" and p.rawS then
      if idx > 1 then
        return true
      end
      local r = p.s * 1000.0 + 210866760000000.0
      if r >= 0.0 and r < 464269060800000.0 then
        clear_ymd_hms_tz(p)
        p.iJD = trunc(r + 0.5)
        p.validJD = true
        p.rawS = false
        return false
      end
    elseif lz == "utc" then
      not_pure(p.ctx)
      if not p.isUtc then
        -- Guess the UTC time whose local time is this one, up to 4 times.
        local subsec = p.useSubsec
        compute_jd(p)
        local orig = p.iJD
        local guess, err, cnt = orig, 0, 0
        repeat
          local x = new()
          guess = guess - err
          x.iJD = guess
          x.validJD = true
          to_localtime(x)
          if x.isError then
            datetime_error(p)
            return false
          end
          compute_jd(x)
          err = x.iJD - orig
          local more = err ~= 0 and cnt < 3
          cnt = cnt + 1
        until not more
        datetime_error(p)
        p.isError = false
        p.iJD = guess
        p.validJD = true
        p.isUtc = true
        p.isLocal = false
        p.useSubsec = subsec
      end
      return false
    end
  elseif c == "w" then
    if sub(lz, 1, 8) == "weekday " then
      local r = atof(sub(z, 9))
      local n = r and trunc(r)
      if r and r >= -6.0 and r <= 6.0 and r == n then
        compute_ymd_hms(p)
        p.tz = 0
        p.validJD = false
        compute_jd(p)
        local Z = fmod(idiv(p.iJD + 129600000, 86400000), 7)
        if n < 0 then
          n = -n
        end
        if Z ~= n then
          if Z > n then
            Z = Z - 7
          end
          p.iJD = p.iJD + (n - Z) * 86400000
          if sub(z, 9):find("-", 1, true) then
            p.iJD = p.iJD - 7 * 86400000
          end
        end
        clear_ymd_hms_tz(p)
        p.nFloor = 0
        return false
      end
    end
  elseif c == "s" then
    if sub(lz, 1, 9) ~= "start of " then
      if lz == "subsec" or lz == "subsecond" then
        p.useSubsec = true
        return false
      end
      return true
    end
    if not p.validJD and not p.validYMD and not p.validHMS then
      return true
    end
    local what = sub(lz, 10)
    compute_ymd(p)
    p.validHMS = true
    p.h, p.m, p.s = 0, 0, 0.0
    p.rawS = false
    p.tz = 0
    p.validJD = false
    if what == "month" then
      p.D = 1
      p.nFloor = 0
      return false
    elseif what == "year" then
      p.M, p.D = 1, 1
      p.nFloor = 0
      return false
    end
    return what ~= "day"
  elseif c == "+" or c == "-" or (c >= "0" and c <= "9" and c ~= "") then
    return numeric_modifier(z, p)
  end
  return true
end

---isDate (date.c:1210): a date from a function's arguments (a time value, then modifiers;
---none: now), or nil when they are not one (the function's result is then NULL).
---@param ctx table the function's context: ctx.now() is the statement's time
---@param args flatql.Value[]
---@param n integer
---@return table?
function M.parse(ctx, args, n)
  local p = new()
  p.ctx = ctx
  if n == 0 then
    not_pure(ctx)
    if set_now(ctx, p) then
      return nil
    end
    return p
  end
  local v = args[1]
  local t = T.typeof(v)
  if T.is_datetime(v) then
    v = require("flatql.datetime").sqlite_text(v) -- a DATE, TIMESTAMP...: its text
  end
  if t == "integer" or t == "real" then
    set_raw_number(p, T.realvalue(v))
  elseif
    t == "null" or parse_date_or_time(ctx, T.totext(v) --[[@as string]], p)
  then
    return nil
  end
  for i = 2, n do
    local z = args[i]
    if
      z == T.NULL or parse_modifier(T.totext(z) --[[@as string]], p, i - 1)
    then
      return nil
    end
    if p.isError then
      return nil
    end
  end
  compute_jd(p)
  if p.isError or not valid_jd(p.iJD) then
    return nil
  end
  if p.validYMD and p.D > 28 then
    -- Normalize: 2023-02-31 is 2023-03-03.
    p.validYMD = false
  end
  return p
end

---A date function's result: out(p) for the date of the arguments, NULL when they are not
---one.
---@param ctx table
---@param out fun(p: table): flatql.Value
---@return flatql.Value
function M.call(ctx, out, ...)
  local p = M.parse(ctx, { ... }, select("#", ...))
  if not p then
    return T.NULL
  end
  return out(p)
end

---CURRENT_DATE, CURRENT_TIME, CURRENT_TIMESTAMP (date.c ctimeFunc): out(p) for the
---statement's time; allowed in a CHECK constraint, unlike date('now').
---@param ctx table
---@param out fun(p: table): flatql.Value
---@return flatql.Value
function M.current(ctx, out)
  local p = new()
  if set_now(ctx, p) then
    return T.NULL
  end
  compute_jd(p)
  return out(p)
end

---julianday() (date.c:1262).
function M.julianday(p)
  compute_jd(p)
  return T.real(p.iJD / 86400000.0)
end

---unixepoch() (date.c:1280): seconds since 1970, a REAL with "subsec".
function M.unixepoch(p)
  compute_jd(p)
  if p.useSubsec then
    return T.real((p.iJD - UNIX_JD) / 1000.0)
  end
  return idiv(p.iJD, 1000) - 21086676 * 10000
end

local function year(Y)
  if Y < 0 then
    return format("-%04d", -Y)
  end
  return format("%04d", Y)
end

local function seconds(p)
  if p.useSubsec then
    local s = trunc(1000.0 * p.s + 0.5)
    return format("%02d.%03d", idiv(s, 1000) % 100, s % 1000)
  end
  return format("%02d", trunc(p.s) % 100)
end

---date() (date.c:1403): YYYY-MM-DD.
function M.date(p)
  compute_ymd(p)
  return format("%s-%02d-%02d", year(p.Y), p.M, p.D)
end

---time() (date.c:1361): HH:MM:SS[.SSS].
function M.time(p)
  compute_hms(p)
  return format("%02d:%02d:", p.h, p.m) .. seconds(p)
end

---datetime() (date.c:1301): YYYY-MM-DD HH:MM:SS[.SSS].
function M.datetime(p)
  compute_ymd_hms(p)
  return format("%s-%02d-%02d %02d:%02d:", year(p.Y), p.M, p.D, p.h, p.m) .. seconds(p)
end

-- daysAfterJan01, daysAfterMonday, daysAfterSunday (date.c:1444).
local function days_after_jan01(p)
  local jan01 = copy(p)
  jan01.validJD = false
  jan01.M, jan01.D = 1, 1
  compute_jd(jan01)
  return idiv(p.iJD - jan01.iJD + 43200000, 86400000)
end
local function days_after_monday(p)
  return fmod(idiv(p.iJD + 43200000, 86400000), 7)
end
local function days_after_sunday(p)
  return fmod(idiv(p.iJD + 129600000, 86400000), 7)
end

-- The Thursday of p's week (ISO weeks, %G %g %V).
local function thursday(p)
  local y = copy(p)
  y.iJD = y.iJD + (3 - days_after_monday(p)) * 86400000
  y.validYMD = false
  compute_ymd(y)
  return y
end

---strftime(FORMAT, ...) (date.c:1528): the date as FORMAT says; nil (NULL) for an unknown
---conversion.
---@param fmt string
---@param p table
---@return string?
function M.strftime(fmt, p)
  compute_jd(p)
  compute_ymd_hms(p)
  local out = {}
  local i, j = 1, 1
  local len = #fmt
  while i <= len do
    if byte(fmt, i) == 37 then -- %
      if j < i then
        out[#out + 1] = sub(fmt, j, i - 1)
      end
      i = i + 1
      j = i + 1
      local cf = sub(fmt, i, i)
      local s
      if cf == "d" then
        s = format("%02d", p.D)
      elseif cf == "e" then
        s = format("%2d", p.D)
      elseif cf == "f" then
        local x = p.s
        if x > 59.999 then
          x = 59.999
        end
        s = printf.format("%06.3f", { x }, 1)
      elseif cf == "F" then
        s = year(p.Y) .. format("-%02d-%02d", p.M, p.D)
      elseif cf == "G" then
        s = year(thursday(p).Y)
      elseif cf == "g" then
        local Y = thursday(p).Y
        s = format("%02d", (Y < 0 and -Y or Y) % 100)
      elseif cf == "H" then
        s = format("%02d", p.h)
      elseif cf == "k" then
        s = format("%2d", p.h)
      elseif cf == "I" or cf == "l" then
        local h = p.h
        if h > 12 then
          h = h - 12
        end
        if h == 0 then
          h = 12
        end
        s = format(cf == "I" and "%02d" or "%2d", h)
      elseif cf == "j" then
        s = format("%03d", days_after_jan01(p) + 1)
      elseif cf == "J" then
        s = printf.format("%.16g", { p.iJD / 86400000.0 }, 1)
      elseif cf == "m" then
        s = format("%02d", p.M)
      elseif cf == "M" then
        s = format("%02d", p.m)
      elseif cf == "p" then
        s = p.h >= 12 and "PM" or "AM"
      elseif cf == "P" then
        s = p.h >= 12 and "pm" or "am"
      elseif cf == "R" then
        s = format("%02d:%02d", p.h, p.m)
      elseif cf == "s" then
        if p.useSubsec then
          s = printf.format("%.3f", { (p.iJD - UNIX_JD) / 1000.0 }, 1)
        else
          s = T.format_integer(idiv(p.iJD, 1000) - 21086676 * 10000)
        end
      elseif cf == "S" then
        s = format("%02d", trunc(p.s))
      elseif cf == "T" then
        s = format("%02d:%02d:%02d", p.h, p.m, trunc(p.s))
      elseif cf == "u" then
        local d = days_after_sunday(p)
        s = format("%d", d == 0 and 7 or d)
      elseif cf == "w" then
        s = format("%d", days_after_sunday(p))
      elseif cf == "U" then
        s = format("%02d", idiv(days_after_jan01(p) - days_after_sunday(p) + 7, 7))
      elseif cf == "V" then
        s = format("%02d", idiv(days_after_jan01(thursday(p)), 7) + 1)
      elseif cf == "W" then
        s = format("%02d", idiv(days_after_jan01(p) - days_after_monday(p) + 7, 7))
      elseif cf == "Y" then
        s = year(p.Y)
      elseif cf == "%" then
        s = "%"
      else
        return nil
      end
      out[#out + 1] = s
    end
    i = i + 1
  end
  if j <= len then
    out[#out + 1] = sub(fmt, j)
  end
  return table.concat(out)
end

---timediff(A, B) (date.c:1737): what to add to B to make A, as +YYYY-MM-DD HH:MM:SS.SSS.
---@param d1 table
---@param d2 table
---@return string
function M.timediff(d1, d2)
  compute_ymd_hms(d1)
  compute_ymd_hms(d2)
  local sign, Y, Mo
  if d1.iJD >= d2.iJD then
    sign = "+"
    Y = d1.Y - d2.Y
    if Y ~= 0 then
      d2.Y = d1.Y
      d2.validJD = false
      compute_jd(d2)
    end
    Mo = d1.M - d2.M
    if Mo < 0 then
      Y = Y - 1
      Mo = Mo + 12
    end
    if Mo ~= 0 then
      d2.M = d1.M
      d2.validJD = false
      compute_jd(d2)
    end
    while d1.iJD < d2.iJD do
      Mo = Mo - 1
      if Mo < 0 then
        Mo = 11
        Y = Y - 1
      end
      d2.M = d2.M - 1
      if d2.M < 1 then
        d2.M = 12
        d2.Y = d2.Y - 1
      end
      d2.validJD = false
      compute_jd(d2)
    end
    d1.iJD = d1.iJD - d2.iJD
  else
    sign = "-"
    Y = d2.Y - d1.Y
    if Y ~= 0 then
      d2.Y = d1.Y
      d2.validJD = false
      compute_jd(d2)
    end
    Mo = d2.M - d1.M
    if Mo < 0 then
      Y = Y - 1
      Mo = Mo + 12
    end
    if Mo ~= 0 then
      d2.M = d1.M
      d2.validJD = false
      compute_jd(d2)
    end
    while d1.iJD > d2.iJD do
      Mo = Mo - 1
      if Mo < 0 then
        Mo = 11
        Y = Y - 1
      end
      d2.M = d2.M + 1
      if d2.M > 12 then
        d2.M = 1
        d2.Y = d2.Y + 1
      end
      d2.validJD = false
      compute_jd(d2)
    end
    d1.iJD = d2.iJD - d1.iJD
  end
  d1.iJD = d1.iJD + 148699540800000 -- 0000-01-01 00:00:00
  clear_ymd_hms_tz(d1)
  compute_ymd_hms(d1)
  return format("%s%04d-%02d-%02d %02d:%02d:", sign, Y, Mo, d1.D - 1, d1.h, d1.m)
    .. printf.format("%06.3f", { d1.s }, 1)
end

return M
