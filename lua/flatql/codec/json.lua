-- JSON with comments (ARCHITECTURE.md#storage-and-cst, design 8.2): RFC 8259, plus //
-- and /* */ comments and trailing commas (JSONC), read from .json and .jsonc alike. One
-- scanner serves two outputs: the CST (codec/cst.lua; parse) and the values only
-- (decode). A table is an array of objects: a record per object, a field per member; or an
-- object whose member rows is such an array and whose $schema says that the others describe it
-- (JSON Schema): what is around the records is then the document's head and tail. Any other
-- JSON parses (its document has no records) but does not decode as a table.
--
-- Values of fields: strings decoded; numbers as their literal (ctx.number makes them
-- values, design 13.8); true, false, null; a nested array or object as its text
-- (ctx.nested). In a record a key appears once; nested objects may repeat keys (RFC 8259
-- leaves it open, and JSONTestSuite accepts it).
local M = {}

local T = require("flatql.types")
local U8 = require("flatql.utf8util")
local txt = require("flatql.codec.text")
local cst = require("flatql.codec.cst")
local jsonvalue = require("flatql.jsonvalue")

local byte, sub, find, char = string.byte, string.sub, string.find, string.char
local concat, digits = table.concat, txt.digits
local NULL = T.NULL

local MAX_DEPTH = 512
local NO_TABLE = "a table is an array of objects, or an object with $schema and rows"

local ESCAPES = { [34] = '"', [92] = "\\", [47] = "/", [98] = "\b", [102] = "\f", [110] = "\n" }
ESCAPES[114], ESCAPES[116] = "\r", "\t"

-- The scanner. cst: keep text and build records; else build values only.
local function scan(text, ctx, want_cst)
  local file = ctx and ctx.file
  if not (ctx and ctx.checked) then
    txt.check(text, file)
  end
  local nul = find(text, "\0", 1, true)
  if nul then
    txt.fail(text, file, nul, "a NUL byte is not JSON")
  end
  local n = #text
  local integers, wanted = not want_cst and ctx and ctx.integers, ctx and ctx.wanted
  local number = ctx and ctx.number or function(lit, _)
    return lit
  end
  local nested = ctx and ctx.nested or function(raw, _)
    return raw
  end

  local function fail(pos, fmt, ...)
    txt.fail(text, file, pos, fmt, ...)
  end

  -- Whitespace and comments from i: the index after them.
  local function skip(i)
    local first = byte(text, i)
    if first == 32 then -- (the usual: none, or one space)
      i = i + 1
      first = byte(text, i)
    end
    if first and first > 32 and first ~= 47 then
      return i
    end
    while true do
      local _, e = find(text, "^[ \t\r\n]+", i)
      if e then
        i = e + 1
      end
      local c, c2 = byte(text, i, i + 1)
      if c == 47 and c2 == 47 then -- //
        local nl = find(text, "\n", i + 2, true)
        i = nl or (n + 1)
      elseif c == 47 and c2 == 42 then -- /*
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

  -- Same-line trivia from i: spaces, tabs and comments, not the line's end.
  local function skip_inline(i)
    while true do
      local _, e = find(text, "^[ \t]+", i)
      if e then
        i = e + 1
      end
      local c, c2 = byte(text, i, i + 1)
      if c == 47 and c2 == 47 then
        local nl = find(text, "\r?\n", i + 2)
        i = nl or (n + 1)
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

  -- A string at i (its opening quote): the index after it, and its value when decode.
  local function str(i, decode)
    local j = i + 1
    -- A short one of plain characters (a key, most of the time), then any.
    for k = j, j + 15 do
      local c = byte(text, k)
      if c == 34 then
        return k + 1, decode and sub(text, j, k - 1)
      elseif not c or c == 92 or c < 32 then
        break
      end
    end
    local pieces = decode and {} or nil
    while true do
      local k = find(text, '["\\\1-\31]', j)
      if not k then
        fail(i, "unterminated string")
      end
      local c = byte(text, k)
      if pieces and k > j then
        pieces[#pieces + 1] = sub(text, j, k - 1)
      end
      if c == 34 then
        return k + 1, pieces and concat(pieces)
      elseif c ~= 92 then
        fail(k, "a control character in a string must be escaped")
      end
      local e = byte(text, k + 1)
      if e == 117 then -- \u
        local hex = sub(text, k + 2, k + 5)
        if not find(hex, "^%x%x%x%x$") then
          fail(k, "bad \\u escape")
        end
        local cp = tonumber(hex, 16)
        local stop = k + 6
        if cp >= 0xD800 and cp <= 0xDBFF then
          local lo = sub(text, k + 6, k + 11)
          local h2 = lo:match("^\\u(%x%x%x%x)$")
          local cp2 = h2 and tonumber(h2, 16)
          if not cp2 or cp2 < 0xDC00 or cp2 > 0xDFFF then
            fail(k, "a lone surrogate in a \\u escape")
          end
          cp = 0x10000 + (cp - 0xD800) * 1024 + (cp2 - 0xDC00)
          stop = k + 12
        elseif cp >= 0xDC00 and cp <= 0xDFFF then
          fail(k, "a lone surrogate in a \\u escape")
        end
        if pieces then
          pieces[#pieces + 1] = U8.encode(cp)
        end
        j = stop
      else
        local r = ESCAPES[e]
        if not r then
          fail(k, "bad escape")
        end
        if pieces then
          pieces[#pieces + 1] = r
        end
        j = k + 2
      end
    end
  end

  -- A number at i: the index after it.
  local function num(i)
    local j = i
    if byte(text, j) == 45 then -- -
      j = j + 1
    end
    local c = byte(text, j)
    if c == 48 then
      j = j + 1
    elseif c and c >= 49 and c <= 57 then
      local _, e = find(text, "^%d*", j + 1)
      j = e + 1
    else
      fail(i, "bad number")
    end
    if byte(text, j) == 46 then -- .
      local _, e = find(text, "^%d+", j + 1)
      if not e then
        fail(i, "bad number")
      end
      j = e + 1
    end
    c = byte(text, j)
    if c == 101 or c == 69 then -- e E
      local _, e = find(text, "^[+-]?%d+", j + 1)
      if not e then
        fail(i, "bad number")
      end
      j = e + 1
    end
    return j
  end

  local value

  -- An array or object at i, checked: the index after it.
  local function container(i, depth)
    if depth > MAX_DEPTH then
      fail(i, "nested more than %d deep", MAX_DEPTH)
    end
    local open = byte(text, i)
    local close = open == 91 and 93 or 125
    local j = skip(i + 1)
    local keys = nil
    while true do
      if byte(text, j) == close then
        return j + 1
      end
      if open == 123 then
        if byte(text, j) ~= 34 then
          fail(j, "a key must be a string")
        end
        local _
        j, _ = str(j)
        j = skip(j)
        if byte(text, j) ~= 58 then
          fail(j, "':' expected")
        end
        j = skip(j + 1)
      end
      j = value(j, depth + 1)
      j = skip(j)
      local c = byte(text, j)
      if c == 44 then -- , (a trailing one is JSONC)
        j = skip(j + 1)
      elseif c ~= close then
        fail(j, open == 91 and "',' or ']' expected" or "',' or '}' expected")
      end
      local _ = keys
    end
  end

  -- Any value at i: the index after it, its kind.
  function value(i, depth)
    local c = byte(text, i)
    if c == 34 then
      return (str(i)), "string"
    elseif c == 123 then
      return container(i, depth), "object"
    elseif c == 91 then
      return container(i, depth), "array"
    elseif c == 116 and sub(text, i, i + 3) == "true" then
      return i + 4, "true"
    elseif c == 102 and sub(text, i, i + 4) == "false" then
      return i + 5, "false"
    elseif c == 110 and sub(text, i, i + 3) == "null" then
      return i + 4, "null"
    elseif c == 45 or (c and c >= 48 and c <= 57) then
      return num(i), "number"
    elseif not c then
      fail(i, "a value expected, the text ended")
    end
    fail(i, "unexpected character")
  end

  -- A field's value: its token (cst) or its Lua value.
  local function field_value(i)
    local c = byte(text, i)
    if c == 34 then
      local j, s = str(i, true)
      if want_cst then
        return j, { text = sub(text, i, j - 1), kind = "string", data = s }
      end
      return j, s
    end
    if integers and (c == 45 or c and c >= 48 and c <= 57) then
      local v, after = digits(text, c == 45 and i + 1 or i)
      local e = byte(text, after)
      if v and e ~= 46 and e ~= 101 and e ~= 69 and (c ~= 45 or v > 0) then
        return after, c == 45 and -v or v
      end
    end
    local j, kind = value(i, 2)
    if want_cst then
      return j, { text = sub(text, i, j - 1), kind = kind }
    end
    if kind == "number" then
      return j, number(sub(text, i, j - 1))
    elseif kind == "true" then
      return j, true
    elseif kind == "false" then
      return j, false
    elseif kind == "null" then
      return j, NULL
    end
    return j, nested(sub(text, i, j - 1), kind)
  end

  -- A record: the object at i, its members as fields. The index after it.
  local function record(i, columns, seen)
    local parts = { "{" } ---@type (string|table)[]
    local row, keys = {}, {}
    local j0 = i + 1
    local j = skip(j0)
    if want_cst then
      parts[#parts + 1] = sub(text, j0, j - 1)
    end
    while byte(text, j) ~= 125 do
      if byte(text, j) ~= 34 then
        fail(j, "a key must be a string")
      end
      local ks = j
      local key
      j, key = str(j, true)
      if keys[key] then
        fail(ks, "the key %q appears twice in a record", key)
      end
      keys[key] = true
      local ke = j
      j = skip(j)
      if byte(text, j) ~= 58 then
        fail(j, "':' expected")
      end
      j = skip(j + 1)
      local vs = j
      local v
      if wanted and not wanted[key] then
        j = value(j, 2)
      else
        j, v = field_value(j)
      end
      if want_cst then
        local f = { key = key, value = v }
        f.parts = { sub(text, ks, ke - 1), sub(text, ke, vs - 1), v }
        parts[#parts + 1] = f
      else
        row[key] = v
        if not seen[key] then
          seen[key] = true
          columns[#columns + 1] = key
        end
      end
      local after = j
      j = skip(j)
      local c = byte(text, j)
      if c == 44 then
        j = skip(j + 1)
      elseif c ~= 125 then
        fail(j, "',' or '}' expected")
      end
      if want_cst then
        parts[#parts + 1] = sub(text, after, j - 1)
      end
    end
    if want_cst then
      parts[#parts + 1] = "}"
      for _, k in ipairs(parts) do
        if type(k) == "table" and not seen[k.key] then
          seen[k.key] = true
          columns[#columns + 1] = k.key
        end
      end
    end
    return j + 1, parts, row
  end

  -- The document: an array of objects is a table, alone or as an object's rows; anything else
  -- is JSON but no table.
  local start = 1
  if sub(text, 1, 3) == "\239\187\191" then
    start = 4
  end
  local i = skip(start)
  local columns, seen = {}, {}
  local doc = { eol = find(text, "\r\n", 1, true) and "\r\n" or "\n" }
  local function not_table(why, at)
    -- Check the whole text, then say it is no table.
    local j = skip(start)
    if j > n then
      fail(j, "the file is empty")
    end
    j = skip(value(j, 1))
    if j <= n then
      fail(j, "text after the JSON value")
    end
    if want_cst then
      doc.head, doc.tail, doc.records = text, "", nil
      doc.not_table = why
      return doc
    end
    fail(at, "%s", why)
  end
  local records, rows = {}, {}

  -- The array of records at i: the index after it; or nil, why it is none and where.
  local function array(i0)
    local j = i0 + 1
    local lead_from = j
    local trailing = false
    while true do
      local k = skip(j)
      local c = byte(text, k)
      if c == 93 then -- ]
        doc.head = sub(text, 1, i0)
        doc.tail = sub(text, lead_from)
        if want_cst then
          doc.records = records
          doc.trailing_comma = trailing
        end
        return k + 1
      elseif c ~= 123 then
        if c == nil then
          fail(k, "']' expected, the text ended")
        end
        return nil, "a table is an array of objects (this element is no object)", k
      end
      local e, parts, row = record(k, columns, seen)
      local m = skip_inline(e)
      local rec
      if want_cst then
        rec = { lead = sub(text, lead_from, k - 1), parts = parts, pos = k }
      else
        rows[#rows + 1] = row
      end
      if byte(text, m) == 44 then -- ,
        local t = skip_inline(m + 1)
        if want_cst then
          rec.sep, rec.trail = sub(text, e, m), sub(text, m + 1, t - 1)
        end
        lead_from, j = t, t
        trailing = true
      elseif byte(text, skip(m)) == 44 then
        -- the comma after a line break (or a comment): the separator holds them
        local k2 = skip(m)
        local t = skip_inline(k2 + 1)
        if want_cst then
          rec.sep, rec.trail = sub(text, e, k2), sub(text, k2 + 1, t - 1)
        end
        lead_from, j = t, t
        trailing = true
      else
        local k2 = skip(m)
        if byte(text, k2) ~= 93 then
          fail(k2, "',' or ']' expected")
        end
        if want_cst then
          rec.sep, rec.trail = "", sub(text, e, m - 1)
        end
        lead_from, j = m, m
        trailing = false
      end
      if want_cst then
        records[#records + 1] = cst.index(rec)
      end
    end
  end

  -- The object at i0 whose member rows is the array: the index after it; or nil, why it is
  -- none and where. The other members are doc.schema, a tree (jsonvalue.lua).
  local function object(i0)
    local schema = { t = "o", keys = {}, map = {} }
    local members = {} -- { key, from, at, to }: where each is, and its value
    local found = false
    local j = skip(i0 + 1)
    while byte(text, j) ~= 125 do
      if byte(text, j) ~= 34 then
        fail(j, "a key must be a string")
      end
      local ks = j
      local key
      j, key = str(j, true)
      j = skip(j)
      if byte(text, j) ~= 58 then
        fail(j, "':' expected")
      end
      j = skip(j + 1)
      members[#members + 1] = { key = key, from = ks, at = j }
      if schema.map[key] or key == "rows" and found then
        return nil, ("a table's object has the key %q once"):format(key), ks
      elseif key == "rows" then
        if byte(text, j) ~= 91 then
          return nil, "a table's rows are an array of objects (a [ was expected)", j
        end
        found = true
        local e, why, at = array(j)
        if not e then
          return nil, why, at
        end
        j = e
        doc.indent = sub(text, 1, ks - 1):match("[^\n]*$"):match("^[ \t]*")
      else
        local e = value(j, 2)
        schema.keys[#schema.keys + 1] = key
        schema.map[key] = assert(jsonvalue.parse(sub(text, j, e - 1)))
        j = e
      end
      members[#members].to = j - 1
      j = skip(j)
      local c = byte(text, j)
      if c == 44 then
        j = skip(j + 1)
      elseif c ~= 125 then
        fail(j, "',' or '}' expected")
      end
    end
    local named = schema.map["$schema"]
    if not found or not named or named.t ~= "s" then
      return nil, NO_TABLE, i0
    end
    doc.schema, doc.members = schema, members
    return j + 1
  end

  local c0 = byte(text, i)
  local after, why, at
  if c0 == 91 then
    after, why, at = array(i)
  elseif c0 == 123 then
    after, why, at = object(i)
  else
    why, at = NO_TABLE, i
  end
  if not after then
    return not_table(why, at)
  end
  after = skip(after)
  if after <= n then
    fail(after, "text after the JSON value")
  end
  local out = doc
  if want_cst then
    doc.columns = columns
  else
    out = { columns = columns, rows = rows }
    if doc.schema then -- (its text around the rows: storage.describe)
      out.schema, out.head, out.tail = doc.schema, doc.head, doc.tail
    end
  end
  -- LuaJIT's compiled code holds the functions above, and they the text and the rows: let go,
  -- or a large file stays in memory (yaml.lua too).
  text, doc, records, rows, columns, seen = nil, nil, nil, nil, nil, nil
  return out
end

---The CST of a JSON(C) text (codec/cst.lua). doc.records is nil when it is valid JSON
---but no table (doc.not_table says why). Raises CORRUPT at the place of a syntax error.
---@param text string
---@param ctx { file: string? }?
---@return table doc
function M.parse(text, ctx)
  return scan(text, ctx, true)
end

---The values of a JSON(C) table: { columns (keys in first-seen order), rows = { { [key]
---= value } }, schema (an object's members but rows, a tree) } (a missing key is nil, null is
---NULL). Raises CORRUPT. What a stream reads again (storage/stream.lua) has ctx.checked (it is
---UTF-8) and ctx.wanted (the columns to give: { [key] = true or "integer" }; others may be left
---out); ctx.integers: short integers are given as numbers, not through ctx.number.
---@param text string
---@param ctx table? { file, number, nested, checked, wanted, integers }
---@return table
function M.decode(text, ctx)
  return scan(text, ctx, false)
end

-- Encoding --------------------------------------------------------------------------

local SHORT = { ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n" }
SHORT["\r"], SHORT["\t"] = "\\r", "\\t"

---A string as a JSON literal: ", \ and control characters escaped, the rest as it is.
---@param s string
---@return string
function M.quote(s)
  return '"'
    .. s:gsub('[%c"\\]', function(c)
      return SHORT[c] or (c == "\127" and c) or ("\\u%04x"):format(byte(c))
    end)
    .. '"'
end

---A literal for a value: kind "null", "true", "false", "number" (data: its literal,
---given by the storage layer), "string" (data: the string), "tree" (data: a jsonvalue
---tree, written with spaces as new records are) or "json" (data: JSON text).
---@return string text, string kind
function M.encode_value(kind, data)
  if kind == "null" or kind == "true" or kind == "false" then
    return kind, kind
  elseif kind == "tree" then -- a jsonvalue tree
    local KINDS = { o = "object", a = "array", s = "string", n = "number", z = "null" }
    local k = data.t == "b" and (data.v and "true" or "false") or KINDS[data.t]
    return jsonvalue.encode(data, true), k
  elseif kind == "string" then
    return M.quote(data), "string"
  end
  return data, kind
end

-- The indentation that starts the last line of a text ("" when it has no line break).
local function last_indent(s)
  return s:match("\n([ \t]*)$") or s:match("\n([ \t]*)[^\n]*$") or ""
end

---A new record, a line of its own (design 8.8): {"k": v, ...} in the order of columns,
---indented as the record before it (else 2 spaces), with the file's line ending.
---@param doc table
---@param columns string[]
---@param literals table[] { text, kind, data } per column
function M.new_record(doc, columns, literals)
  local prev = doc.records[#doc.records]
  local indent = (doc.indent or "") .. "  "
  if prev and prev.lead:find("\n") then
    indent = last_indent(prev.lead)
  end
  local parts = { "{", "" } ---@type (string|table)[]
  for i, name in ipairs(columns) do
    local v = literals[i]
    local value = { text = v.text, kind = v.kind, data = v.data }
    parts[#parts + 1] = { key = name, parts = { M.quote(name), ": ", value }, value = value }
    parts[#parts + 1] = i < #columns and ", " or ""
  end
  parts[#parts + 1] = "}"
  local lead = doc.eol .. indent
  return { lead = lead, parts = parts, sep = doc.trailing_comma and "," or "", trail = "" }
end

---Before an append: the record now last gets its comma; an empty table gets a line break
---before its ].
function M.prepare_append(doc)
  local last = doc.records[#doc.records]
  if last then
    if last.sep == "" then
      last.sep = ","
    end
  elseif not doc.tail:find("^%s*\n") then
    doc.tail = doc.eol .. (doc.indent or "") .. doc.tail
  end
end

---The parts to insert after a record's last field for a new one, and the field:
---", "key": v" on the record's line, or a line of its own indented as the last field.
function M.new_field(_, rec, key, text, kind, data)
  local value = { text = text, kind = kind, data = data }
  local last = rec.fields[#rec.fields]
  local colon = ": "
  local before = ""
  local at
  if last then
    colon = last.parts[2]
    for i, p in ipairs(rec.parts) do
      if p == last then
        at = i
      end
    end
    before = rec.parts[at - 1]
  end
  local field = { key = key, parts = { M.quote(key), colon, value }, value = value }
  if not last then
    return { field, at = 3 }, field
  end
  -- The space after the record's commas; with a single field, as its colon is spaced.
  local ws = before:match(",([^,]*)$")
  if not ws then
    ws = before:find("\n") and before or (colon:find(" ") and " " or "")
  end
  local after = rec.parts[at + 1]
  local comma, rest = after:match("^([ \t]*,)(.*)$")
  if comma then -- a trailing comma: the new field after it, and one after the new field
    rec.parts[at + 1] = comma
    return { ws, field, "," .. rest, at = at + 2 }, field
  end
  return { "," .. ws, field }, field
end

---A new, empty table: "[" and "]" on lines of their own.
---named: the file's name, for an object whose $schema is the file itself.
---@param named string?
function M.new_document(named)
  if named then
    local text = '{\n  "$schema": %s,\n  "rows": [\n  ]\n}\n'
    return scan(text:format(M.quote(named):gsub("%%", "%%%%")), nil, true)
  end
  return { head = "[", records = {}, tail = "\n]\n", eol = "\n", trailing_comma = false }
end

-- The comments of a JSONC text, in order: { text, at } (strings skipped; a // comment
-- without its line ending or trailing spaces).
local function comments_of(s)
  local out, i, n = {}, 1, #s
  while i <= n do
    local c, d = byte(s, i), byte(s, i + 1)
    if c == 34 then -- a string: to its closing quote
      i = i + 1
      while i <= n do
        local e = byte(s, i)
        if e == 92 then
          i = i + 2
        else
          i = i + 1
          if e == 34 then
            break
          end
        end
      end
    elseif c == 47 and d == 47 then
      local e = find(s, "\n", i, true) or n + 1
      out[#out + 1] = { text = (sub(s, i, e - 1):gsub("%s+$", "")), at = i, stop = e - 1 }
      i = e
    elseif c == 47 and d == 42 then
      local e = find(s, "*/", i + 2, true)
      e = e and e + 1 or n
      out[#out + 1] = { text = sub(s, i, e), at = i, stop = e }
      i = e + 1
    else
      i = i + 1
    end
  end
  return out
end

-- A record's comments: in the strings of its layout (a value's stay in its text).
local function record_comments(rec)
  local out = {}
  local function add(text)
    for _, c in ipairs(comments_of(text)) do
      out[#out + 1] = c
    end
  end
  local function walk(parts)
    for _, p in ipairs(parts) do
      if type(p) == "string" then
        add(p)
      elseif p.parts then
        walk(p.parts)
      end
    end
  end
  add(rec.lead)
  walk(rec.parts)
  add(rec.sep or "")
  add(rec.trail or "")
  return out
end

-- Comments, a line each, indented.
local function comment_lines(list, indent, eol)
  local out = {}
  for k, c in ipairs(list) do
    out[k] = indent .. c.text .. eol
  end
  return table.concat(out)
end

---VACUUM (design 8.8): a new, empty document in the canonical layout, with the old one's
---line ending, byte order mark and the comments before its [ and around its ]; and the
---function that gives each new record (appended since, from the same row) the comments of
---its old one, wherever they were in it, on lines before it.
---@param old table
---@return table doc, fun(olds: table[])
function M.vacuum(old)
  local eol = old.eol or "\n"
  local head, tail = old.head or "", old.tail or ""
  local bom = sub(head, 1, 3) == "\239\187\191" and "\239\187\191" or ""
  -- The ] of the tail: the first outside its comments.
  local tc = comments_of(tail)
  local close
  local at = 1
  while true do
    local k = find(tail, "]", at, true)
    if not k then
      break
    end
    local inside = false
    for _, c in ipairs(tc) do
      inside = inside or (k >= c.at and k <= c.stop)
    end
    if not inside then
      close = k
      break
    end
    at = k + 1
  end
  local before, after = {}, {}
  for _, c in ipairs(tc) do
    if close and c.at > close then
      after[#after + 1] = c
    else
      before[#before + 1] = c
    end
  end
  local doc = {
    head = bom .. comment_lines(comments_of(head), "", eol) .. "[",
    records = {},
    tail = eol .. comment_lines(before, "  ", eol) .. "]" .. eol .. comment_lines(after, "", eol),
    eol = eol,
    trailing_comma = false,
  }
  if old.schema then -- the members around its rows stay as they are
    local indent = old.indent
    doc.schema, doc.indent, doc.head = old.schema, indent, head
    doc.tail = eol .. comment_lines(before, indent .. "  ", eol) .. indent .. sub(tail, close)
  end
  return doc,
    function(olds)
      for i, rec in ipairs(doc.records) do
        local o = olds[i]
        local cs = o and record_comments(o) or {}
        if #cs > 0 then
          local indent = rec.lead:match("[ \t]*$")
          rec.lead = eol .. comment_lines(cs, indent, eol) .. indent
        end
      end
    end
end

---ALTER TABLE's change to the keys of every record: op { op = "rename", old, new }, {
---op = "drop", name } or { op = "add", name } (nothing: a missing key reads as the
---column's DEFAULT). Returns false when the text does not change.
function M.alter(doc, op)
  if op.op == "add" then
    return false
  end
  if op.op == "rename" then
    cst.rename_key(doc, op.old, op.new, function(_, name)
      return M.quote(name)
    end)
  elseif op.op == "drop" then
    cst.drop_key(doc, op.name, function(rec, at)
      -- The only field gone: the comma after it goes too ({"a": 1,} -> {}).
      if #rec.fields == 0 and type(rec.parts[at]) == "string" then
        rec.parts[at] = rec.parts[at]:gsub("^(%s*),", "%1", 1)
      end
    end)
  end
end

-- The members of a schema whose own are on lines of their own; the others are on their key's.
local EXPANDED = { properties = { rows = { items = { properties = {} } } } }

local function pretty(node, indent, step, eol, expanded)
  if node.t ~= "o" or not (expanded and node.keys[1]) then
    return jsonvalue.encode(node, true)
  end
  local inner, lines = indent .. step, {}
  for i, k in ipairs(node.keys) do
    local v = pretty(node.map[k], inner, step, eol, expanded[k])
    lines[i] = inner .. M.quote(k) .. ": " .. v
  end
  return "{" .. eol .. concat(lines, "," .. eol) .. eol .. indent .. "}"
end

---The text around a table's rows with other members (its $schema and what follows): those that
---say the same keep their text, a new one goes after the one before it. The first is there.
---@param head string the document's
---@param tail string
---@param members table[] { key, node: a tree, or false for none }
---@return string head, string tail
function M.describe(head, tail, members)
  local text = head .. tail
  local doc = scan(text, nil, true)
  local at, edits = {}, {}
  for i, m in ipairs(doc.members) do
    at[m.key], m.i = m, i
  end
  local step = doc.indent ~= "" and doc.indent or "  "
  local prev, ending -- ending: the last member, when it goes
  for _, want in ipairs(members) do
    if not want[2] and at[want[1]] and at[want[1]].i == #doc.members then
      ending = at[want[1]]
    end
  end
  for _, want in ipairs(members) do
    local key, node = want[1], want[2]
    local m = at[key]
    if m and node then
      if jsonvalue.encode(doc.schema.map[key]) ~= jsonvalue.encode(node) then
        local new = pretty(node, doc.indent, step, doc.eol, EXPANDED[key])
        edits[#edits + 1] = { m.at, m.to, new }
      end
      prev = m
    elseif node then
      local new = pretty(node, doc.indent, step, doc.eol, EXPANDED[key])
      new = doc.eol .. doc.indent .. M.quote(key) .. ": " .. new
      -- After the comma and the comment on its line; the last member has none.
      local _, comma = find(text, "^%s*,", prev.to + 1)
      if comma and not (ending and ending.i == prev.i + 1) then
        local _, note = find(text, "^[ \t]*//[^\r\n]*", comma + 1)
        note = note or select(2, find(text, "^[ \t]*/%*[^\n]-%*/", comma + 1)) or comma
        edits[#edits + 1] = { note + 1, note, new .. "," }
      else
        edits[#edits + 1] = { prev.to + 1, prev.to, "," .. new }
      end
    elseif m and m == ending then
      edits[#edits + 1] = { doc.members[m.i - 1].to + 1, m.to, "" }
    elseif m then
      edits[#edits + 1] = { m.from, doc.members[m.i + 1].from - 1, "" }
    end
  end
  return cst.edited(head, tail, edits)
end

M.serialize = cst.serialize

local _ = char

return M
