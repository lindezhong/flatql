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

-- The style a sheet gives a column's cells that have none (<cols>).
local function column_style(doc, c)
  local _, _, _, cols = X.element(doc.head, "cols")
  for _, _, tag in X.elements(cols, "col") do
    local a, b = tonumber(X.attr(tag, "min")), tonumber(X.attr(tag, "max"))
    if a and b and a <= c and c <= b then
      return tonumber(X.attr(tag, "style")) or 0
    end
  end
  return 0
end

-- The style of the cells of a column: of its last row that has a cell there.
local function style_of(doc, name)
  for i = #doc.records, 1, -1 do
    local f = doc.records[i].by_name[name]
    if f then
      return tonumber(X.attr(f.value.text, "s")) or 0
    end
  end
  return column_style(doc, doc.col[name])
end

-- The number format that shows a type's values, for the cells of a column flatql makes; nil: none.
local function format_of(col)
  local affinity = col and col.affinity
  if affinity == "TEXT" then
    return "@"
  elseif affinity == "DATE" then
    return M.FORMATS.date
  elseif affinity == "TIME" or affinity == "TIMESTAMP" then
    return M.FORMATS[affinity:lower()]
  elseif affinity == "DECIMAL" then
    local digits, scale = (col.type or ""):match("%(%s*(%d+)%s*,%s*(%d+)%s*%)")
    local n = tonumber(scale)
    if n and tonumber(digits) <= 15 then
      ---@cast n integer
      return n > 0 and "0." .. ("0"):rep(n) or "0"
    end
  end
  return nil
end

-- The <col> of a column flatql makes: as wide as its name, its type's format.
local function col_tag(book, c, name, col)
  local code = format_of(col)
  local s = code and styles.with(book:styles(), 0, code) or 0
  return format(
    '<col min="%d" max="%d" width="%d" customWidth="1"%s/>',
    c,
    c,
    math.max(10, math.min(#name + 2, 40)),
    s ~= 0 and format(' style="%d"', s) or ""
  )
end

-- The column of a name, made when the sheet has none: a declared table's that it lacks.
local function column(doc, key)
  if not doc.col[key] then
    M.alter(doc, { op = "add", name = key })
  end
  return doc.col[key]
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

---VACUUM: the blank rows between the table's go, as DELETE takes a row out; not one of an array
---formula's, or with a value beside the sheet's Excel table.
---@param doc table
function M.tidy(doc)
  settle(doc)
  local arrays = {}
  each_text(doc, function(text)
    shift.arrays(text, arrays)
    return text
  end)
  local gone, took = {}, {}
  local before = doc.layout.row
  for _, rec in ipairs(doc.records) do
    local keep = {}
    for _, a in ipairs(arrays) do
      for r = math.max(a.first, before + 1), math.min(a.last, rec.r - 1) do
        keep[r] = true
      end
    end
    local out, from = {}, 1
    for s, e, r in S.rows(rec.lead, 1, #rec.lead) do
      local text = sub(rec.lead, s, e)
      if find(text, "<[vfi][s%s>]") then
        keep[r] = true
      elseif not keep[r] then
        out[#out + 1] = sub(rec.lead, from, s - 1)
        took[#took + 1], from = text, e + 1
      end
    end
    out[#out + 1] = sub(rec.lead, from)
    rec.lead = table.concat(out)
    for r = before + 1, rec.r - 1 do
      if not keep[r] then
        gone[#gone + 1] = r
      end
    end
    before = rec.r
  end
  if gone[1] then
    doc.gone, doc.took = gone, took
    settle(doc)
  end
  doc.tidy = true -- (book.lua shares the texts of all cells)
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
  if not (doc.ops or doc.cops) then
    return nil
  end
  local move = shift.move(doc.sheet, doc.ops, doc.cops)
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

-- Columns ------------------------------------------------------------------------------------

-- The cells in a text each as change(cell, column) gives it; nil: gone.
local function cells_changed(text, change)
  if not find(text, "<row", 1, true) then
    return text
  end
  local stop = find(text, "</sheetData>", 1, true) or #text + 1
  local out, from = {}, 1
  for _, _, _, _, a, b in S.rows(text, 1, stop - 1) do
    for cs, ce, c in S.cells(text, a, b) do
      out[#out + 1] = sub(text, from, cs - 1)
      out[#out + 1] = change(sub(text, cs, ce), c) or ""
      from = ce + 1
    end
  end
  out[#out + 1] = sub(text, from)
  return table.concat(out)
end

local function in_column(text, c)
  local tag = text:match("^<[^>]*>")
  local r = X.attr(tag, "r"):match("%d+$")
  return X.set_attr(tag, "r", S.letters(c) .. r) .. sub(text, #tag + 1)
end

-- The columns of a sheet moved: each cell to column(c), nil when it goes.
local function recolumned(doc, now)
  local function change(text, c)
    local to = now(c)
    return to and (to == c and text or in_column(text, to)) or nil
  end
  doc.head, doc.tail = cells_changed(doc.head, change), cells_changed(doc.tail, change)
  for _, rec in ipairs(doc.records) do
    rec.lead = cells_changed(rec.lead, change)
    for i = #rec.parts, 1, -1 do
      local p = rec.parts[i]
      if type(p) == "table" then
        local v = p.value or p
        local text = change(v.text, p.c)
        if text then
          v.text, p.c = text, now(p.c)
        else
          table.remove(rec.parts, i)
        end
      end
    end
  end
end

-- A cell of a column with a value that is not the table's (its total row is): its name; nil: none.
local function other_value(doc, c)
  local found
  local t = doc.layout.table
  local first, last = doc.layout.row, t and t.r2 or doc.layout.row
  local function look(text)
    cells_changed(text, function(cell_text, at)
      local ref = X.attr(cell_text, "r") or ""
      local r = tonumber(ref:match("%d+$")) or 0
      local own = c <= doc.layout.c2 and r >= first and r <= last
      if at == c and find(cell_text, "<[vfi][s%s>]") and not own then
        found = found or ref
      end
      return cell_text
    end)
  end
  look(doc.head)
  look(doc.tail)
  return found
end

-- The header's cell of a column written; at the end of its row when it has none.
local function name_column(doc, c, name)
  local row, ref = doc.layout.row, S.letters(c) .. doc.layout.row
  local ty, inner = text_cell(name)
  for s, _, r, _, a, b in S.rows(doc.head, 1, #doc.head) do
    if r == row then
      local style, at, to = 0, nil, nil
      for cs, ce, n, attrs in S.cells(doc.head, a, b) do
        if n < c then
          style = tonumber(X.attr(attrs, "s")) or 0 -- (as the name before it looks)
        elseif n == c then
          style, at, to = tonumber(X.attr(attrs, "s")) or 0, cs, ce
        elseif not at then
          at, to = cs, cs - 1
        end
      end
      if not at then
        at = assert(find(doc.head, "</row>", s, true))
        to = at - 1
      end
      doc.head = sub(doc.head, 1, at - 1)
        .. cell(doc, ref, style, ty, inner)
        .. sub(doc.head, to + 1)
      return
    end
  end
end

-- Formulas that cells share, written in each, before cells move sideways.
local function unshare(doc)
  local masters = {}
  for _ = 1, 2 do
    each_text(doc, function(text)
      return shift.expand(text, masters)
    end)
  end
end

local function move_columns(doc, op)
  unshare(doc)
  local map = formula.map({ op }, formula.COLUMNS)
  recolumned(doc, function(c)
    return map.area(c, c)
  end)
  doc.cops = doc.cops or {}
  table.insert(doc.cops, op)
end

-- The layout again from the names by column.
local function relaid(doc, at)
  local layout = doc.layout
  local list = {}
  for c in pairs(at) do
    list[#list + 1] = c
  end
  table.sort(list)
  layout.at, layout.names, doc.col, doc.columns = at, {}, {}, {}
  layout.c1, layout.c2 = list[1], list[#list]
  for i, c in ipairs(list) do
    layout.names[i], doc.columns[i], doc.col[at[c]] = at[c], at[c], c
  end
  if doc.schema then
    doc.schema.columns = layout.names
  end
end

local function add_column(doc, op)
  local layout = doc.layout
  local c = layout.c2 + 1
  if c > formula.COLUMNS then
    E.raise("ERROR", "sheet %s is full: it has %d columns", doc.sheet.name, formula.COLUMNS)
  end
  local taken = other_value(doc, c)
  for _, rec in ipairs(doc.records) do
    for _, p in ipairs(rec.parts) do
      taken = taken or type(p) == "table" and p.c == c and find(p.text, "<[vfi][s%s>]")
    end
  end
  if taken then -- (beside an Excel table: what is there moves right)
    move_columns(doc, { at = c, n = 1 })
  end
  local at = {}
  for k, name in pairs(layout.at) do
    at[k] = name
  end
  at[c] = op.name
  name_column(doc, c, op.name)
  relaid(doc, at)
  -- Its cells' format, where the sheet has none for the column.
  local s, e, tag, cols = X.element(doc.head, "cols")
  local covered = false
  for _, _, t in X.elements(cols, "col") do
    covered = covered or (tonumber(X.attr(t, "max")) or 0) >= c
  end
  if op.col and not covered and format_of(op.col) then
    local new = col_tag(doc.book, c, op.name, op.col)
    if s then
      doc.head = sub(doc.head, 1, s - 1) .. tag .. cols .. new .. "</cols>" .. sub(doc.head, e + 1)
    else
      local data = assert(find(doc.head, "<sheetData", 1, true))
      doc.head = sub(doc.head, 1, data - 1) .. "<cols>" .. new .. "</cols>" .. sub(doc.head, data)
    end
  end
  local lit = op.literal
  for _, rec in ipairs(lit and lit.kind ~= nil and doc.records or {}) do
    local old = 0
    for i = #rec.parts, 1, -1 do
      local p = rec.parts[i]
      if type(p) == "table" and p.c == c and not p.key then
        old = tonumber(X.attr(p.text, "s")) or 0
        table.remove(rec.parts, i)
      end
    end
    if lit.extra.inner ~= "" then
      local s0 = old ~= 0 and old or column_style(doc, c)
      local ref = S.letters(c) .. rec.r
      local text = cell(doc, ref, s0, lit.extra.ty, lit.extra.inner, lit.extra.shows)
      local value = { text = text, kind = lit.kind, data = lit.data }
      local f = { key = op.name, c = c, value = value, parts = { value } }
      local place = #rec.parts
      for i = #rec.parts, 2, -1 do
        local p = rec.parts[i]
        if type(p) == "table" and p.c > c then
          place = i
        end
      end
      table.insert(rec.parts, place, f)
      rec.fields[#rec.fields + 1] = f
      rec.by_name[op.name] = f
    end
  end
end

local function drop_column(doc, name)
  local c = doc.col[name]
  if not c then
    return
  end
  local other = other_value(doc, c)
  if other then
    E.raise(
      "ERROR",
      "cannot drop column %s: cell %s of sheet %s, not of the table, has a value",
      name,
      other,
      doc.sheet.name
    )
  end
  local arrays = {}
  each_text(doc, function(text)
    shift.arrays(text, arrays)
    return text
  end)
  for _, a in ipairs(arrays) do
    if a.c1 <= c and c <= a.c2 and a.c1 < a.c2 then
      E.raise("ERROR", "cannot drop column %s: it is a part of the array formula %s", name, a.ref)
    end
  end
  for _, rec in ipairs(doc.records) do
    rec.by_name[name] = nil
    for i = #rec.fields, 1, -1 do
      if rec.fields[i].key == name then
        table.remove(rec.fields, i)
      end
    end
  end
  move_columns(doc, { gone = { c } })
  local at = {}
  for k, n in pairs(doc.layout.at) do
    if k ~= c then
      at[k > c and k - 1 or k] = n
    end
  end
  relaid(doc, at)
end

---ALTER TABLE's change to the columns (as JSON's alter; "add" with op.literal, the default's cell,
---written in every row; op.col the column, for its format).
---@param doc table
---@param op table
function M.alter(doc, op)
  if op.op == "add" then
    add_column(doc, op)
  elseif op.op == "drop" then
    drop_column(doc, op.name)
  elseif doc.col[op.old] then
    local c, at = doc.col[op.old], {}
    name_column(doc, c, op.new)
    for k, name in pairs(doc.layout.at) do
      at[k] = k == c and op.new or name
    end
    relaid(doc, at)
    for _, rec in ipairs(doc.records) do
      local f = rec.by_name[op.old]
      if f then
        f.key, rec.by_name[op.old], rec.by_name[op.new] = op.new, nil, f
      end
    end
  end
  local schema = doc.schema
  if schema then
    -- (its notes move with their cells)
    local was = op.op == "rename" and op.old or op.name
    local note = schema.notes[was]
    schema.notes[was] = nil
    if op.op == "rename" then
      schema.notes[op.new] = note
    end
  end
  if doc.layout.table then
    doc.table_ops = doc.table_ops or {}
    table.insert(doc.table_ops, op)
  end
end

---A column with another type: its cells that have the format of the old one get the new one's; a
---format somebody chose stays.
---@param doc table
---@param was table the column
---@param now table
function M.retype(doc, was, now)
  local old, new, c = format_of(was), format_of(now), doc.col[now.name]
  if old == new or not c then
    return
  end
  local all = doc.book:styles()
  local to = {}
  local function other(tag, key)
    local s = tonumber(X.attr(tag, key)) or 0
    if to[s] == nil then
      to[s] = styles.code(all, s) == old and styles.with(all, s, new) or s
    end
    return to[s] ~= s and X.set_attr(tag, key, to[s]) or tag
  end
  local s, e, tag, cols = X.element(doc.head, "cols")
  if s then
    cols = cols:gsub("<[%w_:]*col%s[^>]*>", function(t)
      local at = ("%d"):format(c)
      return X.attr(t, "min") == at and X.attr(t, "max") == at and other(t, "style") or t
    end)
    doc.head = sub(doc.head, 1, s - 1) .. tag .. cols .. "</cols>" .. sub(doc.head, e + 1)
  end
  for _, rec in ipairs(doc.records) do
    local f = rec.by_name[now.name]
    if f then
      local first = f.value.text:match("^<[^>]*>")
      f.value.text = other(first, "s") .. sub(f.value.text, #first + 1)
    end
  end
end

---A new sheet's tree: the names in its first row, a format for the cells of each column's type.
---@param book table
---@param sheet table
---@param names string[]
---@param def table? its columns' types
---@return table doc
function M.new(book, sheet, names, def)
  local cols, cells, at = {}, {}, {}
  if #names > formula.COLUMNS then
    E.raise("ERROR", "a sheet has %d columns, not %d", formula.COLUMNS, #names)
  end
  for c, name in ipairs(names) do
    local ty, inner = text_cell(name)
    local cid = def and def.by_name[name:lower()]
    cols[c] = col_tag(book, c, name, def and cid and def.columns[cid] or nil)
    cells[c] = format('<c r="%s1"%s>%s</c>', S.letters(c), ty, inner)
    at[c] = name
  end
  local doc = {
    head = X.HEAD
      .. format('<worksheet xmlns="%s" xmlns:r="%s">', X.MAIN, X.RELS)
      .. format('<dimension ref="A1:%s1"/>', S.letters(math.max(#names, 1)))
      .. '<sheetViews><sheetView workbookViewId="0"/></sheetViews>'
      .. '<sheetFormatPr defaultRowHeight="15"/>'
      .. (cols[1] and "<cols>" .. table.concat(cols) .. "</cols>" or "")
      .. '<sheetData><row r="1">'
      .. table.concat(cells)
      .. "</row>",
    records = {},
    tail = '</sheetData><pageMargins left="0.7" right="0.7" top="0.75" bottom="0.75" header="0.3" '
      .. 'footer="0.3"/></worksheet>',
    eol = "",
    book = book,
    sheet = sheet,
    layout = { row = 1, names = {}, at = {} },
    col = {},
  }
  relaid(doc, at)
  return doc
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
