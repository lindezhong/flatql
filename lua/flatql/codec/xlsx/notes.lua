-- The notes (Excel's comments) of a sheet's cells, read and written: their text is in one part,
-- the boxes they are shown in are shapes of another (VML, which only Excel's old formats use else).
local M = {}

local S = require("flatql.codec.xlsx.sheet")
local shift = require("flatql.codec.xlsx.shift")
local X = require("flatql.codec.xlsx.xml")

local find, sub, gsub, format = string.find, string.sub, string.gsub, string.format

local AUTHOR = "flatql"
local TYPE = "application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml"
local VML_TYPE = "application/vnd.openxmlformats-officedocument.vmlDrawing"

-- The sheet's part of a kind of relationship.
local function related(book, sheet, kind)
  for id, r in pairs(book:rels(sheet.part)) do
    if r.type == kind and not r.external then
      return r.target, id
    end
  end
end

-- A <text>'s text: its runs together, without what is written above them (phonetic).
local function text_of(inner)
  local out = {}
  inner = gsub(inner, "<rPh[%s>].-</rPh>", "")
  for _, _, _, t in X.elements(inner, "t") do
    out[#out + 1] = X.cell_text(t)
  end
  return (gsub(table.concat(out), "\r\n?", "\n"))
end

---The notes of a sheet: { [cell] = text }.
---@param book table
---@param sheet table
---@return table<string, string>
function M.read(book, sheet)
  local out = {}
  local part = related(book, sheet, "comments")
  for _, _, tag, inner in X.elements(part and book:part(part) or "", "comment") do
    local ref = X.attr(tag, "ref")
    local _, _, _, text = X.element(inner, "text")
    if ref then
      out[gsub(ref, "%$", "")] = text_of(text)
    end
  end
  return out
end

-- How wide and high a note's box is, in columns and rows, so that its text is seen.
local function size(text)
  local lines, width = 0, 0
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    lines = lines + 1 + math.floor(#line / 60)
    width = math.max(width, math.min(#line, 60))
  end
  return math.max(2, math.ceil(width / 9)), math.max(3, lines + 1)
end

local function shape(id, c, r, text)
  local w, h = size(text)
  return format(
    '<v:shape id="_x0000_s%d" type="#_x0000_t202" style="position:absolute;margin-left:80pt;'
      .. 'margin-top:5pt;width:%dpt;height:%dpt;z-index:1;visibility:hidden" fillcolor="#ffffe1" '
      .. 'o:insetmode="auto"><v:fill color2="#ffffe1"/><v:shadow color="black" obscured="t"/>'
      .. '<v:path o:connecttype="none"/><v:textbox style="mso-direction-alt:auto">'
      .. '<div style="text-align:left"></div></v:textbox><x:ClientData ObjectType="Note">'
      .. "<x:MoveWithCells/><x:SizeWithCells/><x:Anchor>%d, 15, %d, 2, %d, 15, %d, 4</x:Anchor>"
      .. "<x:AutoFill>False</x:AutoFill><x:Row>%d</x:Row><x:Column>%d</x:Column></x:ClientData>"
      .. "</v:shape>",
    id,
    w * 48,
    h * 15,
    c,
    math.max(r - 2, 0),
    c + w,
    math.max(r - 2, 0) + h,
    r - 1,
    c - 1
  )
end

local VML = '<xml xmlns:v="urn:schemas-microsoft-com:vml" '
  .. 'xmlns:o="urn:schemas-microsoft-com:office:office" '
  .. 'xmlns:x="urn:schemas-microsoft-com:office:excel"><o:shapelayout v:ext="edit">'
  .. '<o:idmap v:ext="edit" data="%d"/></o:shapelayout><v:shapetype id="_x0000_t202" '
  .. 'coordsize="21600,21600" o:spt="202" path="m,l,21600r21600,l21600,xe">'
  .. '<v:stroke joinstyle="miter"/><v:path gradientshapeok="t" o:connecttype="rect"/>'
  .. "</v:shapetype></xml>"

-- A note's shape: its cell, 0-based; nil when it is a control's.
local function cell_of(box)
  if find(box, "ObjectType%s*=%s*[\"']Note") then
    return tonumber(box:match("<%w+:Row>%s*(%d+)")), tonumber(box:match("<%w+:Column>%s*(%d+)"))
  end
end

-- What of a sheet's elements comes after legacyDrawing, in the order they have.
local AFTER = {}
for name in
  ([[legacyDrawingHF drawingHF picture oleObjects controls webPublishItems tableParts extLst
  mc:AlternateContent]]):gmatch("%S+")
do
  AFTER[name] = true
end

---Notes changed: { [cell] = text, or false to take it away }.
---@param book table
---@param sheet table
---@param changes table<string, string|false>
function M.write(book, sheet, changes)
  local part = related(book, sheet, "comments")
  if not part then
    if not next(changes) then
      return
    end
    part = book:new_part("xl/comments%d.xml", TYPE)
    book:relate(sheet.part, "comments", part)
    book:put(
      part,
      X.HEAD
        .. '<comments xmlns="'
        .. X.MAIN
        .. '"><authors></authors><commentList></commentList></comments>'
    )
  end
  local vml, id = related(book, sheet, "vmlDrawing")
  if not vml then
    vml = book:new_part("xl/drawings/vmlDrawing%d.vml", VML_TYPE, "vml")
    id = book:relate(sheet.part, "vmlDrawing", vml)
    book:put(vml, VML:format(tonumber(vml:match("(%d+)%.vml$")) or 1))
  end
  local text = assert(book:part(sheet.part))
  if not find(text, "<legacyDrawing[%s]") then
    local at
    local _, data = X.element(text, "sheetData")
    for s, name in X.children(text, data + 1) do
      if AFTER[name] or name == "/" then
        at = s
        break
      end
    end
    local r = text:match('xmlns:([%w_]+)="' .. gsub(X.RELS, "%p", "%%%0") .. '"')
    local tag = r and format('<legacyDrawing %s:id="%s"/>', r, id)
      or format('<legacyDrawing xmlns:r="%s" r:id="%s"/>', X.RELS, id)
    book:put(sheet.part, sub(text, 1, at - 1) .. tag .. sub(text, at))
  end
  text = assert(book:part(part))
  local boxes = assert(book:part(vml, true))
  local author
  -- The author, added when the part has not had it.
  local function by()
    local s, e, _, inner = X.element(text, "authors")
    local n = 0
    for _, _, _, name in X.elements(inner, "author") do
      if name == AUTHOR then
        author = n
      end
      n = n + 1
    end
    if not author then
      author = n
      local new = "<authors>" .. inner .. "<author>" .. AUTHOR .. "</author></authors>"
      text = sub(text, 1, s - 1) .. new .. sub(text, e + 1)
    end
    return author
  end
  local refs = {}
  for ref in pairs(changes) do
    refs[#refs + 1] = ref
  end
  table.sort(refs)
  for _, ref in ipairs(refs) do
    local new = changes[ref]
    local c, r = S.place(ref)
    ---@cast c -nil
    ---@cast r -nil
    local body = new and '<text><t xml:space="preserve">' .. X.of_text(new) .. "</t></text>"
    local from, to, before
    for s, e, tag in X.elements(text, "comment") do
      local at = X.attr(tag, "ref") or ""
      local c2, r2 = S.place(at)
      if at == ref then
        from, to = s, e
        break
      elseif r2 and (r2 > r or r2 == r and c2 > c) then
        before = before or s
      end
    end
    if new then
      local who = by() -- (it moves what is after the authors)
      local tag = format('<comment ref="%s" authorId="%d">', ref, who) .. body .. "</comment>"
      if from then
        from, to = nil, nil
        for s, e, t in X.elements(text, "comment") do
          if X.attr(t, "ref") == ref then
            from, to = s, e
          end
        end
        text = sub(text, 1, from - 1) .. tag .. sub(text, to + 1)
      else
        before = nil
        for s, _, t in X.elements(text, "comment") do
          local c2, r2 = S.place(X.attr(t, "ref") or "")
          if r2 and (r2 > r or r2 == r and c2 > c) then
            before = s
            break
          end
        end
        before = before or find(text, "</commentList>", 1, true)
        if not before then -- (<commentList/>)
          text = gsub(text, "<commentList%s*/>", "<commentList></commentList>", 1)
          before = find(text, "</commentList>", 1, true)
        end
        ---@cast before -nil
        text = sub(text, 1, before - 1) .. tag .. sub(text, before)
      end
    elseif from then
      text = sub(text, 1, from - 1) .. sub(text, to + 1)
    end
    local old
    for s, e in shift.shapes(boxes) do
      local row, col = cell_of(sub(boxes, s, e))
      if row == r - 1 and col == c - 1 then
        old = { s, e }
        break
      end
    end
    if old and not new then
      boxes = sub(boxes, 1, old[1] - 1) .. sub(boxes, old[2] + 1)
    elseif new and not old then
      local last = (tonumber(boxes:match('data="(%d+)"')) or 1) * 1024
      for n in boxes:gmatch("_x0000_s(%d+)") do
        last = math.max(last, tonumber(n) --[[@as number]])
      end
      local stop = assert(find(boxes, "</xml%s*>"))
      local box = shape(last + 1, c, r, new)
      if not find(boxes, "^%s*<xml[^>]*xmlns:v=") and not find(boxes, "<xml[^>]*xmlns:v=") then
        box = gsub(
          box,
          "^<v:shape",
          '<v:shape xmlns:v="urn:schemas-microsoft-com:vml" '
            .. 'xmlns:o="urn:schemas-microsoft-com:office:office" '
            .. 'xmlns:x="urn:schemas-microsoft-com:office:excel"'
        )
      end
      boxes = sub(boxes, 1, stop - 1) .. box .. sub(boxes, stop)
    end
  end
  book:put(part, text)
  book:put(vml, boxes)
end

return M
