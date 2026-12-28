-- The cells of a sheet (xl/worksheets/sheet1.xml) as a table: its first row with a cell names
-- the columns, each row after it that has a value is a record. An Excel table (ListObject) on the
-- sheet, when it has one, says where the columns and the rows are.
local M = {}

local T = require("flatql.types")
local X = require("flatql.codec.xlsx.xml")
local txt = require("flatql.codec.text")
local datetime = require("flatql.datetime")

local find, sub, match, byte, char = string.find, string.sub, string.match, string.byte, string.char
local floor = math.floor
local digits = txt.digits
local NULL = T.NULL
local MAXINT = T.MAXINT

-- Places ----------------------------------------------------------------------------------

local LETTERS, NUMBERS = {}, {}

---The letters of a column: 1 is A, 27 is AA.
---@param n integer
---@return string
function M.letters(n)
  local s = LETTERS[n]
  if not s then
    s = ""
    local k = n
    while k > 0 do
      local r = (k - 1) % 26
      s, k = char(65 + r) .. s, floor((k - 1 - r) / 26 + 0.5)
    end
    LETTERS[n], NUMBERS[s] = s, n
  end
  return s
end

---The number of a column's letters.
---@param s string
---@return integer
function M.column(s)
  local n = NUMBERS[s]
  if not n then
    n = 0
    for i = 1, #s do
      n = n * 26 + byte(s, i) % 32
    end
    NUMBERS[s] = n
  end
  return n
end

---The column and row of a cell's reference ("$B$7" too).
---@param ref string
---@return integer? col, integer? row
function M.place(ref)
  local a, b = match(ref, "^%$?(%a+)%$?(%d+)$")
  if not a then
    return nil
  end
  return M.column(a:upper()), tonumber(b) --[[@as integer]]
end

---The corners of an area ("A1:C5", or one cell).
---@param ref string
---@return integer? c1, integer r1, integer c2, integer r2
function M.area(ref)
  local a, b = match(ref, "^([^:]+):([^:]+)$")
  local c1, r1 = M.place(a or ref)
  local c2, r2 = M.place(b or ref)
  if not (c1 and r1 and c2 and r2) then
    return nil, 0, 0, 0
  end
  return c1, r1, c2, r2
end

-- Values ----------------------------------------------------------------------------------

-- What a number is, that Excel may write with 17 digits (8.1999999999999993 for 8.2): the
-- shortest text of its double; an INTEGER, a decimal or, with an exponent, a REAL.
local function number(lit)
  local v = tonumber(lit)
  if not v then
    return nil
  elseif v == floor(v) and v <= MAXINT and v >= -MAXINT then
    return floor(v) + 0
  end
  local s = T.format_real(v)
  return not find(s, "[einEIN]") and T.decimal(s) or T.real(v)
end
M.number = number

local MS_DAY = 86400000

---The date or time a cell's number is, by what its format shows; nil when it is none (before
---1900, or 1900-02-29, a day Excel has and there was not).
---@param x number
---@param kind string "date", "time" or "timestamp"
---@param since1904 boolean?
---@return any
function M.moment(x, kind, since1904)
  if x < 0 or x >= 2958466 then -- (after 9999-12-31)
    return nil
  end
  local day = floor(x)
  local ms = floor((x - day) * MS_DAY + 0.5)
  if ms == MS_DAY then
    day, ms = day + 1, 0
  end
  if kind == "time" and day == 0 then
    return datetime.time(ms * 1000)
  end
  if since1904 then
    day = day - 24107
  elseif day > 60 then
    day = day - 25569
  elseif day == 60 or day == 0 then
    return nil
  else
    day = day - 25568
  end
  if kind == "date" and ms == 0 then
    return datetime.date(day)
  end
  return datetime.timestamp(day, ms * 1000)
end

---The number a cell has for a date or time (M.moment's other way), and which of them it is; nil for
---one Excel has no number for: outside its years, of parts of a millisecond, with a time zone.
---@param v table a value of datetime.lua
---@param since1904 boolean?
---@return number? x, string? kind
function M.serial(v, since1904)
  local kind, us = v.k, v.us or 0
  if us % 1000 ~= 0 or kind ~= "date" and kind ~= "time" and kind ~= "timestamp" then
    return nil
  elseif kind == "time" then
    return us < MS_DAY * 1000 and us / 1000 / MS_DAY or nil, kind
  end
  local d = v.d
  if d == math.huge or d == -math.huge then
    return nil
  elseif since1904 then
    d = d + 24107
  else
    d = d + 25569
    d = d > 60 and d or d - 1 -- (1900-02-29 is a day there)
  end
  if d < (since1904 and 0 or 1) or d >= 2958466 then
    return nil
  end
  return d + us / 1000 / MS_DAY, kind
end

---The text of a string item: its runs together, without how to pronounce it.
---@param inner string
---@return string
function M.text_of(inner)
  if find(inner, "<rPh", 1, true) then
    inner = inner:gsub("<rPh.-</rPh>", "")
  end
  local one, rest = match(inner, "^%s*<t[^>]*>([^<]*)</t>()")
  if one and not find(inner, "<t[%s>]", rest) then
    return X.cell_text(one)
  end
  local out = {}
  for _, _, _, t in X.elements(inner, "t") do
    out[#out + 1] = X.cell_text(t)
  end
  return table.concat(out)
end

-- What a cell without a value is: its formula was never computed.
local UNCOMPUTED = {}
M.UNCOMPUTED = UNCOMPUTED

---The value of a cell: attrs, the text of its attributes; inner, its content.
---@param book table
---@param attrs string
---@param inner string
---@return any value, string? kind "error" or "formula"
function M.value(book, attrs, inner)
  local ty = match(attrs, '%st="(%w+)"') or match(attrs, "%st='(%w+)'")
  local v = match(inner, "<v[^>]*>([^<]*)</v>")
  local kind = find(inner, "<f[%s/>]") and "formula" or nil
  if ty == "s" then
    local i = tonumber(v)
    return i and book:strings()[i + 1] or NULL, kind
  elseif ty == "inlineStr" then
    local _, _, _, is = X.element(inner, "is")
    return M.text_of(is or ""), kind
  elseif ty == "str" then
    if not v and not kind then
      return NULL
    end
    return X.cell_text(v or ""), kind
  elseif not v or v == "" then
    return kind and UNCOMPUTED or NULL, kind
  elseif ty == "b" then
    return v == "1" or v == "true", kind
  elseif ty == "e" then
    return NULL, "error"
  elseif ty == "d" then
    local ok, d = pcall(datetime.parse, "timestamp", X.unescape(v))
    return ok and d or X.unescape(v), kind
  end
  local style = match(attrs, '%ss="(%d+)"') or match(attrs, "%ss='(%d+)'")
  local shows = style and book:styles().kinds[tonumber(style)]
  if shows then
    local x = tonumber(v)
    local d = x and M.moment(x, shows, book.since1904)
    if d then
      return d, kind
    end
  end
  local n, after = digits(v, 1)
  if n and after == #v + 1 then
    return n, kind
  end
  return number(v) or X.cell_text(v), kind
end

-- The table on a sheet ----------------------------------------------------------------------

---The rows of a sheet: an iterator over from, to (of the element in text), number, tag, and where
---its cells begin and end.
---@param text string
---@param init integer
---@param stop integer
---@return fun(): integer?, integer, integer, string, integer, integer
function M.rows(text, init, stop)
  local i, last = init, 0
  return function()
    local s, e = find(text, "<row[%s/>]", i)
    if not s or s > stop then
      return nil, 0, 0, "", 0, 0
    end
    local close = assert(find(text, ">", e, true))
    local tag = sub(text, s, close)
    last = tonumber(match(tag, '%sr="(%d+)"') or X.attr(tag, "r")) or last + 1
    if byte(text, close - 1) == 47 then
      i = close + 1
      return s, close, last, tag, close + 1, close
    end
    local cs, ce = find(text, "</row>", close, true)
    assert(cs and ce, "a row without an end")
    i = ce + 1
    return s, ce, last, tag, close + 1, cs - 1
  end
end

---The cells of a row between two places: from, to, column, the text of its attributes, its
---content.
---@param text string
---@param init integer
---@param stop integer
---@return fun(): integer?, integer, integer, string, string
function M.cells(text, init, stop)
  local i, last = init, 0
  return function()
    local s, e = find(text, "<c[%s/>]", i)
    if not s or s > stop then
      return nil, 0, 0, "", ""
    end
    local close = assert(find(text, ">", e, true))
    local empty = byte(text, close - 1) == 47
    local attrs = sub(text, s + 2, empty and close - 2 or close - 1)
    local letters = match(attrs, '%sr="(%u+)%d+"')
    if not letters then
      local ref = X.attr(attrs, "r")
      letters = ref and match(ref:upper(), "^%$?(%a+)")
    end
    last = letters and (NUMBERS[letters] or M.column(letters)) or last + 1
    if empty then
      i = close + 1
      return s, close, last, attrs, ""
    end
    local cs, ce = find(text, "</c>", close, true)
    assert(cs and ce, "a cell without an end")
    i = ce + 1
    return s, ce, last, attrs, sub(text, close + 1, cs - 1)
  end
end

---Where the rows of a sheet's part are: after <sheetData>, and before its end tag.
---@param text string
---@return integer? init, integer stop
function M.data(text)
  local s, e = find(text, "<sheetData[^>]*>")
  if not (s and e) then
    return nil, 0
  elseif byte(text, e - 1) == 47 then
    return e + 1, e
  end
  local close = find(text, "</sheetData>", e, true)
  return e + 1, (close or #text + 1) - 1
end

-- A header cell's value as a column's name.
local function name_of(v)
  if v == NULL or v == UNCOMPUTED then
    return ""
  end
  return tostring(T.totext(v))
end

---The columns of the table on a sheet: { row, c1, c2, last? (its last row, an Excel table's),
---names, at = { [column's number] = name } }; nil and why when the sheet is no table, and blank
---when it has no cell with a value.
---@param book table
---@param sheet table
---@param text string its part
---@return table? layout, string? why, boolean? blank
function M.layout(book, sheet, text)
  local init, stop = M.data(text)
  if not init then
    return nil, "it has no cells"
  end
  local tables = book:tables(sheet)
  local out = { names = {}, at = {} }
  if #tables > 1 then
    return nil, ("it has %d Excel tables"):format(#tables)
  elseif tables[1] then
    local t = tables[1]
    if t.headers == 0 then
      return nil, ("its Excel table %s has no header row"):format(t.name)
    end
    out.row, out.c1, out.c2 = t.r1, t.c1, t.c2
    out.last, out.table = t.r2 - t.totals, t
  end
  local cells
  for _, _, r, _, from, to in M.rows(text, init, stop) do
    if not out.row or r == out.row then
      local found = {}
      for _, _, c, attrs, inner in M.cells(text, from, to) do
        if not out.c1 or c >= out.c1 and c <= out.c2 then
          local name = inner ~= "" and name_of((M.value(book, attrs, inner))) or ""
          if name ~= "" then
            found[c] = name
            found.first = math.min(found.first or c, c)
            found.last = math.max(found.last or c, c)
          end
        end
      end
      if found.first or out.row then
        out.row, cells = r, found
        out.c1, out.c2 = out.c1 or found.first, out.c2 or found.last
        break
      end
    elseif r > out.row then
      break
    end
  end
  if not cells then
    return nil, "it is empty", true
  end
  local seen = {}
  for c = out.c1, out.c2 do
    local name = cells[c]
    if not name then
      return nil, ("%s%d, a column's name, is empty"):format(M.letters(c), out.row)
    end
    local key = name:lower()
    if seen[key] then
      return nil,
        ("%s%d and %s%d both name a column %s"):format(
          seen[key],
          out.row,
          M.letters(c),
          out.row,
          name
        )
    end
    seen[key] = M.letters(c)
    out.names[#out.names + 1], out.at[c] = name, name
  end
  return out
end

---Why a cell of the row of a table makes the sheet none: it is beside the columns.
local function beside(layout, c, r)
  return ("%s%d has a value, but %s%d names no column"):format(
    M.letters(c),
    r,
    M.letters(c),
    layout.row
  )
end

---The values of the table on a sheet; nil and why (and blank) when it is none.
---@param book table
---@param sheet table
---@param text string
---@return table? t { columns, rows, at (the rows' numbers), layout }
---@return string? why
---@return boolean? blank
function M.decode(book, sheet, text)
  local layout, why, blank = M.layout(book, sheet, text)
  if not layout then
    return nil, why, blank
  end
  local init, stop = M.data(text)
  ---@cast init integer
  local rows, places = {}, {}
  local at, c1, c2, first, last = layout.at, layout.c1, layout.c2, layout.row, layout.last
  for _, _, r, _, from, to in M.rows(text, init, stop) do
    if r > first and not (last and r > last) then
      local row
      for _, _, c, attrs, inner in M.cells(text, from, to) do
        if inner ~= "" then
          local v, kind = M.value(book, attrs, inner)
          if v ~= NULL or kind then
            if c >= c1 and c <= c2 then
              if v == UNCOMPUTED then
                return nil,
                  ("the formula in %s%d has no value: open the workbook in Excel and save it"):format(
                    M.letters(c),
                    r
                  )
              end
              row = row or {}
              row[at[c]] = v
            elseif not last then
              return nil, beside(layout, c, r)
            end
          end
        end
      end
      if row then
        for _, name in ipairs(layout.names) do
          if row[name] == nil then
            row[name] = NULL
          end
        end
        rows[#rows + 1] = row
        places[#rows] = r
      end
    end
  end
  return { columns = layout.names, rows = rows, at = places, layout = layout }
end

return M
