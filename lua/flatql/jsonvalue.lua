-- The structure of JSON values (ARCHITECTURE.md#values, design 13.11): a JSONC text parsed
-- into a tree, compared and hashed as PostgreSQL's jsonb is, encoded back to text, and
-- converted from and to Lua tables at the API. The text itself is what flatql keeps and
-- writes back; the tree is only how SQL sees it.
--
-- Nodes: { t = "o", keys = { k... }, map = { [k] = node } } (keys in first-seen order,
-- the last of duplicates wins); { t = "a", n, [1..n] = node }; { t = "s", v = string };
-- { t = "n", v = literal } (numbers stay their literal: exact, any size); { t = "b", v =
-- boolean }; { t = "z" } (null).
local M = {}

local U8 = require("flatql.utf8util")

local byte, sub, find, char = string.byte, string.sub, string.find, string.char
local concat = table.concat

local MAX_DEPTH = 512

local ESC = { [34] = '"', [92] = "\\", [47] = "/", [98] = "\b", [102] = "\f", [110] = "\n" }
ESC[114], ESC[116] = "\r", "\t"

---Parse a JSON(C) text (comments and trailing commas allowed) into a tree; nil and a
---message (with the byte position) when it is not JSON. strict: RFC 8259's JSON only. dup: a
---key an object has twice.
---@param text string
---@param strict boolean?
---@return table? tree, string? err, string? dup
function M.parse(text, strict)
  local dup
  local n = #text
  local function fail(i, msg)
    error({ flatql_json = true, pos = i, msg = msg }, 0)
  end
  local function skip(i)
    while true do
      local _, e = find(text, "^[ \t\r\n]+", i)
      if e then
        i = e + 1
      end
      local c, c2 = byte(text, i, i + 1)
      if strict then
        return i
      elseif c == 47 and c2 == 47 then
        i = find(text, "\n", i + 2, true) or (n + 1)
      elseif c == 47 and c2 == 42 then
        local _, close = find(text, "*/", i + 2, true)
        if not close then
          fail(i, "unterminated comment")
        end
        i = close + 1
      else
        return i
      end
    end
  end
  local function str(i)
    local j, out = i + 1, {}
    while true do
      local k = find(text, '["\\\1-\31]', j)
      if not k then
        fail(i, "unterminated string")
      end
      out[#out + 1] = sub(text, j, k - 1)
      local c = byte(text, k)
      if c == 34 then
        return k + 1, concat(out)
      elseif c ~= 92 then
        fail(k, "a control character in a string")
      end
      local e = byte(text, k + 1)
      if e == 117 then
        local h = sub(text, k + 2, k + 5)
        if not find(h, "^%x%x%x%x$") then
          fail(k, "bad \\u escape")
        end
        local cp = tonumber(h, 16)
        j = k + 6
        if cp >= 0xD800 and cp <= 0xDBFF then
          local h2 = sub(text, k + 6, k + 11):match("^\\u(%x%x%x%x)$")
          local lo = h2 and tonumber(h2, 16)
          if not lo or lo < 0xDC00 or lo > 0xDFFF then
            fail(k, "a lone surrogate")
          end
          cp, j = 0x10000 + (cp - 0xD800) * 1024 + (lo - 0xDC00), k + 12
        elseif cp >= 0xDC00 and cp <= 0xDFFF then
          fail(k, "a lone surrogate")
        end
        out[#out + 1] = U8.encode(cp)
      elseif ESC[e] then
        out[#out + 1] = ESC[e]
        j = k + 2
      else
        fail(k, "bad escape")
      end
    end
  end
  local value
  function value(i, depth)
    if depth > MAX_DEPTH then
      fail(i, "nested too deep")
    end
    local c = byte(text, i)
    if c == 34 then
      local j, s = str(i)
      return j, { t = "s", v = s }
    elseif c == 123 or c == 91 then
      local close = c == 123 and 125 or 93
      local node = c == 123 and { t = "o", keys = {}, map = {} } or { t = "a", n = 0 }
      local j = skip(i + 1)
      while byte(text, j) ~= close do
        if c == 123 then
          if byte(text, j) ~= 34 then
            fail(j, "a key must be a string")
          end
          local key
          j, key = str(j)
          j = skip(j)
          if byte(text, j) ~= 58 then
            fail(j, "':' expected")
          end
          local v
          j, v = value(skip(j + 1), depth + 1)
          if node.map[key] == nil then
            node.keys[#node.keys + 1] = key
          else
            dup = dup or key
          end
          node.map[key] = v
        else
          local v
          j, v = value(j, depth + 1)
          node.n = node.n + 1
          node[node.n] = v
        end
        j = skip(j)
        local d = byte(text, j)
        if d == 44 then
          j = skip(j + 1)
          if strict and byte(text, j) == close then
            fail(j, "a value expected")
          end
        elseif d ~= close then
          fail(j, "',' or a closing bracket expected")
        end
      end
      return j + 1, node
    elseif c == 116 and sub(text, i, i + 3) == "true" then
      return i + 4, { t = "b", v = true }
    elseif c == 102 and sub(text, i, i + 4) == "false" then
      return i + 5, { t = "b", v = false }
    elseif c == 110 and sub(text, i, i + 3) == "null" then
      return i + 4, { t = "z" }
    end
    local _, e = find(text, "^-?%d+", i)
    if not e or (byte(text, i) == 48 and e > i) or (sub(text, i, i + 1) == "-0" and e > i + 1) then
      if not e then
        fail(i, c and "unexpected character" or "the text ended")
      end
      fail(i, "bad number")
    end
    local j = e + 1
    if byte(text, j) == 46 then
      local _, f = find(text, "^%d+", j + 1)
      if not f then
        fail(i, "bad number")
      end
      j = f + 1
    end
    if byte(text, j) == 101 or byte(text, j) == 69 then
      local _, f = find(text, "^[+-]?%d+", j + 1)
      if not f then
        fail(i, "bad number")
      end
      j = f + 1
    end
    return j, { t = "n", v = sub(text, i, j - 1) }
  end
  local ok, a, b = pcall(function()
    if find(text, "\0", 1, true) or not U8.valid(text) then
      fail(1, "not UTF-8 text")
    end
    local start = not strict and sub(text, 1, 3) == "\239\187\191" and 4 or 1
    local i = skip(start)
    if i > n then
      fail(i, "empty")
    end
    local j, tree = value(i, 1)
    j = skip(j)
    if j <= n then
      fail(j, "text after the value")
    end
    return tree
  end)
  if ok then
    return a, nil, dup
  end
  if type(a) == "table" and a.flatql_json then
    return nil, ("%s at byte %d"):format(a.msg, a.pos)
  end
  local _ = b
  error(a, 0)
end

-- Numbers, exactly: a literal as sign, significant digits and the exponent of 0.digits.
local function decimal(lit)
  local sign = lit:sub(1, 1) == "-" and -1 or 1
  local body = lit:gsub("^-", "")
  local mant, exp = body:match("^([^eE]+)[eE]([+-]?%d+)$")
  mant = mant or body
  local e = tonumber(exp or "0")
  local int, frac = mant:match("^(%d*)%.?(%d*)$")
  local digits = (int or "") .. (frac or "")
  e = e + #(int or "")
  local lead = #digits:match("^0*")
  digits = digits:sub(lead + 1)
  e = e - lead
  digits = digits:gsub("0+$", "")
  if digits == "" then
    return 0, "", 0
  end
  return sign, digits, e
end
M.decimal = decimal

local function cmpnum(a, b)
  local sa, da, ea = decimal(a)
  local sb, db, eb = decimal(b)
  if sa ~= sb then -- signs: -1, 0 (zero), 1
    return sa < sb and -1 or 1
  elseif sa == 0 then
    return 0
  end
  local c
  if ea ~= eb then
    c = ea < eb and -1 or 1
  else
    local n = math.max(#da, #db)
    local pa, pb = da .. ("0"):rep(n - #da), db .. ("0"):rep(n - #db)
    c = pa == pb and 0 or (pa < pb and -1 or 1)
  end
  return sa < 0 and -c or c
end

-- jsonb's key order: shorter keys first, then by bytes.
local function key_less(a, b)
  if #a ~= #b then
    return #a < #b
  end
  return a < b
end

local function sorted_keys(node)
  local ks = {}
  for i, k in ipairs(node.keys) do
    ks[i] = k
  end
  table.sort(ks, key_less)
  return ks
end

-- jsonb's order of kinds: Object > Array > Boolean > Number > String > Null.
local RANK = { z = 0, s = 1, n = 2, b = 3, a = 4, o = 5 }

local function bytes_cmp(a, b)
  if a == b then
    return 0
  end
  return a < b and -1 or 1
end

---Compare two trees as jsonb does: by kind (null < string < number < boolean < array <
---object), then arrays by length and element by element, objects by their number of keys
---and then key, value, key, value... in jsonb's key order; numbers exactly.
---@return integer
function M.compare(a, b)
  local ra, rb = RANK[a.t], RANK[b.t]
  if ra ~= rb then
    return ra < rb and -1 or 1
  end
  local t = a.t
  if t == "z" then
    return 0
  elseif t == "s" then
    return bytes_cmp(a.v, b.v)
  elseif t == "n" then
    return cmpnum(a.v, b.v)
  elseif t == "b" then
    if a.v == b.v then
      return 0
    end
    return a.v and 1 or -1
  elseif t == "a" then
    if a.n ~= b.n then
      return a.n < b.n and -1 or 1
    end
    for i = 1, a.n do
      local c = M.compare(a[i], b[i])
      if c ~= 0 then
        return c
      end
    end
    return 0
  end
  if #a.keys ~= #b.keys then
    return #a.keys < #b.keys and -1 or 1
  end
  local ka, kb = sorted_keys(a), sorted_keys(b)
  for i = 1, #ka do
    if ka[i] ~= kb[i] then
      return key_less(ka[i], kb[i]) and -1 or 1
    end
    local c = M.compare(a.map[ka[i]], b.map[kb[i]])
    if c ~= 0 then
      return c
    end
  end
  return 0
end

local function quote(s)
  return '"'
    .. s:gsub('[%c"\\]', function(c)
      local short =
        { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
      return short[c] or (c == "\127" and c) or ("\\u%04x"):format(byte(c))
    end)
    .. '"'
end
M.quote = quote

---A text equal for trees jsonb finds equal (hash keys: GROUP BY, DISTINCT, UNIQUE).
---@return string
function M.key(node)
  local t = node.t
  if t == "z" then
    return "null"
  elseif t == "b" then
    return node.v and "true" or "false"
  elseif t == "s" then
    return quote(node.v)
  elseif t == "n" then
    local s, d, e = decimal(node.v)
    return s == 0 and "0" or ((s < 0 and "-" or "") .. "0." .. d .. "e" .. e)
  elseif t == "a" then
    local out = {}
    for i = 1, node.n do
      out[i] = M.key(node[i])
    end
    return "[" .. concat(out, ",") .. "]"
  end
  local out = {}
  for i, k in ipairs(sorted_keys(node)) do
    out[i] = quote(k) .. ":" .. M.key(node.map[k])
  end
  return "{" .. concat(out, ",") .. "}"
end

---A tree as JSON text (keys in their order, numbers as written): compact, or with a space
---after each ',' and ':' (spaced).
---@return string
function M.encode(node, spaced)
  local t = node.t
  if t == "z" then
    return "null"
  elseif t == "b" then
    return node.v and "true" or "false"
  elseif t == "s" then
    return quote(node.v)
  elseif t == "n" then
    return node.v
  elseif t == "a" then
    local out = {}
    for i = 1, node.n do
      out[i] = M.encode(node[i], spaced)
    end
    return "[" .. concat(out, spaced and ", " or ",") .. "]"
  end
  local out = {}
  for i, k in ipairs(node.keys) do
    out[i] = quote(k) .. (spaced and ": " or ":") .. M.encode(node.map[k], spaced)
  end
  return "{" .. concat(out, spaced and ", " or ",") .. "}"
end

-- Lua tables ------------------------------------------------------------------------

M.ARRAY_MT = { __name = "flatql.json.array" }
M.OBJECT_MT = { __name = "flatql.json.object" }

---A Lua value as JSON text (bound parameters): tables marked by ARRAY_MT / OBJECT_MT, else
---an array when their keys are 1..n (an empty table is an array), else an object (keys
---must be strings); null is the given NULL; numbers that are integers as integers.
---@param v any
---@param null any flatql.NULL
---@return string? text, string? err
function M.from_lua(v, null)
  local seen = {}
  local function enc(x, depth)
    if depth > MAX_DEPTH then
      error("nested too deep", 0)
    end
    local t = type(x)
    if x == null then
      return "null"
    elseif t == "boolean" then
      return x and "true" or "false"
    elseif t == "string" then
      if not U8.valid(x) then
        error("a string is not valid UTF-8", 0)
      end
      return quote(x)
    elseif t == "number" then
      if x ~= x or x == math.huge or x == -math.huge then
        error("NaN and infinities are not JSON", 0)
      end
      local mtype = rawget(math, "type")
      if
        (mtype and mtype(x) == "integer")
        or (not mtype and x == math.floor(x) and math.abs(x) < 2 ^ 53)
      then
        return ("%d"):format(x)
      end
      return ("%.17g"):format(x)
    elseif t == "table" then
      if seen[x] then
        error("a table contains itself", 0)
      end
      seen[x] = true
      local mt = getmetatable(x)
      local n, count, all_int = 0, 0, true
      for k in pairs(x) do
        count = count + 1
        if type(k) == "number" and k >= 1 and k == math.floor(k) then
          if k > n then
            n = k
          end
        else
          all_int = false
        end
      end
      local out = {}
      if mt == M.ARRAY_MT or (mt ~= M.OBJECT_MT and all_int and n == count) then
        for i = 1, n do
          out[i] = enc(x[i] == nil and null or x[i], depth + 1)
        end
        seen[x] = nil
        return "[" .. concat(out, ",") .. "]"
      end
      local keys = {}
      for k in pairs(x) do
        if type(k) ~= "string" then
          error("an object key must be a string, not a " .. type(k), 0)
        end
        keys[#keys + 1] = k
      end
      table.sort(keys)
      for i, k in ipairs(keys) do
        out[i] = quote(k) .. ":" .. enc(x[k], depth + 1)
      end
      seen[x] = nil
      return "{" .. concat(out, ",") .. "}"
    end
    error("a " .. t .. " is not JSON", 0)
  end
  local ok, r = pcall(enc, v, 1)
  if ok then
    return r
  end
  return nil, r
end

---A tree as Lua values: objects and arrays as tables marked by OBJECT_MT / ARRAY_MT (so
---{} and [] stay apart), null as the given NULL, numbers as Lua numbers.
---@param node table
---@param null any
function M.to_lua(node, null)
  local t = node.t
  if t == "z" then
    return null
  elseif t == "b" or t == "s" then
    return node.v
  elseif t == "n" then
    return tonumber(node.v)
  elseif t == "a" then
    local out = {}
    for i = 1, node.n do
      out[i] = M.to_lua(node[i], null)
    end
    return setmetatable(out, M.ARRAY_MT)
  end
  local out = {}
  for _, k in ipairs(node.keys) do
    out[k] = M.to_lua(node.map[k], null)
  end
  return setmetatable(out, M.OBJECT_MT)
end

local _ = char

return M
