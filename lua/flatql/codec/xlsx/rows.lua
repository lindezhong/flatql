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
local shift = require("flatql.codec.xlsx.shift")
local styles = require("flatql.codec.xlsx.styles")
local formula = require("flatql.codec.xlsx.formula")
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

-- A row's tag, or a cell, with another row's number.
local function numbered_as(text, r)
  local new, n = text:gsub('^(<c[^>]-%sr="%$?%a+%$?)%d+"', "%1" .. ("%d"):format(r) .. '"', 1)
  if n == 1 then
    return new
  end
  local ref = X.attr(text, "r") or ""
  local tag = text:match("^<[^>]*>")
  local place = (ref:match("^%$?%a+") or "") .. ("%d"):format(r)
  return X.set_attr(tag, "r", place) .. sub(text, #tag + 1)
end

-- The rows in a text with the numbers now(r) gives.
local function renumbered(text, now)
  if not find(text, "<row", 1, true) then
    return text
  end
  local stop = find(text, "</sheetData>", 1, true) or #text + 1
  local out, from = {}, 1
  for s, _, r, tag, a, b in S.rows(text, 1, stop - 1) do
    local to = now(r)
    out[#out + 1] = sub(text, from, s - 1)
    out[#out + 1] = numbered_as(tag, to)
    from = s + #tag
    for cs, ce in S.cells(text, a, b) do
      out[#out + 1] = sub(text, from, cs - 1)
      out[#out + 1] = numbered_as(sub(text, cs, ce), to)
      from = ce + 1
    end
  end
  out[#out + 1] = sub(text, from)
  return table.concat(out)
end

-- Raises when some rows of an array formula's are taken out, and not all.
local function whole_arrays(doc, gone)
  for _, a in ipairs(doc.arrays or {}) do
    local n = 0
    for r = a.first, a.last do
      n = n + (gone[r] and 1 or 0)
    end
    if n > 0 and n <= a.last - a.first then
      E.raise(
        "ERROR",
        "cannot delete a part of the array formula %s of sheet %s",
        a.ref,
        doc.sheet.name
      )
    end
  end
end

-- Every text of a tree given to change, which gives what it is now.
local function each_text(doc, change)
  doc.head = change(doc.head)
  for _, rec in ipairs(doc.records) do
    rec.lead = change(rec.lead)
    for i, p in ipairs(rec.parts) do
      if type(p) == "string" then
        rec.parts[i] = change(p)
      elseif p.value then
        p.value.text = change(p.value.text)
      else
        p.text = change(p.text)
      end
    end
  end
  doc.tail = change(doc.tail)
end

-- Raises when a row has a value beside the sheet's Excel table: it would go too.
local function beside(doc, rec)
  for _, p in ipairs(rec.parts) do
    if type(p) == "table" and not p.key and find(p.text, "<[vfi][s%s>]") then
      E.raise(
        "ERROR",
        "cannot delete row %d of sheet %s: cell %s, beside its table, has a value",
        rec.r,
        doc.sheet.name,
        X.attr(p.text, "r")
      )
    end
  end
end

---Raises when rows may not be taken out: as M.delete and settle do, before anything is changed.
---@param doc table
---@param recs table[]
function M.guard_delete(doc, recs)
  if not doc.arrays then
    doc.arrays = {}
    each_text(doc, function(text)
      shift.arrays(text, doc.arrays)
      return text
    end)
  end
  local set = {}
  for _, rec in ipairs(recs) do
    beside(doc, rec)
    set[rec.r] = true
  end
  whole_arrays(doc, set)
end

---Take a record's row out of the sheet; the rows under it move up once all are out (settle).
---@param doc table
---@param i integer
function M.delete(doc, i)
  local rec = table.remove(doc.records, i)
  beside(doc, rec)
  local after = doc.records[i]
  if after then
    after.lead = rec.lead .. after.lead
  else
    doc.tail = rec.lead .. doc.tail
  end
  doc.gone = doc.gone or {}
  doc.gone[#doc.gone + 1] = rec.r
  doc.took = doc.took or {} -- (an array formula may be in them)
  doc.took[#doc.took + 1] = cst.record_text(rec)
end

-- The rows under those taken out get their new numbers.
local function settle(doc)
  local gone, took = doc.gone, doc.took
  if not gone then
    return
  end
  doc.gone, doc.took = nil, nil
  doc.arrays = {}
  table.sort(gone)
  if doc.layout.table and not doc.records[1] then
    table.remove(gone, 1) -- an Excel table keeps a row, a blank one
  end
  local set = {}
  for _, r in ipairs(gone) do
    set[r] = true
  end
  local masters = {}
  for _, text in ipairs(took) do
    shift.arrays(text, doc.arrays)
    shift.expand(text, masters) -- (a formula other cells share may be in one)
  end
  each_text(doc, function(text)
    shift.arrays(text, doc.arrays)
    return text
  end)
  whole_arrays(doc, set)
  doc.arrays = nil
  for _ = 1, 2 do -- (twice: one that shares may be before the one it shares with)
    each_text(doc, function(text)
      return shift.expand(text, masters)
    end)
  end
  if not gone[1] then
    return
  end
  local map = formula.map({ { gone = gone } }, formula.ROWS)
  for _, rec in ipairs(doc.records) do
    rec.lead = renumbered(rec.lead, map.near)
    local r = map.near(rec.r)
    if r ~= rec.r then
      rec.r = r
      for i, p in ipairs(rec.parts) do
        if i == 1 then
          rec.parts[1] = numbered_as(p, r)
        elseif type(p) == "table" then
          local v = p.value or p
          v.text = numbered_as(v.text, r)
        end
      end
    end
  end
  doc.tail = renumbered(doc.tail, map.near)
  doc.ops = doc.ops or {}
  table.insert(doc.ops, { gone = gone })
end

-- The rows under those put in: they too.
local function push(doc)
  local op = doc.push
  if op then
    doc.push = nil
    if not op.still then
      doc.tail = renumbered(doc.tail, function(r)
        return r >= op.at and r + op.n or r
      end)
    end
    doc.ops = doc.ops or {}
    table.insert(doc.ops, op)
  end
end

---The rows' last changes; what moved on the sheet for all that names its cells, those in this
---tree changed already. nil when nothing did.
---@param doc table
---@return table? move (shift.lua)
function M.moved(doc)
  settle(doc)
  push(doc)
  if not doc.ops then
    return nil
  end
  local move = shift.move(doc.sheet, doc.ops)
  doc.head, doc.tail = shift.sheet(move, doc.head), shift.sheet(move, doc.tail)
  for _, rec in ipairs(doc.records) do
    for _, p in ipairs(rec.parts) do
      local v = type(p) == "table" and (p.value or p)
      if v and find(v.text, "<f", 1, true) then
        v.text = shift.cell(move, v.text)
      end
    end
  end
  return move
end

-- Whether a row after the records has values in the table's columns: what is under an Excel table.
local function in_the_way(doc, r)
  if not doc.layout.table then
    return false
  end
  for _, _, n, _, a, b in S.rows(doc.tail, 1, #doc.tail) do
    if n >= r then
      if n == r then
        for _, _, c, _, inner in S.cells(doc.tail, a, b) do
          if c >= doc.layout.c1 and c <= doc.layout.c2 and inner ~= "" then
            return true
          end
        end
      end
      return false
    end
  end
  return false
end

---A record for a new row, under the last one: on the blank row there, when it is written; what is
---under an Excel table moves down.
function M.new_record(doc, columns, literals)
  settle(doc)
  local last = doc.records[#doc.records]
  local r = (last and last.r or doc.layout.row) + 1
  if r > M.MAX_ROW then
    E.raise("ERROR", "sheet %s is full: it has %d rows", doc.sheet.name, M.MAX_ROW)
  end
  local tag, cells
  if not doc.push and doc.layout.table then
    local under = { first = doc.layout.row + 1, c1 = doc.layout.c1, c2 = doc.layout.c2 }
    doc.push = { at = r, n = 0, under = under, still = not in_the_way(doc, r) }
  end
  if doc.push then
    doc.push.n = doc.push.n + 1
    if doc.push.still and in_the_way(doc, r) then
      -- (the first rows had room; from this one on they push)
      doc.push.n = doc.push.n - 1
      push(doc)
      local under = { first = doc.layout.row + 1, c1 = doc.layout.c1, c2 = doc.layout.c2 }
      doc.push = { at = r, n = 1, under = under }
    end
  end
  if not doc.push or doc.push.still then
    tag, cells = take_row(doc, r)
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
