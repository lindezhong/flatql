-- The JSON functions' engine: SQLite's json.c (3.55) over a tree instead of JSONB. A node
-- is a JSONB element: { t = type, s = payload } for a scalar (the payload as SQLite keeps
-- it: a number's literal, a string's text between its quotes), { t = ARRAY, n, [1..n] }
-- or { t = OBJECT, n, [1..n] } (labels and values alternating, duplicates kept, as JSONB
-- does). The types keep what text a payload is (TEXTJ: JSON escapes, TEXT5: JSON5 ones,
-- TEXTRAW: no escapes, to be escaped on output; INT5 / FLOAT5: JSON5 numbers), so that
-- the JSON text out is SQLite's byte for byte (jsonTranslateBlobToText).
--
-- This is how the SQL functions see JSON; how JSON values compare, hash and are stored is
-- jsonvalue.lua (design 13.11). Positions inside a text are 0-based here, as in C.
local E = require("flatql.error")
local T = require("flatql.types")

local M = {}

local byte, sub, char, find, lower = string.byte, string.sub, string.char, string.find, string.lower
local concat = table.concat
local floor = math.floor

-- JSONB element types (json.c:96).
local NULL, TRUE, FALSE, INT, INT5, FLOAT, FLOAT5 = 0, 1, 2, 3, 4, 5, 6
local TEXT, TEXTJ, TEXT5, TEXTRAW, ARRAY, OBJECT = 7, 8, 9, 10, 11, 12
M.NULL, M.TRUE, M.FALSE, M.INT, M.FLOAT = NULL, TRUE, FALSE, INT, FLOAT
M.TEXT, M.TEXTRAW, M.ARRAY, M.OBJECT = TEXT, TEXTRAW, ARRAY, OBJECT

local MAX_DEPTH = 1000 -- JSON_MAX_DEPTH

local TYPE_NAME = { -- jsonbType
  [0] = "null",
  "true",
  "false",
  "integer",
  "integer",
  "real",
  "real",
  "text",
  "text",
  "text",
  "text",
  "array",
  "object",
}

-- Character classes -------------------------------------------------------------------

-- jsonIsOk: bytes a string holds as they are (not a control character, ", ' or \).
local OK = {}
for c = 0, 255 do
  OK[c] = c >= 0x20 and c ~= 0x22 and c ~= 0x27 and c ~= 0x5c
end

local function isdigit(c)
  return c >= 48 and c <= 57
end
local function isxdigit(c)
  return isdigit(c) or (c >= 65 and c <= 70) or (c >= 97 and c <= 102)
end
local function isalpha(c)
  return (c >= 65 and c <= 90) or (c >= 97 and c <= 122)
end
local function isalnum(c)
  return isalpha(c) or isdigit(c)
end
-- jsonIsspace: the four spaces of RFC 8259.
local function isspace(c)
  return c == 32 or c == 9 or c == 10 or c == 13
end
-- sqlite3JsonId1 / sqlite3JsonId2: a JSON5 identifier's first and other bytes.
local function id1(c)
  return isalpha(c) or c == 95 or c == 36 or c >= 0x80
end
local function id2(c)
  return id1(c) or isdigit(c)
end

local function hexval(c)
  if c <= 57 then
    return c - 48
  elseif c <= 70 then
    return c - 55
  end
  return c - 87
end

-- UTF-8 of a code point, any value below 0x200000 (surrogates too, as SQLite writes them).
local function utf8(v)
  if v <= 0x7f then
    return char(v)
  elseif v <= 0x7ff then
    return char(0xc0 + floor(v / 64), 0x80 + v % 64)
  elseif v < 0x10000 then
    return char(0xe0 + floor(v / 4096), 0x80 + floor(v / 64) % 64, 0x80 + v % 64)
  end
  return char(
    0xf0 + floor(v / 262144),
    0x80 + floor(v / 4096) % 64,
    0x80 + floor(v / 64) % 64,
    0x80 + v % 64
  )
end

-- Parsing (jsonTranslateTextToBlob) ---------------------------------------------------

---Parse JSON text, JSON5 accepted (json.c:1613). Returns the root node and whether the
---text used JSON5 (hasNonstd); or nil and the 0-based byte offset of the error.
---@param z string
---@return table? node, boolean|integer nonstd_or_err
function M.parse(z)
  local function at(k)
    return byte(z, k + 1) or 0
  end
  local nonstd = false
  local err = 0
  local depth = 0

  -- json5Whitespace (json.c:1046): the bytes of JSON5 whitespace and comments at k.
  local function ws5(k)
    local n = 0
    while true do
      local c = at(k + n)
      if (c >= 9 and c <= 13) or c == 32 then
        n = n + 1
      elseif c == 47 then -- /
        local c1 = at(k + n + 1)
        if c1 == 42 and at(k + n + 2) ~= 0 then
          local j = n + 3
          while at(k + j) ~= 47 or at(k + j - 1) ~= 42 do
            if at(k + j) == 0 then
              return n
            end
            j = j + 1
          end
          n = j + 1
        elseif c1 == 47 then
          local j = n + 2
          while true do
            local d = at(k + j)
            if d == 0 or d == 10 or d == 13 then
              break
            end
            if d == 0xe2 and at(k + j + 1) == 0x80 then
              local d2 = at(k + j + 2)
              if d2 == 0xa8 or d2 == 0xa9 then
                j = j + 2
                break
              end
            end
            j = j + 1
          end
          n = j
          if at(k + n) ~= 0 then
            n = n + 1
          end
        else
          return n
        end
      elseif c == 0xc2 and at(k + n + 1) == 0xa0 then
        n = n + 2
      elseif c == 0xe1 and at(k + n + 1) == 0x9a and at(k + n + 2) == 0x80 then
        n = n + 3
      elseif c == 0xe2 then
        local c1, c2 = at(k + n + 1), at(k + n + 2)
        if c1 == 0x80 then
          if c2 < 0x80 then
            return n
          end
          if c2 <= 0x8a or c2 == 0xa8 or c2 == 0xa9 or c2 == 0xaf then
            n = n + 3
          else
            return n
          end
        elseif c1 == 0x81 and c2 == 0x9f then
          n = n + 3
        else
          return n
        end
      elseif c == 0xe3 and at(k + n + 1) == 0x80 and at(k + n + 2) == 0x80 then
        n = n + 3
      elseif c == 0xef and at(k + n + 1) == 0xbb and at(k + n + 2) == 0xbf then
        n = n + 3
      else
        return n
      end
    end
  end

  local function is2hex(k)
    return isxdigit(at(k)) and isxdigit(at(k + 1))
  end
  local function is4hex(k)
    return is2hex(k) and is2hex(k + 2)
  end
  local function strspn_spaces(k)
    local n = 0
    while isspace(at(k + n)) do
      n = n + 1
    end
    return n
  end

  -- The special names of numbers (aNanInfName).
  local NAMES = {
    { 105, 73, "inf", FLOAT },
    { 105, 73, "infinity", FLOAT },
    { 110, 78, "nan", NULL },
    { 113, 81, "qnan", NULL },
    { 115, 83, "snan", NULL },
  }

  -- One element at i: the index after it and its node, or 0 (end of input), -1 (an
  -- error), -2 '}', -3 ']', -4 ',', -5 ':' (err set to where).
  local value
  function value(i)
    while true do
      local c = at(i)
      if c == 123 or c == 91 then -- { [
        local obj = c == 123
        local node = { t = obj and OBJECT or ARRAY, n = 0 }
        depth = depth + 1
        if depth > MAX_DEPTH then
          err = i
          return -1
        end
        local j = i + 1
        while true do
          local x, v = value(j)
          local close = obj and -2 or -3
          local stop = false
          if obj then
            local need_ident = false
            local lab = v
            if x <= 0 then
              if x == -2 then
                j = err
                if node.n ~= 0 then
                  nonstd = true
                end
                break
              end
              need_ident = true
            elseif lab.t < TEXT or lab.t > TEXTRAW then
              if id1(at(j + ws5(j))) then
                -- A JSON5 label spelling true, false, null, NaN or Infinity.
                x = 0
                need_ident = true
              else
                err = j
                return -1
              end
            end
            if need_ident then
              j = j + ws5(j)
              local op = TEXT
              local d = at(j)
              if d == 92 and at(j + 1) == 117 and is4hex(j + 2) then
                op = TEXTJ
              end
              if id1(d) or op == TEXTJ then
                local k = j + 1
                while true do
                  local e = at(k)
                  if id2(e) and ws5(k) == 0 then
                    k = k + 1
                  elseif e == 92 and at(k + 1) == 117 and is4hex(k + 2) then
                    op = TEXTJ
                    k = k + 1
                  else
                    break
                  end
                end
                lab = { t = op, s = sub(z, j + 1, k) }
                nonstd = true
                x = k
              else
                if x ~= -1 then
                  err = j
                end
                return -1
              end
            end
            j = x
            local skip_colon = false
            if at(j) == 58 then -- :
              j = j + 1
            else
              if isspace(at(j)) then
                repeat
                  j = j + 1
                until not isspace(at(j))
                if at(j) == 58 then
                  j = j + 1
                  skip_colon = true
                end
              end
              if not skip_colon then
                x = value(j)
                if x ~= -5 then
                  if x ~= -1 then
                    err = j
                  end
                  return -1
                end
                j = err + 1
              end
            end
            x, v = value(j)
            if x <= 0 then
              if x ~= -1 then
                err = j
              end
              return -1
            end
            node[node.n + 1] = lab
            node[node.n + 2] = v
            node.n = node.n + 2
          else
            if x <= 0 then
              if x == -3 then
                j = err
                if node.n ~= 0 then
                  nonstd = true
                end
                break
              end
              if x ~= -1 then
                err = j
              end
              return -1
            end
            node.n = node.n + 1
            node[node.n] = v
          end
          j = x
          local d = at(j)
          local closing = obj and 125 or 93
          if d ~= 44 and d ~= closing and isspace(d) then
            j = j + 1 + strspn_spaces(j + 1)
            d = at(j)
          end
          if d == closing then
            stop = true
          elseif d ~= 44 then -- not ',': a comment, or an error
            x = value(j)
            if x == -4 then
              j = err
            elseif x == close then
              j = err
              stop = true
            else
              err = j
              return -1
            end
          end
          if stop then
            break
          end
          j = j + 1
        end
        depth = depth - 1
        return j + 1, node
      elseif c == 34 or c == 39 then -- " '
        local opcode = TEXT
        if c == 39 then
          nonstd = true
        end
        local j = i + 1
        while true do
          local d = at(j)
          if OK[d] then -- luacheck: ignore 542
          elseif d == c then
            break
          elseif d == 92 then -- \
            j = j + 1
            d = at(j)
            if
              d == 34
              or d == 92
              or d == 47
              or d == 98
              or d == 102
              or d == 110
              or d == 114
              or d == 116
              or (d == 117 and is4hex(j + 1))
            then
              if opcode == TEXT then
                opcode = TEXTJ
              end
            elseif
              d == 39
              or d == 118
              or d == 10
              or (d == 48 and not isdigit(at(j + 1)))
              or (d == 0xe2 and at(j + 1) == 0x80 and (at(j + 2) == 0xa8 or at(j + 2) == 0xa9))
              or (d == 120 and is2hex(j + 1))
            then
              opcode = TEXT5
              nonstd = true
            elseif d == 13 then
              if at(j + 1) == 10 then
                j = j + 1
              end
              opcode = TEXT5
              nonstd = true
            else
              err = j
              return -1
            end
          elseif d <= 0x1f then
            if d == 0 then
              err = j
              return -1
            end
            opcode = TEXT5
            nonstd = true
          elseif d == 34 then
            opcode = TEXT5
          end
          j = j + 1
        end
        return j + 1, { t = opcode, s = sub(z, i + 2, j) }
      elseif c == 116 then -- t
        if sub(z, i + 1, i + 4) == "true" and not isalnum(at(i + 4)) then
          return i + 4, { t = TRUE }
        end
        err = i
        return -1
      elseif c == 102 then -- f
        if sub(z, i + 1, i + 5) == "false" and not isalnum(at(i + 5)) then
          return i + 5, { t = FALSE }
        end
        err = i
        return -1
      elseif c == 43 or c == 45 or c == 46 or isdigit(c) then -- + - . digits
        local t = 0 -- 1: JSON5, 2: a float
        local j
        local from_dot = false
        if c == 46 then
          if not isdigit(at(i + 1)) then
            err = i
            return -1
          end
          nonstd = true
          t = 3
          from_dot = true
        elseif c == 43 then
          nonstd = true
        end
        local finish = false -- parse_number_finish (a hexadecimal integer)
        if not from_dot and c <= 48 then
          if c == 48 then
            local c1 = at(i + 1)
            if (c1 == 120 or c1 == 88) and isxdigit(at(i + 2)) then
              nonstd = true
              t = 1
              j = i + 3
              while isxdigit(at(j)) do
                j = j + 1
              end
              finish = true
            elseif isdigit(c1) then
              err = i + 1
              return -1
            end
          else
            local c1 = at(i + 1)
            if not isdigit(c1) then
              if (c1 == 73 or c1 == 105) and lower(sub(z, i + 2, i + 4)) == "inf" then
                nonstd = true
                local n = lower(sub(z, i + 5, i + 9)) == "inity" and 9 or 4
                return i + n, { t = FLOAT, s = c == 45 and "-9e999" or "9e999" }
              end
              if c1 == 46 then
                nonstd = true
                t = 1
              else
                err = i
                return -1
              end
            elseif c1 == 48 then
              local c2 = at(i + 2)
              if isdigit(c2) then
                err = i + 1
                return -1
              elseif (c2 == 120 or c2 == 88) and isxdigit(at(i + 3)) then
                nonstd = true
                t = 1
                j = i + 4
                while isxdigit(at(j)) do
                  j = j + 1
                end
                finish = true
              end
            end
          end
        end
        if not finish then
          local seen_e = false
          j = i + 1
          while true do
            local d = at(j)
            if isdigit(d) then -- luacheck: ignore 542
            elseif d == 46 then
              if t >= 2 then
                err = j
                return -1
              end
              t = t + 2
            elseif d == 101 or d == 69 then -- e E
              if at(j - 1) < 48 then
                if at(j - 1) == 46 and j - 2 >= i and isdigit(at(j - 2)) then
                  nonstd = true
                  if t % 2 == 0 then
                    t = t + 1
                  end
                else
                  err = j
                  return -1
                end
              end
              if seen_e then
                err = j
                return -1
              end
              if t < 2 then
                t = t + 2
              end
              seen_e = true
              d = at(j + 1)
              if d == 43 or d == 45 then
                j = j + 1
                d = at(j + 1)
              end
              if d < 48 or d > 57 then
                err = j
                return -1
              end
            else
              break
            end
            j = j + 1
          end
          if at(j - 1) < 48 then
            if at(j - 1) == 46 and j - 2 >= i and isdigit(at(j - 2)) then
              nonstd = true
              if t % 2 == 0 then
                t = t + 1
              end
            else
              err = j
              return -1
            end
          end
        end
        if c == 43 then
          i = i + 1
        end
        return j, { t = INT + t, s = sub(z, i + 1, j) }
      elseif c == 125 then
        err = i
        return -2
      elseif c == 93 then
        err = i
        return -3
      elseif c == 44 then
        err = i
        return -4
      elseif c == 58 then
        err = i
        return -5
      elseif c == 0 then
        return 0
      elseif isspace(c) then
        i = i + 1 + strspn_spaces(i + 1)
      elseif
        c == 11
        or c == 12
        or c == 47
        or c == 0xc2
        or c == 0xe1
        or c == 0xe2
        or c == 0xe3
        or c == 0xef
      then
        local n = ws5(i)
        if n == 0 then
          err = i
          return -1
        end
        i = i + n
        nonstd = true
      else
        if c == 110 and sub(z, i + 1, i + 4) == "null" and not isalnum(at(i + 4)) then
          return i + 4, { t = NULL }
        end
        for _, name in ipairs(NAMES) do
          local nn = #name[3]
          if
            (c == name[1] or c == name[2])
            and lower(sub(z, i + 1, i + nn)) == name[3]
            and not isalnum(at(i + nn))
          then
            nonstd = true
            if name[4] == FLOAT then
              return i + nn, { t = FLOAT, s = "9e999" }
            end
            return i + nn, { t = NULL }
          end
        end
        err = i
        return -1
      end
    end
  end

  -- jsonConvertTextToBlob (json.c:2108).
  local x, root = value(0)
  if x > 0 then
    while isspace(at(x)) do
      x = x + 1
    end
    if at(x) ~= 0 then
      x = x + ws5(x)
      if at(x) ~= 0 then
        return nil, x
      end
      nonstd = true
    end
    return root, nonstd
  end
  return nil, err
end

-- Text out (jsonTranslateBlobToText) ---------------------------------------------------

local SPECIAL = { [8] = "\\b", [9] = "\\t", [10] = "\\n", [12] = "\\f", [13] = "\\r" }

-- jsonAppendControlChar.
local function control(c)
  return SPECIAL[c] or ("\\u00%02x"):format(c)
end

---A text as a JSON string (jsonAppendString): in quotes, " and \ escaped, control
---characters as \n or \u00XX.
---@param s string
---@return string
function M.quote(s)
  return '"'
    .. s:gsub('[%c"\\]', function(ch)
      local c = byte(ch)
      if c == 34 or c == 92 then
        return "\\" .. ch
      elseif c == 127 then
        return ch
      end
      return control(c)
    end)
    .. '"'
end
local quote = M.quote

-- jsonConvertInteger (json.c:2409): an integer literal (decimal or hexadecimal) as a
-- number, and whether it is beyond the integers flatql keeps (±(2^53-1), design 13.2).
local function convert_integer(s)
  local neg, k = false, 1
  local c = byte(s, 1)
  if c == 45 then
    neg, k = true, 2
  elseif c == 43 then
    k = 2
  end
  local v
  local c2 = byte(s, k + 1)
  if byte(s, k) == 48 and (c2 == 120 or c2 == 88) then
    v = 0
    for i = k + 2, #s do
      v = v * 16 + hexval(byte(s, i))
    end
  else
    v = tonumber(sub(s, k)) or 0 -- correctly rounded when too large
  end
  if neg then
    v = -v
  end
  return v, v > T.MAXINT or v < -T.MAXINT
end

-- A JSON5 FLOAT5 literal as JSON (json.c:2550): digits on both sides of the '.'.
local function float5(s)
  local out = {}
  local k = 1
  if byte(s, 1) == 45 then
    out[1] = "-"
    k = 2
  end
  if byte(s, k) == 46 then
    out[#out + 1] = "0"
  end
  for i = k, #s do
    local c = byte(s, i)
    out[#out + 1] = char(c)
    if c == 46 and (i == #s or not isdigit(byte(s, i + 1))) then
      out[#out + 1] = "0"
    end
  end
  return concat(out)
end

-- A TEXT5 string's payload as JSON (json.c:2575).
local function text5(s)
  local out = {}
  local i, n = 1, #s
  while i <= n do
    local c = byte(s, i)
    if OK[c] or c == 39 then
      local j = i
      while j <= n and (OK[byte(s, j)] or byte(s, j) == 39) do
        j = j + 1
      end
      out[#out + 1] = sub(s, i, j - 1)
      i = j
    elseif c == 34 then
      out[#out + 1] = '\\"'
      i = i + 1
    elseif c <= 0x1f then
      out[#out + 1] = control(c)
      i = i + 1
    else -- a backslash
      local d = byte(s, i + 1)
      if d == 39 then
        out[#out + 1] = "'"
      elseif d == 118 then -- v
        out[#out + 1] = "\\u000b"
      elseif d == 120 then -- x
        out[#out + 1] = "\\u00" .. sub(s, i + 2, i + 3)
        i = i + 2
      elseif d == 48 then
        out[#out + 1] = "\\u0000"
      elseif d == 13 then
        if byte(s, i + 2) == 10 then
          i = i + 1
        end
      elseif d == 10 then -- luacheck: ignore 542
      elseif d == 0xe2 then
        i = i + 2
      else
        out[#out + 1] = sub(s, i, i + 1)
      end
      i = i + 2
    end
  end
  return '"' .. concat(out) .. '"'
end

-- jsonTranslateBlobToText.
local function to_text(node, out)
  local t = node.t
  if t == NULL then
    out[#out + 1] = "null"
  elseif t == TRUE then
    out[#out + 1] = "true"
  elseif t == FALSE then
    out[#out + 1] = "false"
  elseif t == INT or t == FLOAT then
    out[#out + 1] = node.s
  elseif t == INT5 then
    local v, big = convert_integer(node.s)
    out[#out + 1] = big and M.real_text(v) or T.format_integer(v)
  elseif t == FLOAT5 then
    out[#out + 1] = float5(node.s)
  elseif t == TEXT or t == TEXTJ then
    out[#out + 1] = '"' .. node.s .. '"'
  elseif t == TEXT5 then
    out[#out + 1] = text5(node.s)
  elseif t == TEXTRAW then
    out[#out + 1] = quote(node.s)
  elseif t == ARRAY then
    out[#out + 1] = "["
    for i = 1, node.n do
      if i > 1 then
        out[#out + 1] = ","
      end
      to_text(node[i], out)
    end
    out[#out + 1] = "]"
  else
    out[#out + 1] = "{"
    for i = 1, node.n, 2 do
      if i > 1 then
        out[#out + 1] = ","
      end
      to_text(node[i], out)
      out[#out + 1] = ":"
      to_text(node[i + 1], out)
    end
    out[#out + 1] = "}"
  end
end

---A node as JSON text, minified as SQLite writes it.
---@param node table
---@return string
function M.text(node)
  local out = {}
  to_text(node, out)
  return concat(out)
end

---A node as indented JSON text (json_pretty, jsonTranslateBlobToPrettyText).
---@param node table
---@param indent string
---@return string
function M.pretty(node, indent)
  local out = {}
  local function pretty(x, level)
    local t = x.t
    if (t == ARRAY or t == OBJECT) and x.n > 0 then
      out[#out + 1] = t == ARRAY and "[\n" or "{\n"
      local step = t == ARRAY and 1 or 2
      for i = 1, x.n, step do
        if i > 1 then
          out[#out + 1] = ",\n"
        end
        out[#out + 1] = indent:rep(level + 1)
        if t == OBJECT then
          to_text(x[i], out)
          out[#out + 1] = ": "
          pretty(x[i + 1], level + 1)
        else
          pretty(x[i], level + 1)
        end
      end
      out[#out + 1] = "\n" .. indent:rep(level) .. (t == ARRAY and "]" or "}")
    elseif t == ARRAY then
      out[#out + 1] = "[]"
    elseif t == OBJECT then
      out[#out + 1] = "{}"
    else
      to_text(x, out)
    end
  end
  pretty(node, 0)
  return concat(out)
end

---A REAL as JSON (jsonAppendSqlValue's "%!0.17g": infinity is 9.0e+999).
---@param r number
---@return string
function M.real_text(r)
  return require("flatql.printf").format("%!0.17g", { T.real(r) }, 1)
end

-- Strings out -------------------------------------------------------------------------

local INVALID = -1 -- JSON_INVALID_CHAR

-- jsonBytesToBypass (json.c:2980): the bytes of JSON5 line continuations at i.
local function bypass(s, i, n)
  local k = i
  while k + 1 <= n do
    if byte(s, k) ~= 92 then
      return k - i
    end
    local d = byte(s, k + 1)
    if d == 10 then
      k = k + 2
    elseif d == 13 then
      if k + 2 <= n and byte(s, k + 2) == 10 then
        k = k + 3
      else
        k = k + 2
      end
    elseif d == 0xe2 and k + 3 <= n and byte(s, k + 2) == 0x80 then
      local d3 = byte(s, k + 3)
      if d3 == 0xa8 or d3 == 0xa9 then
        k = k + 4
      else
        break
      end
    else
      break
    end
  end
  return k - i
end

local ESCAPED = { [98] = 8, [102] = 12, [110] = 10, [114] = 13, [116] = 9, [118] = 11 }

-- jsonUnescapeOneChar (json.c:3018): the escape at s[i] (a backslash), up to n: its code
-- point (INVALID, or 0 for a continuation that ends the string) and length; when the
-- escape is a continuation followed by a character, that character.
local function unescape_one(s, i, n)
  local left = n - i + 1
  if left < 2 then
    return INVALID, left
  end
  local d = byte(s, i + 1)
  if d == 117 then -- u
    if left < 6 then
      return INVALID, left
    end
    local v = tonumber(sub(s, i + 2, i + 5), 16) or 0
    if v >= 0xd800 and v <= 0xdbff and left >= 12 and sub(s, i + 6, i + 7) == "\\u" then
      local lo = tonumber(sub(s, i + 8, i + 11), 16) or 0
      if lo >= 0xdc00 and lo <= 0xdfff then
        return (v - 0xd800) * 1024 + (lo - 0xdc00) + 0x10000, 12
      end
    end
    return v, 6
  elseif ESCAPED[d] then
    return ESCAPED[d], 2
  elseif d == 48 then
    if left > 2 and isdigit(byte(s, i + 2)) then
      return INVALID, 2
    end
    return 0, 2
  elseif d == 39 or d == 34 or d == 47 or d == 92 then
    return d, 2
  elseif d == 120 then -- x
    if left < 4 then
      return INVALID, left
    end
    return hexval(byte(s, i + 2)) * 16 + hexval(byte(s, i + 3)), 4
  elseif d == 0xe2 or d == 13 or d == 10 then
    local skip = bypass(s, i, n)
    if skip == 0 then
      return INVALID, left
    elseif skip == left then
      return 0, left
    elseif byte(s, i + skip) == 92 then
      local v, len = unescape_one(s, i + skip, n)
      return v, skip + len
    end
    -- The character after the continuation.
    local c = byte(s, i + skip)
    local len = c < 0x80 and 1 or c < 0xe0 and 2 or c < 0xf0 and 3 or 4
    local v = c
    if len > 1 then
      v = c % (len == 2 and 32 or len == 3 and 16 or 8)
      for k = 1, len - 1 do
        v = v * 64 + (byte(s, i + skip + k) or 0x80) % 64
      end
    end
    return v, skip + len
  end
  return INVALID, 2
end

---A string node's text (jsonReturnFromBlob's TEXT cases): escapes decoded.
---@param node table
---@return string
function M.string(node)
  local t, s = node.t, node.s
  if t == TEXT or t == TEXTRAW or not find(s, "\\", 1, true) then
    return s
  end
  local out = {}
  local i, n = 1, #s
  while i <= n do
    local k = find(s, "\\", i, true)
    if not k then
      out[#out + 1] = sub(s, i)
      break
    end
    out[#out + 1] = sub(s, i, k - 1)
    local v, len = unescape_one(s, k, n)
    local d = byte(s, k + 1)
    local ends = v == 0 and k + len - 1 == n and (d == 10 or d == 13 or d == 0xe2)
    if v ~= INVALID and not ends then -- a continuation at the end adds nothing
      out[#out + 1] = utf8(v)
    end
    i = k + len
  end
  return concat(out)
end
local text_of = M.string

-- A label's text for comparisons (jsonLabelCompare): escapes decoded; an invalid escape
-- matches nothing.
local function label_text(node)
  local u = node.u
  if not u then
    u = text_of(node)
    node.u = u
  end
  return u
end

-- SQL values -------------------------------------------------------------------------

---A node as an SQL value (jsonReturnFromBlob): null NULL, true / false booleans (SQLite:
---1 / 0), numbers as SQL's literals are (INTEGER, a decimal with a point or past ±(2^53-1),
---a REAL with an exponent), strings TEXT; an array or
---object as JSON (as TEXT with as_text).
---@param node table
---@param as_text boolean?
---@return flatql.Value
function M.sql(node, as_text)
  local t = node.t
  if t == NULL then
    return T.NULL
  elseif t == TRUE then
    return true
  elseif t == FALSE then
    return false
  elseif t == INT or t == INT5 then
    local v, big = convert_integer(node.s)
    if big then
      return T.decimal(node.s) or T.real(v) -- (JSON5's hexadecimal)
    end
    return v + 0
  elseif t == FLOAT or t == FLOAT5 then
    local s = node.s
    return not s:find("[eE]") and T.decimal(s) or T.real((T.atof(s)))
  elseif t >= TEXT and t <= TEXTRAW then
    return text_of(node)
  end
  local s = M.text(node)
  if as_text then
    return s
  end
  return T.json(s)
end

local function malformed()
  E.raise("ERROR", "malformed JSON")
end

-- Parsed texts, the last few (SQLite's json cache, jsonCacheSearch): read-only nodes.
local cache_keys, cache_nodes, cache_next = {}, {}, 1
local CACHE_SIZE = 4

local function parse_cached(s)
  for k = 1, CACHE_SIZE do
    if cache_keys[k] == s then
      return cache_nodes[k]
    end
  end
  local node = M.parse(s)
  if not node then
    malformed()
  end
  cache_keys[cache_next], cache_nodes[cache_next] = s, node
  cache_next = cache_next % CACHE_SIZE + 1
  return node
end

local function copy(node)
  local x = {}
  for k, v in pairs(node) do
    x[k] = type(v) == "table" and copy(v) or v
  end
  return x
end
M.copy = copy

---A JSON argument as a tree (jsonParseFuncArg): nil for NULL; JSON, text, numbers and
---booleans as their text; a blob as its bytes (flatql has no JSONB). "malformed JSON"
---when it is not JSON. With editable, a tree of its own.
---@param v flatql.Value
---@param editable boolean?
---@return table?
function M.arg(v, editable)
  if v == T.NULL then
    return nil
  end
  local s
  if T.is_json(v) then
    local node = v.jnode
    if not node then
      node = M.parse(v.s)
      if not node then
        malformed()
      end
      v.jnode = node
    end
    return editable and copy(node) or node
  end
  s = T.totext(v) --[[@as string]]
  if s == "" then
    malformed()
  end
  local node = parse_cached(s)
  return editable and copy(node) or node
end

local function blob_error()
  E.raise("ERROR", "JSON cannot hold BLOB values")
end

---An SQL value as a node to insert (jsonFunctionArgToBlob): text a string, JSON its
---tree, numbers, booleans; NULL null. A blob is an error.
---@param v flatql.Value
---@return table
function M.node(v)
  local ty = T.typeof(v)
  if ty == "null" then
    return { t = NULL }
  elseif ty == "integer" then
    return {
      t = INT,
      s = T.format_integer(v --[[@as number]]),
    }
  elseif ty == "real" then
    local r = v.n
    if r ~= r then
      return { t = NULL }
    elseif r == math.huge then
      return { t = FLOAT, s = "9e999" }
    elseif r == -math.huge then
      return { t = FLOAT, s = "-9e999" }
    end
    return { t = FLOAT, s = T.totext(v) }
  elseif ty == "decimal" then
    return { t = v.e == 0 and INT or FLOAT, s = v.s }
  elseif ty == "decfloat" then
    return { t = v.s:find("[.E]") and FLOAT or INT, s = v.s }
  elseif
    ty == "xml" and rawget(v --[[@as table]], "seq")
  then
    local node = M.parse(M.value_text(v)) --[[@as table]]
    return node
  elseif ty == "text" or ty == "xml" then
    return { t = TEXTRAW, s = ty == "xml" and v.s or v }
  elseif ty == "boolean" then
    return { t = v and TRUE or FALSE }
  elseif ty == "json" then
    return M.arg(v, true) --[[@as table]]
  elseif T.is_datetime(v) then
    -- a JSON string of its text, as PostgreSQL's to_json gives it
    return { t = TEXTRAW, s = require("flatql.datetime").json_text(v) }
  elseif ty == "array" or ty == "multiset" then
    ---@cast v table
    local node = { t = ARRAY, n = v.n }
    for i = 1, v.n do
      node[i] = M.node(v[i])
    end
    return node
  elseif ty == "row" then
    local node = M.parse(M.value_text(v)) --[[@as table]]
    return node
  end
  blob_error()
  return { t = NULL }
end

---An SQL value as JSON text (jsonAppendSqlValue): text quoted, REAL as "%!0.17g", a
---decimal or a DECFLOAT as its digits, JSON as its (minified) text, NULL null. A blob is an error.
---@param v flatql.Value
---@return string
function M.value_text(v)
  local ty = T.typeof(v)
  if ty == "null" then
    return "null"
  elseif ty == "integer" then
    return T.format_integer(v --[[@as number]])
  elseif ty == "real" then
    return M.real_text(v.n)
  elseif ty == "decimal" or ty == "decfloat" then
    return v.s
  elseif
    ty == "xml" and rawget(v --[[@as table]], "seq")
  then
    return require("flatql.xmlvalue").json_text(v --[[@as table]])
  elseif ty == "text" or ty == "xml" then
    return quote(ty == "xml" and v.s or v --[[@as string]])
  elseif ty == "boolean" then
    return v and "true" or "false"
  elseif ty == "json" then
    return M.text(M.arg(v) --[[@as table]])
  elseif T.is_datetime(v) then
    return quote(require("flatql.datetime").json_text(v))
  elseif ty == "array" or ty == "multiset" then
    return require("flatql.array").json_text(v --[[@as table]])
  elseif ty == "row" then
    return require("flatql.rowvalue").text(v --[[@as table]], M.value_text)
  end
  blob_error()
  return ""
end

-- Paths (jsonLookupStep) ---------------------------------------------------------------

local PATHERROR, NOTFOUND, NOTARRAY, TOODEEP = "path", "notfound", "notarray", "toodeep"
M.NOTFOUND = NOTFOUND

-- Edits: nil (a lookup), "del", "repl", "ins", "set", "ains" (JEDIT_*).
local EDIT_RANK = { del = 1, repl = 2, ins = 3, set = 4, ains = 5 }

-- The node at path (from byte i, after the '$') under root; with an edit, the edit done
-- with ins (a node). Returns the node (for an edit: anything), or an error: PATHERROR,
-- NOTFOUND, NOTARRAY, TOODEEP. parent / pidx / labelled: where root is.
local lookup
local function create(edit, ins, path, i, depth)
  -- jsonCreateEditSubstructure: the value to insert for the rest of the path.
  if i > #path then
    return ins
  end
  local node = { t = byte(path, i) == 46 and OBJECT or ARRAY, n = 0 }
  if depth + 1 >= MAX_DEPTH then
    return nil, TOODEEP
  end
  local r = lookup(node, path, i, edit, ins, nil, nil, false, depth + 1)
  if type(r) == "string" then
    return nil, r
  end
  return node
end

function lookup(root, path, i, edit, ins, parent, pidx, labelled, depth)
  local c = byte(path, i)
  if c == nil then
    if edit then
      if edit == "del" then
        if labelled then
          table.remove(parent, pidx)
          table.remove(parent, pidx - 1)
          parent.n = parent.n - 2
        else
          table.remove(parent, pidx)
          parent.n = parent.n - 1
        end
      elseif edit == "ains" then
        if byte(path, i - 1) ~= 93 or labelled then
          return NOTARRAY
        end
        table.insert(parent, pidx, ins)
        parent.n = parent.n + 1
      elseif edit ~= "ins" then
        parent[pidx] = ins
      end
    end
    return root
  end
  if c == 46 then -- .
    local key, raw, j
    if byte(path, i + 1) == 34 then -- ."key"
      j = i + 2
      while true do
        local d = byte(path, j)
        if d == nil then
          return PATHERROR
        elseif d == 34 then
          break
        elseif d == 92 and byte(path, j + 1) ~= nil then
          j = j + 1
        end
        j = j + 1
      end
      key = sub(path, i + 2, j - 1)
      raw = not find(key, "\\", 1, true)
      j = j + 1
    else
      j = i + 1
      while true do
        local d = byte(path, j)
        if d == nil or d == 46 or d == 91 then
          break
        end
        j = j + 1
      end
      key = sub(path, i + 1, j - 1)
      raw = true
      if key == "" then
        return PATHERROR
      end
    end
    if root.t ~= OBJECT then
      return NOTFOUND
    end
    local want = raw and key or text_of({ t = TEXT5, s = key })
    for k = 1, root.n, 2 do
      if label_text(root[k]) == want then
        if depth + 1 >= MAX_DEPTH then
          return TOODEEP
        end
        return lookup(root[k + 1], path, j, edit, ins, root, k + 1, true, depth + 1)
      end
    end
    if edit and EDIT_RANK[edit] >= EDIT_RANK.ins then
      if edit == "ains" and not sub(path, j):find("%]$") then
        return NOTARRAY
      end
      local v, rc = create(edit, ins, path, j, depth)
      if not v then
        return rc
      end
      root[root.n + 1] = { t = raw and TEXTRAW or TEXT5, s = key }
      root[root.n + 2] = v
      root.n = root.n + 2
      return root
    end
    return NOTFOUND
  elseif c == 91 then -- [
    if root.t ~= ARRAY then
      return NOTFOUND
    end
    local count = root.n
    local j = i + 1
    local kk = 0
    while byte(path, j) and isdigit(byte(path, j)) do
      if kk < 0xffffffff then
        kk = kk * 10 + byte(path, j) - 48
      end
      j = j + 1
    end
    if j == i + 1 or byte(path, j) ~= 93 then
      if byte(path, i + 1) ~= 35 then -- #
        return PATHERROR
      end
      kk = count
      j = i + 2
      if byte(path, j) == 45 and isdigit(byte(path, j + 1) or 0) then
        local nn = 0
        j = j + 1
        repeat
          if nn < 0xffffffff then
            nn = nn * 10 + byte(path, j) - 48
          end
          j = j + 1
        until not isdigit(byte(path, j) or 0)
        if nn > kk then
          return NOTFOUND
        end
        kk = kk - nn
      end
      if byte(path, j) ~= 93 then
        return PATHERROR
      end
    end
    if kk < count then
      if depth + 1 >= MAX_DEPTH then
        return TOODEEP
      end
      return lookup(root[kk + 1], path, j + 1, edit, ins, root, kk + 1, false, depth + 1)
    end
    if kk > count then
      return NOTFOUND
    end
    if edit and EDIT_RANK[edit] >= EDIT_RANK.ins then
      local v, rc = create(edit, ins, path, j + 1, depth)
      if not v then
        return rc
      end
      root.n = root.n + 1
      root[root.n] = v
      return root
    end
    return NOTFOUND
  end
  return PATHERROR
end

---Look up path (after its '$', from byte i) in root, editing with edit / ins. Returns
---the node, or nil and an error kind ("path", "notfound", "notarray", "toodeep").
---@return table? node, string? err
function M.lookup(root, path, i, edit, ins)
  local r = lookup(root, path, i or 1, edit, ins, nil, nil, false, 0)
  if type(r) == "string" then
    return nil, r
  end
  return r
end

local function sqlquote(s) -- %Q
  return "'" .. s:gsub("'", "''") .. "'"
end

---Raise the error of a path (jsonBadPathError).
---@param path string
---@param kind string?
function M.path_error(path, kind)
  if kind == NOTARRAY then
    E.raise("ERROR", "not an array element: %s", sqlquote(path))
  elseif kind == TOODEEP then
    E.raise("ERROR", "JSON path too deep")
  end
  E.raise("ERROR", "bad JSON path: %s", sqlquote(path))
end

---A node's json_type() name.
function M.type_name(node)
  return TYPE_NAME[node.t]
end

-- RFC 7396 MergePatch (jsonMergePatch, json.c:4526): target changed in place; returns
-- the result (target, or the patch when it is not an object).
local function merge_patch(target, patch, depth)
  if patch.t ~= OBJECT then
    return patch
  end
  if depth >= MAX_DEPTH then
    E.raise("ERROR", "JSON nested too deep")
  end
  if target.t ~= OBJECT then
    for k in pairs(target) do
      target[k] = nil
    end
    target.t, target.n = OBJECT, 0
  end
  for p = 1, patch.n, 2 do
    local plabel, pvalue = patch[p], patch[p + 1]
    local want = label_text(plabel)
    local found
    for k = 1, target.n, 2 do
      if label_text(target[k]) == want then
        found = k
        break
      end
    end
    if found then
      if pvalue.t == NULL then
        table.remove(target, found + 1)
        table.remove(target, found)
        target.n = target.n - 2
      else
        target[found + 1] = merge_patch(target[found + 1], pvalue, depth + 1)
      end
    elseif pvalue.t ~= NULL then
      target[target.n + 1] = plabel
      if pvalue.t ~= OBJECT then
        target[target.n + 2] = pvalue
      else
        target[target.n + 2] = merge_patch({ t = NULL }, pvalue, depth + 1)
      end
      target.n = target.n + 2
    end
  end
  return target
end

---json_patch's merge (RFC 7396).
function M.patch(target, patch)
  return merge_patch(target, patch, 0)
end

---The 1-based character position of the first error in a text, 0 when it is JSON
---(json_error_position).
---@param s string
---@return integer
function M.error_position(s)
  local node, e = M.parse(s)
  if node then
    return 0
  end
  local pos = 0
  for k = 1, e do
    local c = byte(s, k)
    if not c then
      break
    end
    if c < 0x80 or c >= 0xc0 then
      pos = pos + 1
    end
  end
  return pos + 1
end

---The -> and ->> operators (jsonExtractFunc with JSON_ABPATH): the value at path in
---json, as JSON (->) or as an SQL value (->>). The path may be abbreviated: a key, an
---integer index (negative from the end) or "[N]".
---@param json flatql.Value
---@param path flatql.Value
---@param sql boolean ->> (an SQL value)
---@return flatql.Value
function M.arrow(json, path, sql)
  local root = M.arg(json)
  if not root or path == T.NULL then
    return T.NULL
  end
  local z = T.totext(path) --[[@as string]]
  local p
  if byte(z, 1) == 36 then -- $
    p = sub(z, 2)
  elseif T.typeof(path) == "integer" then
    p = byte(z, 1) == 45 and ("[#" .. z .. "]") or ("[" .. z .. "]")
  elseif not find(z, "[^%w_]") then
    p = "." .. z
  elseif byte(z, 1) == 91 and #z >= 3 and byte(z, #z) == 93 then
    p = z
  else
    p = '."' .. z .. '"'
  end
  local node, kind = M.lookup(root, p, 1)
  if not node then
    if kind == NOTFOUND then
      return T.NULL
    end
    M.path_error(z, kind)
  end
  ---@cast node table
  if sql then
    return M.sql(node, true)
  end
  return T.json(M.text(node))
end

---json_insert / json_replace / json_set / json_array_insert (jsonInsertIntoBlob): json
---with each PATH, VALUE pair applied in turn. NULL for a NULL json; a NULL path skips
---its pair.
---@param name string the function's name after "json_", for the error
---@param edit "ins"|"repl"|"set"|"ains"
---@return flatql.Value
function M.edit(name, edit, json, ...)
  local n = select("#", ...)
  if n % 2 == 1 then
    E.raise("ERROR", "json_%s() needs an odd number of arguments", name)
  end
  local root = M.arg(json, n > 0)
  if not root then
    return T.NULL
  end
  local args = { ... }
  for k = 1, n, 2 do
    local path = args[k]
    if path ~= T.NULL then
      local z = T.totext(path) --[[@as string]]
      if byte(z, 1) ~= 36 then
        M.path_error(z)
      end
      local ins = M.node(args[k + 1])
      local kind
      if #z == 1 then
        if edit == "repl" or edit == "set" then
          root = ins
        elseif edit == "ains" then
          kind = NOTARRAY
        end
      else
        local _
        _, kind = M.lookup(root, z, 2, edit, ins)
      end
      if kind and kind ~= NOTFOUND then
        M.path_error(z, kind)
      end
    end
  end
  return T.json(M.text(root))
end

---json_remove(json, PATH, ...) (jsonRemoveFunc): json without the elements at the paths;
---NULL for a NULL path or '$'. json(X) is json_remove(X).
function M.remove(json, ...)
  local n = select("#", ...)
  local root = M.arg(json, n > 0)
  if not root then
    return T.NULL
  end
  local args = { ... }
  for k = 1, n do
    local path = args[k]
    if path == T.NULL then
      return T.NULL
    end
    local z = T.totext(path) --[[@as string]]
    if byte(z, 1) ~= 36 then
      M.path_error(z)
    end
    if #z == 1 then
      return T.NULL
    end
    local _, kind = M.lookup(root, z, 2, "del")
    if kind and kind ~= NOTFOUND then
      M.path_error(z, kind)
    end
  end
  return T.json(M.text(root))
end

---json_extract(json, PATH, ...) (jsonExtractFunc): with one path the value there (an
---array or object as JSON, others as SQL values), NULL when there is none; with more, a
---JSON array of them (null where there is none).
function M.extract(json, ...)
  local n = select("#", ...)
  if n < 1 then
    return T.NULL
  end
  local root = M.arg(json)
  if not root then
    return T.NULL
  end
  local args = { ... }
  local out = {}
  for k = 1, n do
    local path = args[k]
    if path == T.NULL then
      return T.NULL
    end
    local z = T.totext(path) --[[@as string]]
    if byte(z, 1) ~= 36 then
      M.path_error(z)
    end
    local node, kind = M.lookup(root, z, 2)
    if not node then
      if kind ~= NOTFOUND then
        M.path_error(z, kind)
      end
      if n == 1 then
        return T.NULL
      end
      out[k] = "null"
    elseif n == 1 then
      return M.sql(node)
    else
      out[k] = M.text(node)
    end
  end
  return T.json("[" .. concat(out, ",") .. "]")
end

---The node at an optional path (json_type, json_array_length): nil when there is none.
---An argument that is not '$...' is a bad path (with at, the text it stands for).
function M.at(root, path, at)
  if path == nil then
    return root
  end
  if path == T.NULL then
    return nil
  end
  local z = T.totext(path) --[[@as string]]
  local node, kind
  if byte(z, 1) == 36 then
    node, kind = M.lookup(root, z, 2)
  else
    node, kind = M.lookup(root, at or z, 1)
  end
  if not node and kind ~= NOTFOUND then
    M.path_error(z, kind)
  end
  return node
end

-- json_each and json_tree (json.c jsonEachFilter, jsonEachNext, jsonEachColumn) ---------

-- A node's JSONB size: its header (1, 2, 3 or 5 bytes as its payload needs,
-- jsonBlobAppendNode; a container's header is shrunk to fit at its end,
-- jsonBlobChangePayloadSize) and its payload (a scalar's text as kept, a container's
-- elements). size[node], and for each element its offset, its label and its index
-- (info[node] = { off, label?, idx? }), the label's offset too.
local function layout(root)
  local size, info = {}, {}
  local function measure(node)
    local p = 0
    if node.t == ARRAY or node.t == OBJECT then
      for k = 1, node.n do
        p = p + measure(node[k])
      end
    else
      p = node.s and #node.s or 0
    end
    local h = p <= 11 and 1 or p <= 0xff and 2 or p <= 0xffff and 3 or 5
    size[node] = h + p
    return h + p
  end
  local function place(node, off)
    info[node] = info[node] or {}
    info[node].off = off
    if node.t == ARRAY or node.t == OBJECT then
      local p = 0
      for k = 1, node.n do
        p = p + size[node[k]]
      end
      local at = off + (p <= 11 and 1 or p <= 0xff and 2 or p <= 0xffff and 3 or 5)
      for k = 1, node.n do
        local c = node[k]
        info[c] = { off = at }
        if node.t == OBJECT and k % 2 == 0 then
          info[c].label = node[k - 1]
        elseif node.t == ARRAY then
          info[c].idx = k - 1
        end
        place(c, at)
        at = at + size[c]
      end
    end
  end
  measure(root)
  place(root, 0)
  return info
end

-- The name of an element in a path (jsonAppendPathName): [k], .label, or ."label" when
-- the label is not a letter and letters or digits.
local function path_name(label, k)
  if not label then
    return "[" .. k .. "]"
  end
  local z = label.s or ""
  if z ~= "" and find(z, "^%a%w*$") then
    return "." .. z
  end
  local out, i, n = { '."' }, 1, #z
  while i <= n do
    local c = sub(z, i, i)
    if c == "\\" and label.t ~= TEXTRAW and i < n then
      out[#out + 1] = c
      i = i + 1
      c = sub(z, i, i)
    elseif c == '"' or c == "\\" then
      out[#out + 1] = "\\"
    end
    out[#out + 1] = c
    i = i + 1
  end
  out[#out + 1] = '"'
  return concat(out)
end

---The rows of json_each (recursive: json_tree) of v below root (a path, "$" when nil):
---key, value, type, atom, id, parent, fullkey, path, json, root. None when v or root is
---NULL or the path finds nothing; "malformed JSON" and "bad JSON path" as SQLite's.
---@param v flatql.Value
---@param root flatql.Value?
---@param recursive boolean
---@return table[]
function M.each(v, root, recursive)
  local rows = {}
  if v == T.NULL or root == T.NULL then
    return rows
  end
  local tree = M.arg(v) --[[@as table]]
  local jtext = T.is_json(v) and v.s or T.totext(v)
  local info = layout(tree)
  local base = root == nil and "$" or T.totext(root --[[@as flatql.Value]]) --[[@as string]]
  local node, via = tree, nil ---@type table, table? via: the found element's info
  if byte(base, 1) ~= 36 then
    M.path_error(base)
  elseif #base > 1 then
    local found, kind = M.lookup(tree, base, 2)
    if not found then
      if kind == NOTFOUND then
        return rows
      end
      M.path_error(base)
      return rows
    end
    node, via = found, info[found]
  end
  ---@param key flatql.Value
  ---@param val table
  local function row(key, val, id, parent, fullkey, path)
    local container = val.t == ARRAY or val.t == OBJECT
    rows[#rows + 1] = {
      key,
      M.sql(val),
      TYPE_NAME[val.t],
      container and T.NULL or M.sql(val),
      id,
      parent,
      fullkey,
      path,
      jtext,
      base,
    }
  end
  -- The children of container (whose row's id is head, full key fullkey) and, recursive,
  -- theirs.
  local function children(container, head, fullkey)
    local obj = container.t == OBJECT
    local k, step = 1, obj and 2 or 1
    while k <= container.n do
      local val = container[k + step - 1]
      local label = obj and container[k] or nil
      local id = info[label or val].off
      local key = label and M.sql(label) or (k - 1)
      local name = fullkey .. path_name(label, k - 1)
      row(key, val, id, recursive and head or T.NULL, name, fullkey)
      if recursive and (val.t == ARRAY or val.t == OBJECT) then
        children(val, id, name)
      end
      k = k + step
    end
  end
  local id = (via and via.label) and info[via.label].off or info[node].off
  if recursive then
    -- The root's row (rowid 0): its key as the path found it, its path the longest prefix
    -- of root that finds an element (jsonEachPathLength).
    local key = T.NULL ---@type flatql.Value
    if via and via.label then
      key = M.sql(via.label)
    elseif via and via.idx then
      key = via.idx
    end
    local n = #base
    while n > 1 do
      n = n - 1
      local c = byte(base, n + 1)
      if (c == 91 or c == 46) and M.lookup(tree, sub(base, 1, n), 2) then
        break
      end
    end
    row(key, node, id, T.NULL, base, sub(base, 1, n))
    if node.t == ARRAY or node.t == OBJECT then
      children(node, id, base)
    end
  elseif node.t == ARRAY or node.t == OBJECT then
    children(node, nil, base)
  else
    row(T.NULL, node, id, T.NULL, base, base)
  end
  return rows
end

return M
