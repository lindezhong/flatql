-- XML Schema's simple types (W3C XML Schema 1.0 Part 2): the built-in ones, those derived from
-- them, their facets, and texts read as their values. A type is
--   simple    true; name, uri      its name, nil for an anonymous one
--   base      what it is derived from; none for anySimpleType
--   variety   "atomic", "list" or "union"; none for anySimpleType
--   builtin   of an atomic one: the built-in type nearest to it (xmlatomic.lua's name)
--   item, members    of a list, of a union
--   facets    those of this step: pattern = { compiled, ... } (one of them holds), enumeration =
--             { key = true }, the others by name
--   space     "preserve", "replace" or "collapse"
-- A value is xmlatomic.lua's, or { kind = "list", values ... } of them. Comparisons are XML
-- Schema's, where a time with a zone and one without may have no order.
local A = require("flatql.xmlatomic")
local U8 = require("flatql.utf8util")
local dt = require("flatql.datetime")
local E = require("flatql.error")

local M = {}

local NS = "http://www.w3.org/2001/XMLSchema"
M.NS = NS

---Raise that a schema is wrong.
---@return any
function M.wrong(fmt, ...)
  E.raise("ERROR", "invalid XML schema: " .. fmt, ...)
end
local wrong = M.wrong

-- The built-in types --------------------------------------------------------------------------

local BUILTIN = {}
M.BUILTIN = BUILTIN

local any = { simple = true, name = "anySimpleType", uri = NS, facets = {}, space = "preserve" }
BUILTIN.anySimpleType = any

local SPACE = { string = "preserve", normalizedString = "replace" }

local function builtin(name)
  local t = BUILTIN[name]
  if t then
    return t
  end
  local up = A.PARENT[name]
  t = {
    simple = true,
    name = name,
    uri = NS,
    base = up == "anyAtomicType" and any or builtin(up),
    variety = "atomic",
    builtin = name,
    facets = {},
    space = SPACE[name] or "collapse",
  }
  BUILTIN[name] = t
  return t
end
for name in pairs(A.PARENT) do
  if name ~= "untypedAtomic" and name ~= "dayTimeDuration" and name ~= "yearMonthDuration" then
    builtin(name)
  end
end
BUILTIN.integer.facets.fractionDigits = 0
BUILTIN.NOTATION = {
  simple = true,
  name = "NOTATION",
  uri = NS,
  base = any,
  variety = "atomic",
  builtin = "QName",
  notation = true,
  facets = {},
  space = "collapse",
}
for list, item in pairs({ IDREFS = "IDREF", ENTITIES = "ENTITY", NMTOKENS = "NMTOKEN" }) do
  BUILTIN[list] = {
    simple = true,
    name = list,
    uri = NS,
    base = any,
    variety = "list",
    item = BUILTIN[item],
    facets = { minLength = 1 },
    space = "collapse",
  }
end

---What a type is called in a message.
function M.title(t)
  return t.name and '"' .. t.name .. '"' or "of its own"
end

---Whether a type is another one or derived from it (Part 1, 3.14.6), by restriction, as a list or a
---member of a union.
---@param t table
---@param from table
---@return boolean
function M.derived(t, from)
  local up = t ---@type table?
  while up do
    if up == from then
      return true
    end
    up = up.base
  end
  if from.variety == "union" and not next(from.facets) then
    for _, m in ipairs(from.members) do
      if M.derived(t, m) then
        return true
      end
    end
  end
  return false
end

---The primitive type of an atomic one.
local function primitive(t)
  return A.PRIMITIVE[t.builtin]
end

-- Values --------------------------------------------------------------------------------------

local function utc(v, tz)
  local us = v.us - tz * 60 * dt.US_SEC
  return v.d + math.floor(us / dt.US_DAY), us % dt.US_DAY
end

---A text that is the same for equal values, and only for these.
---@param v table
---@return string
function M.key(v)
  if v.kind == "list" then
    local out = { "list" }
    for i, x in ipairs(v) do
      local k = M.key(x)
      out[i + 1] = #k .. ":" .. k
    end
    return table.concat(out, " ")
  end
  local p, x = A.PRIMITIVE[v.type], v.v
  local s
  if p == "float" or p == "double" then
    s = x == 0 and "0" or ("%.17g"):format(x)
  elseif p == "duration" then
    s = ("%.0f %.0f"):format(x.m, x.us)
  elseif p == "QName" then
    s = (x[3] or "") .. "}" .. x[2]
  elseif type(x) == "table" and x.d then
    s = ("%s %.0f %.0f"):format(x.tz and "z" or "", utc(x, x.tz or 0))
  else
    s = A.text(v)
  end
  return p .. " " .. s
end

local function order(a, b)
  return a < b and -1 or a > b and 1 or 0
end

local function order2(a1, a2, b1, b2)
  return a1 ~= b1 and order(a1, b1) or order(a2, b2)
end

-- The months a duration is added to, to find which is longer (Part 2, 3.2.6.2).
local FROM = { { 1696, 9 }, { 1697, 2 }, { 1903, 3 }, { 1903, 7 } }

-- How two values of one primitive type compare: -1, 0, 1, or nil when they have no order.
local function compare(a, b)
  local p, v, w = A.PRIMITIVE[a.type], a.v, b.v
  if p == "duration" then
    local all
    for _, at in ipairs(FROM) do
      local function days(x)
        local m = at[2] - 1 + x.m
        local day = dt.days(at[1] + math.floor(m / 12), m % 12 + 1, 1)
        return day + math.floor(x.us / dt.US_DAY), x.us % dt.US_DAY
      end
      local d1, u1 = days(v)
      local d2, u2 = days(w)
      local c = order2(d1, u1, d2, u2)
      if all and all ~= c then
        return nil
      end
      all = c
    end
    return all
  elseif type(v) == "table" and v.d then
    if (v.tz == nil) == (w.tz == nil) then
      local d1, u1 = utc(v, v.tz or 0)
      return order2(d1, u1, utc(w, w.tz or 0))
    end
    -- one has no zone: it is between those of 14 hours to the east and to the west
    local c1, c2
    if v.tz then
      local d, u = utc(v, v.tz)
      c1, c2 = order2(d, u, utc(w, 840)), order2(d, u, utc(w, -840))
    else
      local d, u = utc(w, w.tz)
      local e1, x1 = utc(v, 840)
      local e2, x2 = utc(v, -840)
      c1, c2 = order2(e1, x1, d, u), order2(e2, x2, d, u)
    end
    return c1 == c2 and c1 ~= 0 and c1 or nil
  end
  return A.compare(a, b) or nil
end

-- Facets ----------------------------------------------------------------------------------------

local function normalize(s, space)
  if space == "collapse" then
    return A.collapsed(s)
  elseif space == "replace" then
    return (s:gsub("[\t\r\n]", " "))
  end
  return s
end

-- A pattern: XQuery's expressions are Schema's and have ^ and $ besides, which are characters here.
local function pattern(s)
  local out, class, i = {}, 0, 1
  while i <= #s do
    local c = s:sub(i, i)
    if c == "\\" then
      c = s:sub(i, i + 1)
    elseif c == "[" then
      class = class + 1
    elseif c == "]" then
      class = class - 1
    elseif class == 0 and (c == "^" or c == "$") then
      c = "\\" .. c
    end
    out[#out + 1] = c
    i = i + (c:sub(1, 1) == "\\" and s:sub(i, i) == "\\" and 2 or 1)
  end
  local ok, re = pcall(require("flatql.regex").compile, "^(" .. table.concat(out) .. ")$", "")
  if not ok then
    wrong('"%s" is no pattern', s)
  end
  return re
end

local function length(t, v)
  if v.kind == "list" then
    return #v
  end
  local p = primitive(t)
  if p == "hexBinary" or p == "base64Binary" then
    return #v.v
  end
  return U8.length(v.v)
end

local function digits(v)
  local s = A.text(v):gsub("^-", "")
  local int, frac = s:match("^(%d*)%.?(%d*)$")
  int = int:gsub("^0+", "")
  return #int + #frac, #frac
end

local LENGTHS = {
  length = function(n, x)
    return n == x
  end,
  minLength = function(n, x)
    return n >= x
  end,
  maxLength = function(n, x)
    return n <= x
  end,
}

local BOUNDS = {
  minInclusive = function(c)
    return c == 0 or c == 1
  end,
  maxInclusive = function(c)
    return c == 0 or c == -1
  end,
  minExclusive = function(c)
    return c == 1
  end,
  maxExclusive = function(c)
    return c == -1
  end,
}

-- The first facet of a type, and of what it is derived from, that a value does not have.
local function failing(t, s, v)
  local up = t
  while up do
    local f = up.facets
    if next(f) then
      if f.pattern then
        local found = false
        for _, re in ipairs(f.pattern) do
          found = found or require("flatql.regex").test(re, s)
        end
        if not found then
          return "pattern"
        end
      end
      if f.enumeration and not f.enumeration[M.key(v)] then
        return "enumeration"
      end
      for name, holds in pairs(LENGTHS) do
        if f[name] and not up.unmeasured and not holds(length(t, v), f[name]) then
          return name
        end
      end
      for name, holds in pairs(BOUNDS) do
        if f[name] and not holds(compare(v, f[name])) then
          return name
        end
      end
      if f.totalDigits or f.fractionDigits then
        local total, fraction = digits(v)
        if f.totalDigits and total > f.totalDigits then
          return "totalDigits"
        elseif f.fractionDigits and fraction > f.fractionDigits then
          return "fractionDigits"
        end
      end
    end
    up = up.base
  end
end

---A text as a value of a type; nil and why when it is none.
---@param t table
---@param s string
---@param uri_of (fun(prefix: string): string?)? the namespace of a prefix, "" the default one's
---@return table?, string?
function M.read(t, s, uri_of)
  local v
  if not t.variety then
    return A.new("untypedAtomic", s)
  elseif t.variety == "union" then
    for _, m in ipairs(t.members) do
      v = M.read(m, s, uri_of)
      if v then
        break
      end
    end
    s = normalize(s, "collapse")
  elseif t.variety == "list" then
    s = normalize(s, "collapse")
    v = { kind = "list" }
    for word in s:gmatch("[^ ]+") do
      local x, why = M.read(t.item, word, uri_of)
      if not x then
        return nil, why
      end
      v[#v + 1] = x
    end
  else
    s = normalize(s, t.space)
    if t.builtin == "QName" then
      local prefix, name = s:match("^([^:]+):([^:]+)$")
      name = name or s
      local names = require("flatql.xmlparse")
      if names.ncname(name) and (not prefix or names.ncname(prefix)) then
        local uri = uri_of and uri_of(prefix or "")
        if uri or not prefix then
          v = A.new("QName", { prefix, name, uri ~= "" and uri or nil })
        end
      end
    else
      v = A.read(s, t.builtin)
    end
  end
  if not v then
    return nil, ('"%s" is no value of the type %s'):format(s, M.title(t))
  end
  local facet = failing(t, s, v)
  if facet then
    return nil, ('"%s" does not have the %s of the type %s'):format(s, facet, M.title(t))
  end
  return v
end

-- Derivation ------------------------------------------------------------------------------------

local BY_KIND = {
  list = "length minLength maxLength pattern enumeration whiteSpace",
  union = "pattern enumeration",
  string = "length minLength maxLength pattern enumeration whiteSpace",
  boolean = "pattern whiteSpace",
  decimal = "totalDigits fractionDigits pattern whiteSpace enumeration maxInclusive maxExclusive"
    .. " minInclusive minExclusive",
}
BY_KIND.hexBinary, BY_KIND.base64Binary, BY_KIND.anyURI, BY_KIND.QName =
  BY_KIND.string, BY_KIND.string, BY_KIND.string, BY_KIND.string
local ORDERED = "pattern enumeration whiteSpace maxInclusive maxExclusive minInclusive minExclusive"

---The value of a facet of a type: its own or the nearest above.
local function facet_of(t, name)
  while t do
    if t.facets[name] ~= nil then
      return t.facets[name]
    end
    t = t.base
  end
end
M.facet_of = facet_of

local function natural(name, s)
  s = A.collapsed(s)
  local n = s:match("^%+?(%d+)$") and tonumber(s)
  if not n or name == "totalDigits" and n == 0 then
    wrong('"%s" is no value of the facet %s', s, name)
  end
  return n
end

local SPACES = { preserve = 1, replace = 2, collapse = 3 }

-- Which of two natural numbers a facet of a base allows: for each, its bounds by others.
local function bounded(t, name, n)
  local base = t.base
  local length_, least = facet_of(base, "length"), facet_of(base, "minLength")
  local most = facet_of(base, "maxLength")
  local up = facet_of(base, name)
  if name == "length" then
    return (not length_ or n == length_) and (not least or n >= least) and (not most or n <= most)
  elseif name == "minLength" then
    return (not up or n >= up) and (not most or n <= most) and (not length_ or n <= length_)
  elseif name == "maxLength" then
    return (not up or n <= up) and (not least or n >= least) and (not length_ or n >= length_)
  end
  return not up or n <= up -- (digits)
end

---A type restricted by facets: { { name, value, uri_of, fixed }, ... } (Part 2, 4.3).
---@param base table
---@param facets table[]
---@return table
function M.restrict(base, facets)
  local t = {
    simple = true,
    base = base,
    variety = base.variety,
    builtin = base.builtin,
    notation = base.notation,
    item = base.item,
    members = base.members,
    space = base.space,
    facets = {},
    fixed = setmetatable({}, { __index = base.fixed }),
  }
  if not base.variety then
    wrong("a type cannot be derived from anySimpleType by restriction")
  end
  local kind = base.variety == "atomic" and primitive(base) or base.variety
  t.unmeasured = kind == "QName" or nil -- (its lengths mean nothing)
  local allowed = " " .. (BY_KIND[kind] or ORDERED) .. " "
  local own = t.facets
  for _, f in ipairs(facets) do
    local name, s = f[1], f[2]
    if not allowed:find(" " .. name .. " ", 1, true) then
      wrong("the facet %s is not for the type %s", name, M.title(base))
    elseif own[name] ~= nil and name ~= "pattern" and name ~= "enumeration" then
      wrong("the facet %s is given twice", name)
    end
    if name == "pattern" then
      own.pattern = own.pattern or {}
      table.insert(own.pattern, pattern(s))
    elseif name == "enumeration" then
      local v, why = M.read(base, s, f.uri_of)
      if not v then
        wrong("%s", why)
      end
      ---@cast v -nil
      own.enumeration = own.enumeration or {}
      own.enumeration[M.key(v)] = true
    elseif name == "whiteSpace" then
      if not SPACES[s] or SPACES[s] < SPACES[base.space] then
        wrong('whiteSpace cannot be "%s" in a type derived from %s', s, M.title(base))
      end
      t.space, own.whiteSpace = s, s
    elseif BOUNDS[name] then
      local v, why = M.read(base, s, f.uri_of)
      if not v then
        wrong("%s", why)
      end
      own[name] = v
    else
      local n = natural(name, s)
      if not bounded(t, name, n) then
        wrong("the facet %s of a type derived from %s cannot be %d", name, M.title(base), n)
      end
      own[name] = n
    end
    local same = facet_of(base, name)
    if base.fixed and base.fixed[name] and same ~= nil and name ~= "pattern" then
      local a, b = own[name], same
      if type(a) == "table" then
        a, b = M.key(a), M.key(b)
      end
      if a ~= b then
        wrong("the facet %s of the type %s is fixed", name, M.title(base))
      end
    end
    t.fixed[name] = f.fixed or t.fixed[name]
  end
  local function apart(a, b)
    if own[a] ~= nil and own[b] ~= nil then
      wrong("%s and %s are both given", a, b)
    end
  end
  apart("minInclusive", "minExclusive")
  apart("maxInclusive", "maxExclusive")
  local function above(a, b, most)
    local x, y = facet_of(t, a), facet_of(t, b)
    if x and y and (own[a] or own[b]) then
      local c = type(x) == "table" and compare(x, y) or type(x) == "number" and order(x, y)
      if c == 1 or c == 0 and most then
        wrong("%s is more than %s", a, b)
      end
    end
  end
  above("minLength", "maxLength")
  above("fractionDigits", "totalDigits")
  above("minInclusive", "maxInclusive")
  above("minInclusive", "maxExclusive", true)
  above("minExclusive", "maxInclusive", true)
  above("minExclusive", "maxExclusive")
  return t
end

---The list of a type.
---@param item table
---@return table
function M.list(item)
  local function plain(t)
    if t.variety == "list" then
      wrong("a list of lists")
    end
    for _, m in ipairs(t.variety == "union" and t.members or {}) do
      plain(m)
    end
  end
  plain(item)
  return {
    simple = true,
    base = any,
    variety = "list",
    item = item,
    facets = {},
    space = "collapse",
  }
end

---The union of types.
---@param members table[]
---@return table
function M.union(members)
  return {
    simple = true,
    base = any,
    variety = "union",
    members = members,
    facets = {},
    space = "collapse",
  }
end

---Whether a value is of a built-in type or of one derived from it.
---@param v table
---@param t string ID, IDREF ...
---@return boolean
function M.is(v, t)
  return v.kind == "atomic" and v.type ~= "untypedAtomic" and A.is(v.type, t)
end

return M
