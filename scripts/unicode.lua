-- lua/flatql/unicode.lua (Unicode's general categories, blocks and case mappings, for regex.lua,
-- upper() and lower()) and lua/flatql/normalize.lua (its normal forms) written from the Unicode
-- Character Database: run by hand when the version pinned in scripts/pins.sh changes, with the
-- directory its files were downloaded to. A file whose checksum is not the pinned one is refused.
--   deps/lua/jit/bin/luajit scripts/unicode.lua DIR
package.path = "lua/?.lua;lua/?/init.lua;./?.lua;" .. package.path

local PATH = "lua/flatql/unicode.lua"
local NORMAL_PATH = "lua/flatql/normalize.lua"
local MAX = 0x10FFFF

local dir = assert(arg[1], "the directory of UnicodeData.txt, Blocks.txt, ...")

local function read(path)
  local f = assert(io.open(path, "rb"))
  local text = f:read("*a")
  f:close()
  return text
end

local pins = {}
for k, v in read("scripts/pins.sh"):gmatch("\n(UNICODE_[%w_]+)=([^\n]*)") do
  pins[k] = v
end

local function source(name, pin)
  local p = assert(io.popen("sha256sum '" .. dir .. "/" .. name .. "'"))
  local sum = p:read("*a"):match("^%x+")
  p:close()
  assert(sum == pins[pin], name .. " is not the pinned version " .. pins.UNICODE_VERSION)
  return read(dir .. "/" .. name)
end

-- Text broken into lines of the source.
local function lines(items, sep)
  local out, line = {}, ""
  for _, x in ipairs(items) do
    if #line + #x + #sep > 96 then
      out[#out + 1], line = line, ""
    end
    line = line .. x .. sep
  end
  out[#out + 1] = line
  return (table.concat(out, "\n"):gsub(" +%f[\n%z]", ""))
end

-- UnicodeData.txt: code;name;category;...;upper;lower;title. A range is two lines, its name
-- "<..., First>" and "<..., Last>".
local category, upper, lower = {}, {}, {}
local class, decomposition, decomposed = {}, {}, {}
local first
for line in source("UnicodeData.txt", "UNICODE_DATA_SHA256"):gmatch("[^\n]+") do
  local f = {}
  for x in (line .. ";"):gmatch("([^;]*);") do
    f[#f + 1] = x
  end
  local cp = tonumber(f[1], 16)
  for c = first or cp, cp do
    category[c] = f[3]
  end
  first = f[2]:find(", First>$") and cp or nil
  upper[cp] = tonumber(f[13], 16)
  lower[cp] = tonumber(f[14], 16)
  class[cp] = f[4] ~= "0" and f[4] or nil
  if f[6] ~= "" then
    decomposed[#decomposed + 1], decomposition[cp] = cp, f[6]
  end
end

-- The decompositions (normalize.lua says how they are written).
local maps = {}
local function parts(cp)
  local text = decomposition[cp]
  local body = text and text:gsub("^<%w+> ", "")
  return body, body ~= text and "~" or ""
end
do
  local i, at = 1, nil
  while i <= #decomposed do
    local cp = decomposed[i]
    if cp ~= at then
      maps[#maps + 1] = ("@%x"):format(cp)
    end
    local body, tag = parts(cp)
    local to = {}
    for x in body:gmatch("%x+") do
      to[#to + 1] = ("%x"):format(tonumber(x, 16))
    end
    local n = 1
    while #to == 1 and decomposition[cp + n] do
      local one, its = parts(cp + n)
      if its ~= tag or tonumber(one, 16) ~= tonumber(to[1], 16) + n then
        break
      end
      n = n + 1
    end
    maps[#maps + 1] = tag .. table.concat(to, "+") .. (n > 1 and "*" .. n or "")
    i, at = i + n, cp + n
  end
end

-- The combining classes in runs: class=from-to.
local classes = {}
do
  local c = 0
  while c <= MAX do
    local from = c
    while class[from] and class[c + 1] == class[from] do
      c = c + 1
    end
    if class[from] then
      classes[#classes + 1] = ("%s=%x"):format(class[from], from)
        .. (c > from and ("-%x"):format(c) or "")
    end
    c = c + 1
  end
end

-- CompositionExclusions.txt: a character a line; those of its comments are derived.
local exclusions = {}
local excluded = source("CompositionExclusions.txt", "UNICODE_EXCLUSIONS_SHA256")
for cp in excluded:gmatch("\n(%x%x%x%x+)") do
  exclusions[#exclusions + 1] = ("%x"):format(tonumber(cp, 16))
end

-- The categories in runs from U+0000: a letter for each, and how many characters (none: one).
local letters, names, runs = {}, {}, {}
local at, count = nil, 0
for c = 0, MAX + 1 do
  local cat = c <= MAX and (category[c] or "Cn") or nil
  if cat ~= at then
    if at then
      if not letters[at] then
        names[#names + 1] = at
        letters[at] = string.char(#names <= 26 and 64 + #names or 70 + #names)
      end
      runs[#runs + 1] = letters[at] .. (count > 1 and count or "")
    end
    at, count = cat, 0
  end
  count = count + 1
end

-- A mapping in runs: first,count,step,distance (hexadecimal), every step-th character moved
-- by the distance.
local function mapping(map)
  local keys, out = {}, {}
  for c in pairs(map) do
    keys[#keys + 1] = c
  end
  table.sort(keys)
  local i = 1
  while i <= #keys do
    local from = keys[i]
    local distance = map[from] - from
    local step = keys[i + 1] and keys[i + 1] - from or 1
    step = step <= 2 and step or 1
    local n = 1
    while keys[i + n] == from + n * step and map[keys[i + n]] - keys[i + n] == distance do
      n = n + 1
    end
    if n == 1 then
      step = 1
    end
    local sign = distance < 0 and "-" or ""
    out[#out + 1] = ("%x,%x,%d,%s%x"):format(from, n, step, sign, math.abs(distance))
    i = i + n
  end
  return out
end

-- Blocks.txt: from..to; Name. All begin and end at multiples of 16.
local blocks = {}
for from, to, name in
  source("Blocks.txt", "UNICODE_BLOCKS_SHA256"):gmatch("\n(%x+)%.%.(%x+); ([^\n]+)")
do
  blocks[#blocks + 1] = name:gsub("%s", "") .. "=" .. from .. "-" .. to
end

-- SpecialCasing.txt: code; lower; title; upper; [conditions;] # name. Those without a condition
-- (the only one of no language is a final sigma's: unicode.lua to_lower), as "df=53+53".
local special = { lower = {}, upper = {} }
for line in source("SpecialCasing.txt", "UNICODE_SPECIAL_SHA256"):gmatch("[^\n]+") do
  local cp, l, _, u, rest = line:match("^(%x+); ([%x ]*); ([%x ]*); ([%x ]*); (.*)$")
  if cp and rest:find("^#") then
    for name, to in pairs({ lower = l, upper = u }) do
      if to ~= cp then
        local list = to:lower():gsub("%x+", function(x)
          return ("%x"):format(tonumber(x, 16))
        end)
        special[name][#special[name] + 1] = ("%x="):format(tonumber(cp, 16)) .. list:gsub(" ", "+")
      end
    end
  end
end

-- DerivedCoreProperties.txt: the characters of a property that are not of the categories
-- which have it whole, as "aa 2b0-2b8".
local derived = source("DerivedCoreProperties.txt", "UNICODE_DERIVED_SHA256")
local function property(name, categories)
  local set, out = {}, {}
  for from, to, p in derived:gmatch("\n(%x+)%.*(%x*)%s*; ([%w_]+)") do
    if p == name then
      for c = tonumber(from, 16), tonumber(to ~= "" and to or from, 16) do
        set[c] = true
      end
    end
  end
  local c = 0
  while c <= MAX do
    local whole = categories[category[c] or "Cn"]
    assert(set[c] or not whole, name)
    local last = c
    if set[c] and not whole then
      while set[last + 1] and not categories[category[last + 1] or "Cn"] do
        last = last + 1
      end
      out[#out + 1] = ("%x"):format(c) .. (last > c and ("-%x"):format(last) or "")
    end
    c = last + 1
  end
  return out
end

local text = read(PATH)
local function put(name, body)
  local open = "local " .. name .. " = [["
  local a = assert(text:find(open, 1, true), name) + #open
  local b = assert(text:find("]]", a, true))
  text = text:sub(1, a - 1) .. "\n" .. body .. "\n" .. text:sub(b)
end
local function finish(path)
  text = text:gsub('M%.VERSION = "[^"]*"', 'M.VERSION = "' .. pins.UNICODE_VERSION .. '"')
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
  print(path .. ": Unicode " .. pins.UNICODE_VERSION .. ", " .. #text .. " bytes")
end
put("NAMES", lines(names, " "))
put("CATEGORIES", lines(runs, ""))
put("UPPER", lines(mapping(upper), " "))
put("LOWER", lines(mapping(lower), " "))
put("UPPER_SPECIAL", lines(special.upper, " "))
put("LOWER_SPECIAL", lines(special.lower, " "))
put("CASED", lines(property("Cased", { Lu = true, Ll = true, Lt = true }), " "))
local ignorable = { Mn = true, Me = true, Cf = true, Lm = true, Sk = true }
put("IGNORABLE", lines(property("Case_Ignorable", ignorable), " "))
put("BLOCKS", lines(blocks, " "))
finish(PATH)

text = read(NORMAL_PATH)
put("DECOMPOSITIONS", lines(maps, " "))
put("CLASSES", lines(classes, " "))
put("EXCLUSIONS", lines(exclusions, " "))
finish(NORMAL_PATH)
