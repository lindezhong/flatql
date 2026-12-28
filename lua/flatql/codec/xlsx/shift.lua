-- What a workbook says of a sheet's rows and columns, once some were taken out or put in, as Excel
-- does it: formulas on every sheet, defined names, merged cells, conditional formats, validations,
-- links, filters, notes, tables, pictures and charts, what charts and pivot tables read.
--
-- A sheet's own part is changed in pieces (M.sheet), the rows' text already having its new
-- numbers (rows.lua); every other part whole (M.others).
local M = {}

local F = require("flatql.codec.xlsx.formula")
local S = require("flatql.codec.xlsx.sheet")
local X = require("flatql.codec.xlsx.xml")

local find, sub, gsub = string.find, string.sub, string.gsub

---What moves: ops of rows and of columns (formula.lua M.map), on a sheet.
---@param sheet table
---@param rows table[]?
---@param columns table[]?
---@return table move { sheet, maps, change = function(formula, own: whether it is on the sheet) }
function M.move(sheet, rows, columns)
  local maps = {
    r = rows and F.map(rows, F.ROWS) or nil,
    c = columns and F.map(columns, F.COLUMNS) or nil,
  }
  local name = sheet.name
  return {
    sheet = sheet,
    maps = maps,
    change = function(f, own)
      return F.moved(f, own, name, maps)
    end,
  }
end

-- Areas ------------------------------------------------------------------------------------

-- An area ("A1:B5", "A1", "2:2") moved; nil when nothing of it is left.
local function area(move, ref)
  local new = F.moved(ref, true, "", move.maps)
  local a, b = new:match("^(%$?%a+%$?%d+):(.*)$")
  return a and a == b and a or new ~= "#REF!" and new or nil
end

-- A list of them, those that are left; nil when none is.
local function areas(move, list)
  local out = {}
  for ref in list:gmatch("%S+") do
    out[#out + 1] = area(move, ref)
  end
  return out[1] and table.concat(out, " ") or nil
end

-- Cells that are only looked at (the selection): where they are now, or what is there now.
local function near(move, list)
  return (
    gsub(list, "(%$?%a+)(%$?)(%d+)", function(c, fixed, r)
      local maps = move.maps
      local col = maps.c and S.letters(math.max(1, maps.c.near(S.column(c)))) or c
      local row = maps.r and math.max(1, maps.r.near(tonumber(r))) or tonumber(r)
      return ("%s%s%d"):format(col, fixed, row)
    end)
  )
end

-- Elements by what they have of the sheet: an attribute, and whether the element goes when nothing
-- of it is left. (A shared formula's area went with its being shared, M.expand.)
local AREAS = {
  { "mergeCell", "ref" },
  { "hyperlink", "ref" },
  { "autoFilter", "ref" },
  { "sortState", "ref" },
  { "sortCondition", "ref" },
  { "conditionalFormatting", "sqref" },
  { "dataValidation", "sqref" },
  { "protectedRange", "sqref" },
  { "ignoredError", "sqref" },
  { "cellWatch", "r" },
  { "inputCells", "r" },
}
local VIEWS = {
  { "selection", "activeCell" },
  { "selection", "sqref" },
  { "pane", "topLeftCell" },
  { "sheetView", "topLeftCell" },
  { "dimension", "ref" },
}
-- The lists that may not be empty, and which of them say how many they have.
local LISTS = {
  { "mergeCells", "mergeCell", true },
  { "hyperlinks", "hyperlink" },
  { "dataValidations", "dataValidation", true },
  { "protectedRanges", "protectedRange" },
  { "ignoredErrors", "ignoredError" },
  { "cellWatches", "cellWatch" },
  { "rowBreaks", "brk", true },
  { "colBreaks", "brk", true },
  { "x14:conditionalFormattings", "x14:conditionalFormatting" },
  { "x14:dataValidations", "x14:dataValidation", true },
  { "x14:sparklines", "x14:sparkline" },
}

-- Each element of a name replaced by what change(tag, inner) gives: another start tag and content,
-- or nil to leave it out.
local function replaced(text, name, change)
  if not find(text, "<" .. name, 1, true) then
    return text
  end
  local out, from = {}, 1
  for s, e, tag, inner in X.elements(text, name) do
    local new, content = change(tag, inner)
    out[#out + 1] = sub(text, from, s - 1)
    if new then
      out[#out + 1] = new
      if sub(new, -2) ~= "/>" then
        out[#out + 1] = (content or inner) .. "</" .. name .. ">"
      end
    end
    from = e + 1
  end
  out[#out + 1] = sub(text, from)
  return table.concat(out)
end

-- An XML text that is a formula, moved.
local function formula(move, own, s)
  local f = X.unescape(s)
  local new = move.change(f, own)
  return new == f and s or X.escape(new)
end

-- The formulas in a text by the elements that hold them (<f>, <formula1>, <xm:f>, ...).
local function formulas(move, own, text, names)
  for _, name in ipairs(names) do
    if find(text, "<" .. name, 1, true) then
      text = gsub(text, "(<" .. name .. "[^>]*>)([^<]+)(</" .. name .. ">)", function(a, f, b)
        return a .. formula(move, own, f) .. b
      end)
    end
  end
  return text
end

local OF_SHEET = { "f", "formula", "formula1", "formula2", "xm:f" }

-- What any sheet has that names cells of another: its formulas, its links, a scale's limits.
local function named(move, own, text)
  text = formulas(move, own, text, OF_SHEET)
  if find(text, "<hyperlink ", 1, true) then
    text = gsub(text, '(<hyperlink%s[^>]*%slocation=")([^"]*)', function(a, at)
      return a .. X.escape_attr(move.change(X.unescape(at), own))
    end)
  end
  if find(text, "<cfvo ", 1, true) then
    text = gsub(text, '(<cfvo%s[^>]*%sval=")([^"]*)', function(a, v)
      return a .. X.escape_attr(move.change(X.unescape(v), own))
    end)
  end
  return text
end

-- A page break after a row: 0-based, so the number of the row before it.
local function breaks(move, text, list, axis)
  local map = move.maps[axis]
  if not map then
    return text
  end
  return replaced(text, list, function(tag, inner)
    local seen = {}
    return tag,
      replaced(inner, "brk", function(b)
        local id = tonumber(X.attr(b, "id"))
        local now = id and map.near(id + 1) - 1
        if not now or now < 1 or seen[now] then
          return nil
        end
        seen[now] = true
        return X.set_attr(b, "id", now)
      end)
  end)
end

-- The column widths, by their first and last column.
local function widths(move, text)
  local map = move.maps.c
  if not map then
    return text
  end
  text = replaced(text, "col", function(tag)
    local a, b = tonumber(X.attr(tag, "min")), tonumber(X.attr(tag, "max"))
    if a and b then
      a, b = map.area(a, b)
      return a and X.set_attr(X.set_attr(tag, "min", a), "max", b) or nil
    end
    return tag
  end)
  return (gsub(text, "<cols>%s*</cols>", ""))
end

-- The lists' numbers, and the lists that are empty, out of the text.
local function tidy(text)
  for _, l in ipairs(LISTS) do
    text = replaced(text, l[1], function(tag, inner)
      local _, n = gsub(inner, "<" .. gsub(l[2], "%-", "%%-") .. "[%s/>]", "")
      if n == 0 then
        return nil
      end
      if l[3] then
        tag = X.set_attr(tag, "count", n)
        if X.attr(tag, "manualBreakCount") then
          tag = X.set_attr(tag, "manualBreakCount", select(2, gsub(inner, '%sman="[1t]', "")))
        end
      end
      return tag
    end)
  end
  text = gsub(text, "<x14:sparklineGroup[%s>].-</x14:sparklineGroup>", function(group)
    return not find(group, "<x14:sparkline[%s>]") and "" or nil
  end)
  -- An extension with nothing in it, and a list of extensions with none.
  text = gsub(text, "<ext%s[^>]*>%s*</ext>", "")
  text =
    gsub(text, "<ext%s[^>]*>%s*<x14:sparklineGroups[^>]*>%s*</x14:sparklineGroups>%s*</ext>", "")
  return (gsub(text, "<extLst>%s*</extLst>", ""))
end

-- The pictures' places in a text: 0-based rows and columns, from and to.
local function anchors(move, text)
  local function place(inner, by)
    local moved = {}
    for axis, name in pairs({ r = "row", c = "col" }) do
      local map = move.maps[axis]
      if map then
        inner = gsub(
          inner,
          "(<[%w]*:?" .. name .. ">)(%d+)(</[%w]*:?" .. name .. ">)",
          function(a, n, b)
            local old = tonumber(n)
            local new = by and old + by[axis] or math.max(0, map.near(old + 1) - 1)
            moved[axis] = new - old
            if not by and not map.area(old + 1, old + 1) then
              moved.gone = name
            end
            return a .. ("%d"):format(math.max(0, new)) .. b
          end,
          1
        )
        if moved.gone == name then -- (the row it began in is gone: at the top of the next)
          inner = gsub(inner, "(<[%w]*:?" .. name .. "Off>)%-?%d+", "%10")
        end
      end
    end
    return inner, moved
  end
  for _, kind in ipairs({ "xdr:twoCellAnchor", "xdr:oneCellAnchor", "anchor" }) do
    text = replaced(text, kind, function(tag, inner)
      local edit = X.attr(tag, "editAs")
      if edit == "absolute" then
        return tag
      end
      local by
      for _, p in ipairs({ "xdr:", "" }) do
        inner = replaced(inner, p .. "from", function(t, i)
          i, by = place(i)
          return t, i
        end)
        inner = replaced(inner, p .. "to", function(t, i)
          local keeps = edit == "oneCell" or X.attr(tag, "sizeWithCells") == "0"
          return t, (place(i, keeps and by or nil))
        end)
      end
      return tag, inner
    end)
  end
  return text
end

---A piece of the sheet's own part (all but its cells' numbers).
---@param move table
---@param text string
---@return string
function M.sheet(move, text)
  text = named(move, true, text)
  for _, a in ipairs(AREAS) do
    text = replaced(text, a[1], function(tag, inner)
      local ref = X.attr(tag, a[2])
      if not ref then
        return tag, inner
      end
      local now = areas(move, ref)
      if not now or a[1] == "mergeCell" and not now:find(":") then
        return nil
      end
      if a[1] == "mergeCell" then
        local c1, r1, c2, r2 = S.area(now)
        if c1 == c2 and r1 == r2 then
          return nil -- (one cell is not merged)
        end
      end
      return X.set_attr(tag, a[2], now), inner
    end)
  end
  for _, v in ipairs(VIEWS) do
    text = gsub(text, "<" .. v[1] .. "%s[^>]*>", function(tag)
      local ref = X.attr(tag, v[2])
      return ref and X.set_attr(tag, v[2], near(move, ref)) or nil
    end)
  end
  -- What Excel 2010 and later add, its area in an element of its own.
  for _, name in ipairs({ "x14:conditionalFormatting", "x14:dataValidation", "x14:sparkline" }) do
    text = replaced(text, name, function(tag, inner)
      local gone = false
      inner = gsub(inner, "(<xm:sqref>)([^<]*)(</xm:sqref>)", function(a, ref, b)
        local now = areas(move, X.unescape(ref))
        gone = not now
        return a .. (now or "") .. b
      end)
      if gone then
        return nil
      end
      return tag, inner
    end)
  end
  text = gsub(text, "<f%s[^>]*>", function(tag)
    local ref = X.attr(tag, "ref")
    local now = ref and area(move, ref)
    return now and X.set_attr(tag, "ref", now) or nil
  end)
  text = breaks(move, breaks(move, text, "rowBreaks", "r"), "colBreaks", "c")
  return tidy(anchors(move, widths(move, text)))
end

-- The parts that belong to a sheet -------------------------------------------------------------

-- The notes, and the replies to them: by the cell they are on.
local function notes(move, text)
  for _, name in ipairs({ "comment", "threadedComment" }) do
    text = replaced(text, name, function(tag)
      local now = area(move, X.attr(tag, "ref") or "")
      return now and X.set_attr(tag, "ref", now) or nil
    end)
  end
  return text
end

---The shapes of a VML part, whatever its prefixes (openpyxl writes ns0:shape): from and to.
---@param text string
---@return fun(): integer?, integer
function M.shapes(text)
  local i = 1
  return function()
    local s, _, name = find(text, "<(%w+:shape)[%s>]", i)
    local _, e = find(text, "</" .. (name or "") .. "%s*>", s)
    if not (s and e) then
      return nil, 0
    end
    i = e + 1
    return s, e
  end
end

-- Those of the notes and controls: their cell, 0-based, and the cells they are over.
local function shapes(move, text)
  local out, from = {}, 1
  for s, e in M.shapes(text) do
    local inner, gone = sub(text, s, e), false
    for axis, name in pairs({ r = "Row", c = "Column" }) do
      local map = move.maps[axis]
      if map then
        inner = gsub(inner, "(<%w+:" .. name .. ">)(%d+)", function(a, n)
          local now = map.area(tonumber(n) + 1, tonumber(n) + 1)
          gone = gone or not now
          return now and a .. ("%d"):format(now - 1) or nil
        end)
        inner = gsub(inner, "(<%w+:Anchor>)([^<]*)", function(a, list)
          local at = {}
          for n in list:gmatch("%-?%d+") do
            at[#at + 1] = tonumber(n)
          end
          if #at ~= 8 then
            return nil
          end
          -- column, offset, row, offset, of its corners; it keeps its size
          local k = axis == "r" and 3 or 1
          local by = math.max(0, map.near(at[k] + 1) - 1) - at[k]
          at[k], at[k + 4] = at[k] + by, at[k + 4] + by
          for n, x in ipairs(at) do
            at[n] = ("%d"):format(x)
          end
          return a .. table.concat(at, ", ")
        end)
      end
    end
    out[#out + 1] = sub(text, from, s - 1)
    out[#out + 1] = not gone and inner or nil
    from = e + 1
  end
  out[#out + 1] = sub(text, from)
  return table.concat(out)
end

-- An Excel table: its area, its filter's; its formulas.
local function excel_table(move, text)
  text = formulas(move, true, text, { "calculatedColumnFormula", "totalsRowFormula" })
  for _, name in ipairs({ "table", "autoFilter", "sortState", "sortCondition" }) do
    text = gsub(text, "<" .. name .. "%s[^>]*>", function(tag)
      local ref = X.attr(tag, "ref")
      local now = ref and area(move, ref)
      return now and X.set_attr(tag, "ref", now) or nil
    end)
  end
  return text
end

local function pivot(move, text)
  return (
    gsub(text, "<location%s[^>]*>", function(tag)
      local now = area(move, X.attr(tag, "ref") or "")
      return now and X.set_attr(tag, "ref", now) or nil
    end)
  )
end

local OWN = {
  comments = notes,
  threadedComment = notes,
  vmlDrawing = shapes,
  drawing = anchors,
  table = excel_table,
  pivotTable = pivot,
}

---Every part but the sheet's own changed for what moved on it. book:part and book:put read and
---write them; skip[part's name] is one that is not to be changed (its caller has it as a tree).
---@param book table
---@param move table
function M.others(book, move)
  local sheet, name = move.sheet, move.sheet.name
  local function change(part, f, raw)
    local text = book:part(part, raw)
    local new = text and f(text)
    if new and new ~= text then
      book:put(part, new)
      return true
    end
    book:forget(part)
  end
  for _, r in pairs(book:rels(sheet.part)) do
    local f = OWN[r.type]
    if f and not r.external then
      change(r.target, function(text)
        return f(move, text)
      end, f == anchors or f == shapes)
    end
  end
  change(book.main, function(text)
    return formulas(move, false, text, { "definedName" })
  end)
  -- Only a part that names the sheet can say something of it.
  local plain = name:gsub("'", "''"):lower()
  local function names(text)
    return find(X.unescape(text):lower(), plain, 1, true) ~= nil
  end
  for _, other in ipairs(book.sheets) do
    if other ~= sheet and other.part then
      local changed = change(other.part, function(text)
        if not names(text) then
          return nil
        end
        return named(move, false, M.expand(text))
      end)
      other.moved = other.moved or changed
    end
  end
  for _, entry in ipairs(book.archive.entries) do
    local part = entry.name:lower()
    if part:find("^xl/charts/[^/]*%.xml$") then
      change(entry.name, function(text)
        return names(text) and formulas(move, false, text, { "c:f", "cx:f", "f" }) or nil
      end, true)
    elseif part:find("^xl/pivotcache/pivotcachedefinition[^/]*%.xml$") then
      change(entry.name, function(text)
        return (
          gsub(text, "<worksheetSource%s[^>]*>", function(tag)
            local at, ref = X.attr(tag, "sheet"), X.attr(tag, "ref")
            if at and ref and at:lower() == name:lower() and not X.attr(tag, "r:id") then
              local now = area(move, ref)
              return now and X.set_attr(tag, "ref", now) or nil
            end
          end)
        )
      end)
    end
  end
end

---A sheet's text with each formula that cells share written in each of them: once rows go, one
---formula does not do for all.
---@param text string
---@param masters table? those of the text before it, when it is a piece of a sheet
---@return string
function M.expand(text, masters)
  if not find(text, "shared", 1, true) then
    return text
  end
  masters = masters or {}
  -- The cells with one, by the place of their <f>.
  local out, from = {}, 1
  for s, e, tag, inner in X.elements(text, "c") do
    local fs, fe, f, body = X.element(inner, "f")
    if fs and X.attr(f, "t") == "shared" then
      local id, c, r = X.attr(f, "si") or "", S.place(X.attr(tag, "r") or "")
      if body ~= "" then
        masters[id] = { f = X.unescape(body), c = c, r = r }
      end
      local m = masters[id]
      if m and c then
        local own = body ~= "" and body or X.escape(F.copied(m.f, r - m.r, c - m.c))
        f = X.set_attr(X.set_attr(X.set_attr(f, "t", nil), "ref", nil), "si", nil)
        f = gsub(f, "%s*/?>$", ">")
        out[#out + 1] = sub(text, from, s - 1)
        out[#out + 1] = tag
          .. sub(inner, 1, fs - 1)
          .. f
          .. own
          .. "</f>"
          .. sub(inner, fe + 1)
          .. "</c>"
        from = e + 1
      end
    end
  end
  out[#out + 1] = sub(text, from)
  return table.concat(out)
end

---The array formulas (and data tables) in a text, added to a list: { ref, first, last (rows), c1,
---c2 }.
---@param text string
---@param list table[]
function M.arrays(text, list)
  if not find(text, "<f%s") then
    return
  end
  for tag in text:gmatch("<f%s[^>]*>") do
    local t = X.attr(tag, "t")
    local ref = (t == "array" or t == "dataTable") and X.attr(tag, "ref")
    if ref then
      local c1, first, c2, last = S.area(ref)
      list[#list + 1] = { ref = ref, first = first, last = last, c1 = c1, c2 = c2 }
    end
  end
end

---Names changed in every part: sheets' (names[its name in lowercase]: the new one, or false when
---it is gone) and Excel tables' columns (tables[...]: false, or { [column in lowercase] = new or
---false }).
---@param book table
---@param names table<string, string|false>
---@param tables table<string, table|false>
function M.names(book, names, tables)
  if not (next(names) or next(tables)) then
    return
  end
  local move = {
    change = function(f)
      return F.names(f, function(name)
        return names[name:lower()]
      end, function(name)
        local t = tables[name:lower()]
        if not t then
          return t
        end
        return function(column)
          return t[column:lower()]
        end
      end)
    end,
  }
  local function change(part, f)
    local text = book:part(part, true)
    local new = text and f(text)
    if new and new ~= text then
      book:put(part, new)
      return true
    end
    return false
  end
  change(book.main, function(text)
    return formulas(move, false, text, { "definedName" })
  end)
  for _, sheet in ipairs(book.sheets) do
    if sheet.part and names[sheet.name:lower()] ~= false then
      sheet.moved = change(sheet.part, function(text)
        return named(move, false, text)
      end) or sheet.moved
    end
  end
  for _, entry in ipairs(book.archive.entries) do
    local part = entry.name:lower()
    if part:find("^xl/charts/[^/]*%.xml$") then
      change(entry.name, function(text)
        return formulas(move, false, text, { "c:f", "cx:f", "f" })
      end)
    elseif part:find("^xl/tables/[^/]*%.xml$") then
      change(entry.name, function(text)
        return formulas(move, false, text, { "calculatedColumnFormula", "totalsRowFormula" })
      end)
    elseif part:find("^xl/pivotcache/pivotcachedefinition[^/]*%.xml$") then
      change(entry.name, function(text)
        return (
          gsub(text, "<worksheetSource%s[^>]*>", function(tag)
            local new = names[(X.attr(tag, "sheet") or ""):lower()]
            return new and not X.attr(tag, "r:id") and X.set_attr(tag, "sheet", new) or nil
          end)
        )
      end)
    end
  end
end

---What a cell says, its own place already new.
---@param move table
---@param text string
---@return string
function M.cell(move, text)
  text = gsub(text, "<f%s[^>]*>", function(tag)
    local ref = X.attr(tag, "ref")
    local now = ref and area(move, ref)
    return now and X.set_attr(tag, "ref", now) or nil
  end)
  return formulas(move, true, text, { "f" })
end

return M
