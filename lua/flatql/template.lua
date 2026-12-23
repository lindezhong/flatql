-- Datetime templates (the standard's T839, ISO/IEC 9075-2:2023 9.52): CAST(x AS type FORMAT
-- 'DD.MM.YYYY') both ways, and datetime('...') of a JSON path (jsonpath.lua); the reading
-- after PostgreSQL's formatting.c (DCH_from_char, do_to_timestamp in its standard mode).
--
-- A template's nodes: { id } an element (YYYY, MM, ...; FF with n), { sep = a delimiter },
-- { text = what "double quotes" hold } (PostgreSQL's extension).
local E = require("flatql.error")
local DT = require("flatql.datetime")
local T = require("flatql.types")

local M = {}

local floor, format = math.floor, string.format

-- The elements: what each is of (a template has one of each) and whether digits begin it (a
-- number before it then has exactly its own digits). Longer names before their beginnings.
local ELEMENTS = {
  { "YYYY", "year", true },
  { "YYY", "year", true },
  { "YY", "year", true },
  { "Y", "year", true },
  { "RRRR", "year", true },
  { "RR", "year", true },
  { "MM", "month", true },
  { "MI", "minute", true },
  { "DDD", "day of year", true },
  { "DD", "day", true },
  { "HH24", "hour", true },
  { "HH12", "hour", true },
  { "HH", "hour", true },
  { "SSSSS", "second of day", true },
  { "SS", "second", true },
  { "A.M.", "A.M.", false },
  { "P.M.", "A.M.", false },
  { "TZH", "TZH", false },
  { "TZM", "TZM", true },
}

local DATED = { year = true, month = true, day = true, ["day of year"] = true }
local ZONED = { TZH = true, TZM = true }

local cache, cached = {}, 0

local function invalid(text, what, ...)
  E.raise("ERROR", 'invalid datetime template "%s": ' .. what, text, ...)
end

local function element(text, up, i)
  local digit = up:match("^FF([1-9])", i)
  if digit then
    local n = tonumber(digit)
    return { id = "FF", n = n, of = "fraction", digits = true, name = "FF" .. digit }, i + 3
  end
  for _, e in ipairs(ELEMENTS) do
    local stop = i + #e[1]
    if up:sub(i, stop - 1) == e[1] then
      local id = e[1] == "HH" and "HH12" or e[1] == "P.M." and "A.M." or e[1]
      local lower = text:sub(i, i):find("%l") ~= nil
      return { id = id, name = e[1], of = e[2], digits = e[3], lower = lower }, stop
    end
  end
  return nil
end

---A template parsed: its nodes, has { of = the element }, dated, timed, zoned.
---@param text string
---@return table
function M.parse(text)
  if cache[text] then
    return cache[text]
  end
  local t = { has = {}, text = text }
  local has = t.has
  local up, i = text:upper(), 1
  while i <= #text do
    local node, stop = element(text, up, i)
    if node then
      if has[node.of] then
        invalid(text, "%s after %s", node.name, has[node.of].name)
      end
      has[node.of] = node
      if DATED[node.of] then
        t.dated = true
      elseif ZONED[node.of] then
        t.zoned = true
      else
        t.timed = true
      end
    elseif text:find('^"', i) then
      local out = {}
      i = i + 1
      while i <= #text and text:sub(i, i) ~= '"' do
        i = text:find("^\\.", i) and i + 1 or i
        out[#out + 1] = text:sub(i, i)
        i = i + 1
      end
      node, stop = { text = table.concat(out) }, i + 1
    else
      local c = text:match("^[%-%./,':; ]", i)
      if not c then
        invalid(text, 'no element begins at "%s"', text:sub(i))
      end
      node, stop = { sep = c }, i + 1
    end
    t[#t + 1] = node
    i = stop --[[@as integer]]
  end
  -- What cannot be in one template.
  local hour, sod = has.hour, has["second of day"]
  if has["day of year"] and (has.month or has.day) then
    invalid(text, "DDD with %s", (has.month or has.day).name)
  elseif sod and (hour or has.minute or has.second) then
    invalid(text, "SSSSS with %s", (hour or has.minute or has.second).name)
  elseif has["A.M."] and not (hour and hour.id == "HH12") then
    invalid(text, "%s without HH12", has["A.M."].name)
  elseif hour and hour.id == "HH12" and not has["A.M."] then
    invalid(text, "%s without A.M. or P.M.", hour.name)
  elseif has.TZM and not has.TZH then
    invalid(text, "TZM without TZH")
  elseif not t.dated and not t.timed then
    invalid(text, "no element of a date or a time")
  elseif t.zoned and not t.timed then
    invalid(text, "a time zone without a time")
  end
  if cached >= 200 then
    cache, cached = {}, 0
  end
  cache[text], cached = t, cached + 1
  return t
end

---Whether reading by the template takes the current date: for a year's first digits, the
---year or the month.
function M.needs_today(t)
  local y = t.has.year
  return t.dated and not (y and y.id == "YYYY" and (t.has.month or t.has["day of year"]))
end

-- The year a template's element read as n (of so many digits) is. today: the current year,
-- whose first digits complete it (the standard; RR and RRRR: of the century that makes it
-- the nearer one); nil in a JSON path, where it is one of 1970 to 2069 (PostgreSQL).
local function year_of(id, n, digits, current)
  if id == "YYYY" or digits >= 4 or (id == "RRRR" and digits > 2) then
    return n
  elseif not current then
    -- adjust_partial_year_to_2020
    return n + (n < 70 and 2000 or n < 100 and 1900 or n < 520 and 2000 or 1000)
  elseif id == "RR" or id == "RRRR" then
    local century, part = floor(current / 100), current % 100
    if n < 50 and part >= 50 then
      century = century + 1
    elseif n >= 50 and part < 50 then
      century = century - 1
    end
    return century * 100 + n
  end
  local unit = 10 ^ #id
  return floor(current / unit) * unit + n
end

---The fields a text has by a template: { d (a day number), us, zone (seconds east) }, each
---when the template is dated, timed, zoned; raises when it does not match.
---@param t table M.parse's
---@param text string
---@param today integer? the current date (a day number); nil: PostgreSQL's rules
---@return table
function M.read(t, text, today)
  local i, got, signs = 1, {}, 1
  local function bad(what, ...)
    E.raise("ERROR", '"%s" does not match the datetime template "%s": ' .. what, text, t.text, ...)
  end
  for k, node in ipairs(t) do
    if i > #text then
      bad("the text is too short")
    elseif node.sep or node.text then
      local want = node.sep or node.text
      if text:sub(i, i + #want - 1) ~= want then
        bad('"%s" expected', want)
      end
      i = i + #want
    elseif node.id == "A.M." then
      local half = text:sub(i, i + 3):upper()
      if half ~= "A.M." and half ~= "P.M." then
        bad("no A.M. or P.M.")
      end
      got.pm, i = half == "P.M.", i + 4
    else
      if node.id == "TZH" then
        local sign = text:match("^[+%- ]", i)
        signs = sign == "-" and -1 or 1
        i = sign and i + 1 or i
      end
      local after = t[k + 1]
      local width = node.n
        or (node.of == "year" or node.id == "DDD" or node.id == "SSSSS") and #node.id
        or 2
      local spaces, digits = text:match("^(%s*)(%d+)", i)
      if not digits then
        bad("no number for %s", node.name)
      end
      if after and (after.digits or after.text and after.text:find("^%d")) then
        digits = digits:sub(1, width) -- the next number follows at once
        if #digits < width then
          bad("%s takes %d digits", node.name, width)
        end
      elseif #digits > math.max(width, 9) or node.n and #digits > 9 then
        bad("too many digits for %s", node.name)
      end
      i = i + #spaces + #digits
      got[node.of], got[node.of .. " digits"] = tonumber(digits), digits
    end
  end
  if text:find("%S", i) then
    bad('"%s" is left', text:sub(i))
  end

  local out = {}
  local function range()
    E.raise("ERROR", 'date/time field value out of range: "%s"', text)
  end
  if t.dated then
    local cy, cm = nil, 1
    if today then
      cy, cm = DT.civil(today)
    end
    local y = cy or 0
    if got.year then
      y = year_of(t.has.year.id, got.year, #got["year digits"], cy)
      if y == 0 then
        range()
      end
    end
    local doy = got["day of year"]
    if doy then
      local first = DT.days(y, 1, 1)
      if doy < 1 or first + doy > DT.days(y + 1, 1, 1) then
        range()
      end
      out.d = first + doy - 1
    else
      local m, d = got.month or cm, got.day or 1
      if m < 1 or m > 12 or d < 1 or d > DT.days_in_month(y, m) then
        range()
      end
      out.d = DT.days(y, m, d)
    end
  end
  if t.timed then
    local h, mi, s = got.hour or 0, got.minute or 0, got.second or 0
    if got.pm ~= nil then
      if h < 1 or h > 12 then
        E.raise("ERROR", 'hour "%d" is invalid for the 12-hour clock', h)
      end
      h = h % 12 + (got.pm and 12 or 0)
    end
    local sod = got["second of day"]
    if sod then
      h, mi, s = floor(sod / 3600), floor(sod / 60) % 60, sod % 60
    end
    if h > 23 or mi > 59 or s > 59 then
      range()
    end
    local us = ((h * 60 + mi) * 60 + s) * DT.US_SEC
    local frac = got["fraction digits"]
    if frac then
      us = us + tonumber((frac .. "00000"):sub(1, 6))
    end
    out.us = us
  end
  if t.zoned then
    if got.TZH > 15 or (got.TZM or 0) > 59 then
      range()
    end
    out.zone = signs * (got.TZH * 60 + (got.TZM or 0)) * 60
  end
  return out
end

-- The kinds of values and what a template for each may have.
local PARTS = {
  date = { dated = true },
  time = { timed = true },
  timetz = { timed = true, zoned = true },
  timestamp = { dated = true, timed = true },
  timestamptz = { dated = true, timed = true, zoned = true },
}

---Raise unless a template's elements are all of a kind of value ("date", "time", "timetz",
---"timestamp" or "timestamptz").
function M.check(t, kind)
  for _, w in ipairs({ { "dated", "a date" }, { "timed", "a time" }, { "zoned", "a time zone" } }) do
    if t[w[1]] and not PARTS[kind][w[1]] then
      invalid(t.text, "it has elements of %s, the type %s has none", w[2], DT.NAMES[kind])
    end
  end
end

---A text read as a value of a kind by a template (CAST('...' AS DATE FORMAT '...')).
function M.value(t, kind, text, today)
  local r = M.read(t, text, today)
  if kind == "date" then
    return DT.date(r.d)
  elseif kind == "time" then
    return DT.time(r.us)
  elseif kind == "timetz" then
    return DT.timetz(r.us, r.zone or T.east)
  end
  local d = r.d or today
  local zone = kind == "timestamptz" and (r.zone or T.east) or 0
  return DT[kind](d, (r.us or 0) - zone * DT.US_SEC)
end

---The text of a date or time value by a template (CAST(d AS VARCHAR(10) FORMAT '...')); a
---timestamptz's in the session's zone.
function M.text(t, v)
  M.check(t, v.k)
  local east = 0
  if v.k == "timestamptz" then
    east = T.east
    v = DT.cast(v, "timestamp")
  elseif v.k == "timetz" then
    east = v.zone
  end
  local y, m, d
  if t.dated then
    if v.d == math.huge or v.d == -math.huge then
      E.raise("ERROR", "an infinite %s has no text by a datetime template", DT.NAMES[v.k])
    end
    y, m, d = DT.civil(v.d)
    if y < 1 then
      E.raise("ERROR", "a year BC has no text by a datetime template")
    end
  end
  local us = v.us or 0
  local sod = floor(us / DT.US_SEC)
  local hour = floor(sod / 3600)
  local out = {}
  for k, node in ipairs(t) do
    local id = node.id
    local s ---@type string
    if not id then
      s = node.sep or node.text
    elseif node.of == "year" then
      local n = id:sub(1, 1) == "R" and #id == 2 and 2 or #id
      s = n == 4 and format("%04d", y) or format("%0" .. n .. "d", y % 10 ^ n)
    elseif id == "MM" then
      s = format("%02d", m)
    elseif id == "DD" then
      s = format("%02d", d)
    elseif id == "DDD" then
      s = format("%03d", v.d - DT.days(y, 1, 1) + 1)
    elseif id == "HH24" then
      s = format("%02d", hour)
    elseif id == "HH12" then
      s = format("%02d", (hour + 11) % 12 + 1)
    elseif id == "A.M." then
      s = hour % 24 < 12 and "A.M." or "P.M."
      s = node.lower and s:lower() or s
    elseif id == "MI" then
      s = format("%02d", floor(sod / 60) % 60)
    elseif id == "SS" then
      s = format("%02d", sod % 60)
    elseif id == "SSSSS" then
      s = format("%05d", sod)
    elseif id == "FF" then
      s = (format("%06d", us % DT.US_SEC) .. "000"):sub(1, node.n)
    else
      local minutes = floor(math.abs(east) / 60)
      s = id == "TZH" and format("%s%02d", east < 0 and "-" or "+", floor(minutes / 60))
        or format("%02d", minutes % 60)
    end
    out[k] = s
  end
  return table.concat(out)
end

return M
