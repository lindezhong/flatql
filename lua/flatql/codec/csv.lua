-- CSV, RFC 4180 (ARCHITECTURE.md#storage-and-cst, design 8.3): a header line of column
-- names, then a record per line; fields separated by a delimiter (ctx.delimiter, default
-- ","); a quoted field may hold the delimiter, quotes (doubled) and line breaks. An
-- unquoted empty field is NULL, "" the empty string. Lines end with CRLF or LF, as the
-- file has them (mixed is kept); a byte order mark is kept. Blank lines at the end of the
-- file are kept as they are, not read as records.
local M = {}

local T = require("flatql.types")
local txt = require("flatql.codec.text")
local cst = require("flatql.codec.cst")

local byte, sub, find = string.byte, string.sub, string.find
local digits = txt.digits
local NULL = T.NULL

local function delimiter(ctx)
  local d = ctx and ctx.delimiter or ","
  if #d ~= 1 or d == '"' or d == "\r" or d == "\n" then
    error(
      ("a CSV delimiter is one character other than a quote or a line break, not %q"):format(d),
      3
    )
  end
  return d
end

-- The records from i on, their values only, put in rows: where the first one is that has a field
-- the scanner has to look at (a doubled quote, a quote in the middle, too few or too many
-- fields), or the end. Without a table for each field.
local function quick(text, i, columns, d, rows, wanted)
  local n, ncol, db = #text, #columns, byte(d)
  local want = {} -- of each column: true, "integer", or false (ctx.wanted)
  for k = 1, ncol do
    want[k] = not wanted or wanted[columns[k]] or false
  end
  local quote = find(text, '"', i, true) or n + 1 -- the next one, and the next delimiter
  local delim = find(text, d, i, true) or n + 1
  while i <= n do
    local at, row = i, {}
    if byte(text, i) == 10 or byte(text, i) == 13 then
      return at -- (a blank line)
    end
    local nl = find(text, "\n", i, true) or n + 1
    for k = 1, ncol do
      if quote < i then
        quote = find(text, '"', i, true) or n + 1
      end
      local j -- after the field
      if quote == i then
        local q = find(text, '"', i + 1, true)
        if not q then
          return at
        end
        if want[k] then
          row[columns[k]] = sub(text, i + 1, q - 1)
        end
        j = q + 1
        if nl < j then
          nl = find(text, "\n", j, true) or n + 1
        end
        if k < ncol and byte(text, j) ~= db then
          return at -- (a doubled quote too)
        end
      else
        if delim < i then
          delim = find(text, d, i, true) or n + 1
        end
        if quote < nl and quote < delim or (delim < nl) ~= (k < ncol) then
          return at
        end
        j = k < ncol and delim or nl
        if k == ncol and nl <= n and nl > i and byte(text, nl - 1) == 13 then
          j = nl - 1
        end
        local w = want[k]
        if w then
          local v, after
          if w == "integer" then
            v, after = digits(text, i)
          end
          if not v or after ~= j then
            v = j > i and sub(text, i, j - 1) or NULL
          end
          row[columns[k]] = v
        end
      end
      i = j + 1
      if k == ncol then
        if byte(text, j) == 13 and j + 1 == nl then
          j = nl
        end
        if j ~= nl then
          return at
        end
        i = nl + 1
      end
    end
    rows[#rows + 1] = row
  end
  return i
end

-- The scanner: a line at a time. cst: keep text and build records; else values only.
local function scan(text, ctx, want_cst)
  local file = ctx and ctx.file
  if not (ctx and ctx.checked) then
    txt.check(text, file)
  end
  local d = delimiter(ctx)
  local db = byte(d)
  local n = #text
  local stop = "[" .. (d:find("%p") and "%" .. d or d) .. '\r\n"]'

  local function fail(pos, fmt, ...)
    txt.fail(text, file, pos, fmt, ...)
  end

  -- A line from i: its fields (tokens), the line ending, the index after it.
  local function line(i)
    local fields = {}
    while true do
      local c = byte(text, i)
      local tok
      if c == 34 then -- a quoted field
        local j = i + 1
        local pieces = {}
        while true do
          local q = find(text, '"', j, true)
          if not q then
            fail(i, "a quoted field is not closed")
          end
          pieces[#pieces + 1] = sub(text, j, q - 1)
          if byte(text, q + 1) == 34 then
            pieces[#pieces + 1] = '"'
            j = q + 2
          else
            j = q + 1
            break
          end
        end
        local after = byte(text, j)
        if after and after ~= db and after ~= 13 and after ~= 10 then
          fail(j, "after a closing quote comes the delimiter or the line's end")
        end
        tok = { text = sub(text, i, j - 1), kind = "quoted", data = table.concat(pieces) }
        i = j
      else
        local j = find(text, stop, i) or (n + 1)
        while byte(text, j) == 13 and byte(text, j + 1) ~= 10 do -- a lone CR is data
          j = find(text, stop, j + 1) or (n + 1)
        end
        if byte(text, j) == 34 then
          fail(j, "a quote inside an unquoted field (quote the whole field and double it)")
        end
        local raw = sub(text, i, j - 1)
        tok =
          { text = raw, kind = raw == "" and "empty" or "plain", data = raw == "" and NULL or raw }
        i = j
      end
      fields[#fields + 1] = tok
      local c2 = byte(text, i)
      if c2 == db then
        i = i + 1
      elseif c2 == 13 then
        return fields, "\r\n", i + 2
      elseif c2 == 10 then
        return fields, "\n", i + 1
      else
        return fields, "", i -- the end of the text
      end
    end
  end

  local start = 1
  local bom = ""
  if sub(text, 1, 3) == "\239\187\191" then
    bom, start = "\239\187\191", 4
  end
  if start > n then
    fail(1, "the CSV file is empty: its first line names the columns")
  end
  local names, eol, i = line(start)
  local columns, seen = {}, {}
  for k, f in ipairs(names) do
    local name = f.kind == "empty" and "" or f.data
    if name == "" then
      fail(start, "column %d of the header has no name", k)
    elseif seen[name] then
      fail(start, "the column %q appears twice in the header", name)
    end
    seen[name] = true
    columns[k] = name
  end
  local ncol = #columns
  local doc = {
    head = sub(text, 1, i - 1),
    columns = columns,
    eol = eol ~= "" and eol or "\r\n",
    delimiter = d,
    header = { bom = bom, cells = names, eol = eol }, -- for ALTER TABLE
  }
  local records, rows = {}, {}
  while i <= n do
    if not want_cst then
      i = quick(text, i, columns, d, rows, ctx and ctx.wanted)
    end
    -- Blank lines up to the end of the text are its tail.
    if i > n or not find(text, "[^\r\n]", i) then
      break
    end
    local at = i
    local fields, le, nxt = line(i)
    if #fields ~= ncol then
      fail(at, "%d fields where the header has %d", #fields, ncol)
    end
    if want_cst then
      local parts = {}
      for k, f in ipairs(fields) do
        if k > 1 then
          parts[#parts + 1] = d
        end
        parts[#parts + 1] = { key = columns[k], parts = { f }, value = f }
      end
      records[#records + 1] =
        cst.index({ lead = "", parts = parts, sep = le, trail = "", pos = at })
    else
      local row = {}
      for k, f in ipairs(fields) do
        row[columns[k]] = f.data
      end
      rows[#rows + 1] = row
    end
    i = nxt
  end
  if want_cst then
    doc.records = records
    doc.tail = sub(text, i)
    local _ = bom
    return doc
  end
  return { columns = columns, rows = rows }
end

---The CST of a CSV text (codec/cst.lua). Raises CORRUPT at a malformed place.
---@param text string
---@param ctx { file: string?, delimiter: string? }?
---@return table doc
function M.parse(text, ctx)
  return scan(text, ctx, true)
end

---The values: { columns, rows = { { [column] = text | NULL } } }.
---@param text string
---@param ctx { file: string?, delimiter: string? }?
---@return table
function M.decode(text, ctx)
  return scan(text, ctx, false)
end

---A field's literal: quoted only when it must be (empty text, the delimiter, a quote, a
---line break, spaces at an end); NULL is an empty unquoted field. kind as JSON's
---encode_value; numbers and booleans come as their text.
---@return string text, string kind, any data
function M.encode_value(kind, data, d)
  d = d or ","
  if kind == "null" then
    return "", "empty", NULL
  elseif kind == "true" or kind == "false" then
    return kind, "plain", kind
  end
  local s = data
  if kind == "tree" then -- a jsonvalue tree: its compact text in the field
    s = require("flatql.jsonvalue").encode(data)
  end -- "json": JSON text as it is
  if s == "" or s:find('["\r\n]') or s:find(d, 1, true) or s:find("^%s") or s:find("%s$") then
    return '"' .. s:gsub('"', '""') .. '"', "quoted", s
  end
  return s, "plain", s
end

---A new record, a line in the file's line ending.
function M.new_record(doc, columns, literals)
  local parts = {}
  for k, name in ipairs(columns) do
    if k > 1 then
      parts[#parts + 1] = doc.delimiter
    end
    local v = literals[k]
    local value = { text = v.text, kind = v.kind, data = v.data }
    parts[#parts + 1] = { key = name, parts = { value }, value = value }
  end
  local sep = doc.next_sep
  if sep == nil then
    sep = doc.eol
  end
  doc.next_sep = nil
  return { lead = "", parts = parts, sep = sep, trail = "" }
end

---Before an append: the last line (or the header) gets its line ending; when the file did
---not end with one, neither does it after.
function M.prepare_append(doc)
  local last = doc.records[#doc.records]
  local ending
  if last then
    if last.sep == "" then
      last.sep, ending = doc.eol, ""
    end
  elseif not doc.head:find("\n$") then
    doc.head, ending = doc.head .. doc.eol, ""
  end
  doc.next_sep = ending
end

---CSV has a value for every column (ALTER TABLE ... ADD COLUMN gives every line one).
function M.new_field()
  error("a CSV record has a field for every column")
end

---A new file: the header line, CRLF line endings (RFC 4180).
---@param columns string[]
---@param d string? the delimiter
function M.new_document(columns, d)
  d = d or ","
  local names = {}
  for k, c in ipairs(columns) do
    names[k] = (M.encode_value("string", c, d))
  end
  return {
    head = table.concat(names, d) .. "\r\n",
    records = {},
    tail = "",
    eol = "\r\n",
    delimiter = d,
    columns = columns,
  }
end

---VACUUM (design 8.8): a new, empty document, its header written anew (names quoted only
---when they must be) in the old one's byte order mark, line ending and delimiter.
---@param old table
---@param columns string[]
---@param d string? the delimiter
---@return table doc
function M.vacuum(old, columns, d)
  local doc = M.new_document(columns, old.delimiter or d)
  local eol = old.eol or doc.eol
  local bom = old.header and old.header.bom or ""
  doc.head = bom .. doc.head:gsub("\r\n$", "") .. eol
  doc.eol = eol
  return doc
end

---ALTER TABLE's change to the columns (as JSON's alter; "add" with op.literal, the
---DEFAULT's): the header line written again, its other names as they were; each line
---loses or gains its field.
function M.alter(doc, op)
  local d = doc.delimiter
  local h = doc.header
  if not h then -- a new document's: from its names
    h = { bom = "", cells = {}, eol = doc.head:match("\r?\n$") or "" }
    for k, c in ipairs(doc.columns) do
      local text, kind = M.encode_value("string", c, d)
      h.cells[k] = { text = text, kind = kind, data = c }
    end
    doc.header = h
  end
  local function cell(name)
    local text, kind = M.encode_value("string", name, d)
    return { text = text, kind = kind, data = name }
  end
  if op.op == "rename" then
    for k, c in ipairs(h.cells) do
      if c.data == op.old then
        h.cells[k] = cell(op.new)
      end
    end
    cst.rename_key(doc, op.old, op.new, function()
      return ""
    end)
  elseif op.op == "drop" then
    for k = #h.cells, 1, -1 do
      if h.cells[k].data == op.name then
        table.remove(h.cells, k)
      end
    end
    cst.drop_key(doc, op.name)
  else
    h.cells[#h.cells + 1] = cell(op.name)
    local v = op.literal
    for _, rec in ipairs(doc.records) do
      local value = { text = v.text, kind = v.kind, data = v.data }
      local f = { key = op.name, parts = { value }, value = value }
      rec.parts[#rec.parts + 1] = d
      rec.parts[#rec.parts + 1] = f
      rec.fields[#rec.fields + 1] = f
      rec.by_name[op.name] = f
    end
    doc.columns[#doc.columns + 1] = op.name
  end
  local texts = {}
  for k, c in ipairs(h.cells) do
    texts[k] = c.text
  end
  doc.head = h.bom .. table.concat(texts, d) .. h.eol
end

M.serialize = cst.serialize

return M
