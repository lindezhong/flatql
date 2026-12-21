-- Functions only the standard's syntax calls, with PostgreSQL's meaning where SQLite's
-- function of that name means another thing: SUBSTRING(s FROM a FOR b) is not substr(s, a,
-- b), whose negative a counts from the end and negative b takes characters before a. The
-- parser names one with a call's std (planner.lua call). Not in the realm: no name reaches
-- them.
local E = require("flatql.error")
local T = require("flatql.types")

local substr = require("flatql.functions.substr").fn

local M = {}

-- SUBSTRING(s FROM a [FOR b]) (varlena.c text_substring): the characters from the a-th to
-- the (a + b - 1)-th, those before the first left out; a negative b is an error. Bytes of
-- a blob.
M.substring = {
  name = "substring",
  nargs = { 2, 3 },
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(_, s, a, b)
    if type(a) == "string" or type(b) == "string" then
      -- Text there is PostgreSQL's pattern forms (a regular expression; SQL:1999's
      -- SIMILAR pattern FOR its escape), which flatql has not.
      E.raise("UNSUPPORTED", "SUBSTRING with a pattern is not supported")
    end
    local start = T.intvalue(a)
    local first = start < 1 and 1 or start
    if b == nil then
      return substr(nil, s, first)
    end
    local len = T.intvalue(b)
    if len < 0 then
      E.raise("ERROR", "negative substring length not allowed")
    end
    local stop = start + len -- the first character after
    return substr(nil, s, first, stop > first and stop - first or 0)
  end,
}

-- EXTRACT(field FROM x) (PostgreSQL's extract: numeric): a field of a date/time value, an
-- INTEGER when whole, else the nearest REAL (datetime.part).
M.extract = {
  name = "extract",
  nargs = 2,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(_, field, x)
    return require("flatql.datetime").part(T.totext(field), x, true)
  end,
}

-- x AT TIME ZONE zone, x AT LOCAL (PostgreSQL's timezone(zone, x)): datetime.at_zone.
M.timezone = {
  name = "timezone",
  nargs = { 1, 2 },
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(_, x, zone)
    return require("flatql.datetime").at_zone(x, zone)
  end,
}

return M
