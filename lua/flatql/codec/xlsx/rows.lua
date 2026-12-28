-- The rows of a sheet's table as a concrete syntax tree (codec/cst.lua): a record is a <row>, a
-- field's value a cell's <c>, all else text as it was. What an INSERT and an UPDATE put there: the
-- value as Excel holds it, in the style of the cell it replaces, or of the one above.
--
--   doc { head, records, tail, columns; book, sheet, layout (sheet.lua), col = { [name] = its
--         column's number }, added (whether rows were added), place(r) }
--   record { ..., r = its row's number }; what is in a row beside the table's columns: { text, c }
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local X = require("flatql.codec.xlsx.xml")
local S = require("flatql.codec.xlsx.sheet")
local styles = require("flatql.codec.xlsx.styles")
local cst = require("flatql.codec.cst")
local jsonvalue = require("flatql.jsonvalue")

local NULL = T.NULL
local unpack = rawget(_G, "unpack") or rawget(table, "unpack") -- 5.1 / 5.2+
local sub, find, format = string.sub, string.find, string.format

M.MAX_ROW = 1048576
M.MAX_TEXT = 32767

-- The number formats of dates flatql gives a cell: as it writes them in text.
M.FORMATS = {
  date = "yyyy\\-mm\\-dd",
  time = "hh:mm:ss",
  timestamp = "yyyy\\-mm\\-dd\\ hh:mm:ss",
}

-- Reading -----------------------------------------------------------------------------------

---A sheet's text with the reference of each row and cell written, which may be left out.
---@param text string
---@return string
function M.numbered(text)
  local init, stop = S.data(text)
  if not init then
    return text
  end
  local out, from = { sub(text, 1, init - 1) }, init
  for s, e, r, tag, a, b in S.rows(text, init, stop) do
    out[#out + 1] = sub(text, from, s - 1)
    out[#out + 1] = X.attr(tag, "r") and tag or X.set_attr(tag, "r", r)
    local at = s + #tag
    for cs, _, c, attrs in S.cells(text, a, b) do
      out[#out + 1] = sub(text, at, cs + 1)
      at = cs + 2
      if not X.attr(attrs, "r") then
        out[#out + 1] = format(' r="%s%d"', S.letters(c), r)
      end
    end
    out[#out + 1] = sub(text, at, e)
    from = e + 1
  end
  out[#out + 1] = sub(text, from)
  return table.concat(out)
end

---A sheet with its rows as records; nil and why when it is no table.
---@param book table
---@param sheet table
---@return table? doc, string? why
function M.parse(book, sheet)
  local t, why = book:decode(sheet, true) -- (what it cannot be read for, said once)
  if not t then
    return nil, why
  end
  local text = M.numbered(book:part(sheet.part))
  book:forget(sheet.part)
  local layout = t.layout
  local init, stop = S.data(text)
  ---@cast init integer
  local records, from, head = {}, 1, ""
  local n = 0
  for s, e, r, tag, a, b in S.rows(text, init, stop) do
    if r == layout.row then
      head, from = sub(text, 1, e), e + 1
    elseif r == t.at[n + 1] then
      n = n + 1
      local parts, at = { tag }, a ---@type any[], integer
      for cs, ce, c, attrs, inner in S.cells(text, a, b) do
        if cs > at then
          parts[#parts + 1] = sub(text, at, cs - 1)
        end
        local cell, key = { text = sub(text, cs, ce), c = c }, layout.at[c]
        if key then
          cell.kind, cell.data = "value", inner == "" and NULL or (S.value(book, attrs, inner))
          cell = { key = key, c = c, value = cell, parts = { cell } }
        end
        parts[#parts + 1], at = cell, ce + 1
      end
      parts[#parts + 1] = sub(text, at, e)
      records[n] =
        cst.index({ lead = sub(text, from, s - 1), parts = parts, sep = "", trail = "", r = r })
      from = e + 1
    end
  end
  local doc = {
    head = head,
    records = records,
    tail = sub(text, from),
    eol = "",
    columns = { unpack(layout.names) },
    book = book,
    sheet = sheet,
    layout = layout,
    col = {},
  }
  for c, name in pairs(layout.at) do
    doc.col[name] = c
  end
  doc.place = function(r)
    return format("sheet %s, row %d: ", sheet.name, doc.records[r].r)
  end
  return doc
end

-- Writing -----------------------------------------------------------------------------------

-- Whether a cell's value is computed: LibreOffice writes TRUE as the formula TRUE(), which is none.
local function has_formula(cell)
  return find(cell, "<f[%s/>]") ~= nil and not find(cell, "<f[^>]*>[TF][RA][UL]S?E%(%)</f>")
end

---Raises when a cell has a formula: an UPDATE may not put a value in its place.
---@param doc table
---@param value table
---@param name string
function M.guard(doc, value, name)
  if has_formula(value.text) then
    E.raise(
      "ERROR",
      "cannot update %s: cell %s of sheet %s has a formula",
      name,
      X.attr(value.text, "r"),
      doc.sheet.name
    )
  end
end

-- How many digits of a decimal count: Excel keeps 15.
local function significant(s)
  return #s:gsub("[eE].*$", ""):gsub("[^%d]", ""):gsub("^0+", ""):gsub("0+$", "")
end

local function text_cell(s)
  local n = #s:gsub("[\128-\191]", "") + select(2, s:gsub("[\240-\247]", "")) -- (UTF-16 units)
  if n > M.MAX_TEXT then
    E.raise("ERROR", "a cell holds %d characters, not %d", M.MAX_TEXT, n)
  end
  return ' t="inlineStr"', '<is><t xml:space="preserve">' .. X.of_text(s) .. "</t></is>"
end

-- A cell's type and content, and what its style is to show: a kind of date, false for a number,
-- nil for what a format does not change.
local function content(doc, kind, data, v)
  local t = T.typeof(v)
  if kind == "null" then
    return "", ""
  elseif kind == "true" or kind == "false" then
    return ' t="b"', kind == "true" and "<v>1</v>" or "<v>0</v>"
  elseif
    kind == "number"
    and t ~= "decfloat"
    and not (t == "decimal" and significant(data) > 15)
  then
    if t == "real" then
      data = T.format_real(v.n):gsub("%.0$", ""):gsub("%.0e", "e")
    end
    return "", "<v>" .. data .. "</v>", false
  elseif T.is_datetime(v) then
    local x, shows = S.serial(v, doc.book.since1904)
    if x then
      return "", "<v>" .. T.format_real(x):gsub("%.0$", "") .. "</v>", shows
    end
  elseif kind == "tree" then
    data = jsonvalue.encode(data, true)
  end
  return text_cell(data)
end

-- A style that shows what a cell now holds: s itself when it does.
local function styled(book, s, shows)
  local all = book:styles()
  if shows == nil or all.kinds[s] == (shows or nil) then
    return s
  end
  return styles.with(all, s, shows and M.FORMATS[shows] or nil)
end

local function cell(doc, ref, s, ty, inner, shows)
  s = styled(doc.book, s, shows)
  return format(
    '<c r="%s"%s%s%s',
    ref,
    s ~= 0 and format(' s="%d"', s) or "",
    ty,
    inner == "" and "/>" or ">" .. inner .. "</c>"
  )
end

---A value as a cell's text (storage's literal): the whole <c> in place of an old one; of a new
---one what is in it, its place not known yet (extra).
---@param doc table
---@param kind string
---@param data any
---@param old table?
---@param _ table?
---@param v any the SQL value
---@return string text, string kind, any data, table? extra
function M.encode_value(doc, kind, data, old, _, v)
  local ty, inner, shows = content(doc, kind, data, v)
  if not old then
    return "", "value", v, { ty = ty, inner = inner, shows = shows }
  end
  local s = tonumber(X.attr(old.text, "s")) or 0
  return cell(doc, X.attr(old.text, "r"), s, ty, inner, shows), "value", v
end

-- The style of the cells of a column: of its last row that has a cell there.
local function style_of(doc, name)
  for i = #doc.records, 1, -1 do
    local f = doc.records[i].by_name[name]
    if f then
      return tonumber(X.attr(f.value.text, "s")) or 0
    end
  end
  return 0
end

-- The column of a name; raises when the sheet has none: a declared table's that it lacks.
local function column(doc, key)
  local c = doc.col[key]
  if not c then
    E.raise("UNSUPPORTED", "sheet %s has no column %s to write to", doc.sheet.name, key)
  end
  return c
end

---The parts of a record's new cell, for a column it has none of (cst.add_field).
function M.new_field(doc, rec, key, _, kind, data, extra)
  local c = column(doc, key)
  local text =
    cell(doc, S.letters(c) .. rec.r, style_of(doc, key), extra.ty, extra.inner, extra.shows)
  local value = { text = text, kind = kind, data = data }
  local field = { key = key, c = c, value = value, parts = { value } }
  local at = #rec.parts
  for i = #rec.parts, 2, -1 do
    local p = rec.parts[i]
    if type(p) == "table" and p.c > c then
      at = i
    end
  end
  return { field, at = at }, field
end

-- The row of a number that is in the text after the records, out of it: its tag, and the cells it
-- has by column; nil when there is none.
local function take_row(doc, r)
  for s, e, n, tag, a, b in S.rows(doc.tail, 1, #doc.tail) do
    if n == r then
      local cells = {}
      for cs, ce, c in S.cells(doc.tail, a, b) do
        cells[c] = sub(doc.tail, cs, ce)
      end
      doc.tail = sub(doc.tail, 1, s - 1) .. sub(doc.tail, e + 1)
      return tag, cells
    elseif n > r then
      break
    end
  end
end

---A record for a new row, under the last one: on the blank row there, when it is written.
function M.new_record(doc, columns, literals)
  local last = doc.records[#doc.records]
  local r = (last and last.r or doc.layout.row) + 1
  if r > M.MAX_ROW then
    E.raise("ERROR", "sheet %s is full: it has %d rows", doc.sheet.name, M.MAX_ROW)
  end
  local tag, cells = take_row(doc, r)
  for c, text in pairs(doc.layout.table and cells or {}) do
    if c >= doc.layout.c1 and c <= doc.layout.c2 and find(text, "<[vft][%s>]") then
      E.raise(
        "UNSUPPORTED",
        "sheet %s has cells under its Excel table %s: flatql adds no rows there yet",
        doc.sheet.name,
        doc.layout.table.name
      )
    end
  end
  if tag and tag:sub(-2) == "/>" then
    tag = (tag:sub(1, -3):gsub("%s+$", "")) .. ">"
  end
  local list, by_c = {}, {}
  for i, key in ipairs(columns) do
    local c = column(doc, key)
    local lit = literals[i]
    local own = cells and cells[c]
    local s = own and (tonumber(X.attr(own, "s")) or 0) or style_of(doc, key)
    local text = cell(doc, S.letters(c) .. r, s, lit.extra.ty, lit.extra.inner, lit.extra.shows)
    local value = { text = text, kind = lit.kind, data = lit.data }
    by_c[c] = { key = key, c = c, value = value, parts = { value } }
    list[#list + 1] = c
  end
  for c, text in pairs(cells or {}) do
    if not by_c[c] then
      by_c[c] = { text = text, c = c }
      list[#list + 1] = c
    end
  end
  table.sort(list)
  local parts = { tag or format('<row r="%d">', r) }
  for _, c in ipairs(list) do
    parts[#parts + 1] = by_c[c]
  end
  parts[#parts + 1] = "</row>"
  doc.added = true
  return { lead = "", parts = parts, sep = "", trail = "", r = r }
end

---The text of a sheet's part, the area it says it has with the rows added.
---@param doc table
---@return string
function M.serialize(doc)
  local last = doc.records[#doc.records]
  if doc.added and last then
    doc.head = doc.head:gsub('(<dimension%s+ref=")([^"]*)', function(a, ref)
      local c1, r1, c2, r2 = S.area(ref)
      if not c1 then
        return nil
      end
      c1, c2 = math.min(c1, doc.layout.c1), math.max(c2, doc.layout.c2)
      r1, r2 = math.min(r1, doc.layout.row), math.max(r2, last.r)
      return a .. format("%s%d:%s%d", S.letters(c1), r1, S.letters(c2), r2)
    end, 1)
  end
  return cst.serialize(doc)
end

return M
