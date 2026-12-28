-- A workbook's sheets made, taken away and renamed, and a new workbook: the parts that say which
-- parts there are ([Content_Types].xml, the relationships, xl/workbook.xml).
local M = {}

local E = require("flatql.error")
local X = require("flatql.codec.xlsx.xml")
local shift = require("flatql.codec.xlsx.shift")

local KIND = "application/vnd.openxmlformats-officedocument.spreadsheetml."
local MAIN_KIND = {
  xlsx = KIND .. "sheet.main+xml",
  xlsm = "application/vnd.ms-excel.sheet.macroEnabled.main+xml",
}
local STYLES = '<styleSheet xmlns="%s"><fonts count="1"><font><sz val="11"/><name val="Calibri"/>'
  .. '<family val="2"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill>'
  .. '<fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/>'
  .. '<right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" '
  .. 'fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="1"><xf numFmtId="0" '
  .. 'fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs><cellStyles count="1"><cellStyle '
  .. 'name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>'

---The parts of a workbook without sheets: { [name] = text }, and their names in order.
---@param ext string
---@return table<string, string> parts, string[] names
function M.blank(ext)
  local rels =
    '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
  local parts = {
    ["[Content_Types].xml"] = X.HEAD
      .. '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
      .. '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.'
      .. 'relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>'
      .. ('<Override PartName="/xl/workbook.xml" ContentType="%s"/>'):format(
        MAIN_KIND[ext] or MAIN_KIND.xlsx
      )
      .. ('<Override PartName="/xl/styles.xml" ContentType="%s"/></Types>'):format(
        KIND .. "styles+xml"
      ),
    ["_rels/.rels"] = X.HEAD
      .. rels
      .. ('<Relationship Id="rId1" Type="%s/officeDocument" Target="xl/workbook.xml"/>'):format(
        X.RELS
      )
      .. "</Relationships>",
    ["xl/workbook.xml"] = X.HEAD
      .. ('<workbook xmlns="%s" xmlns:r="%s"><bookViews><workbookView xWindow="0" yWindow="0" '):format(
        X.MAIN,
        X.RELS
      )
      .. 'windowWidth="24000" windowHeight="12000"/></bookViews><sheets></sheets></workbook>',
    ["xl/_rels/workbook.xml.rels"] = X.HEAD
      .. rels
      .. ('<Relationship Id="rId1" Type="%s/styles" Target="styles.xml"/></Relationships>'):format(
        X.RELS
      ),
    ["xl/styles.xml"] = X.HEAD .. STYLES:format(X.MAIN),
  }
  return parts,
    {
      "[Content_Types].xml",
      "_rels/.rels",
      "xl/workbook.xml",
      "xl/_rels/workbook.xml.rels",
      "xl/styles.xml",
    }
end

---Raises when a name cannot be a sheet's.
---@param name string
function M.check_name(name)
  local n = #name:gsub("[\128-\191]", "") + select(2, name:gsub("[\240-\247]", ""))
  local why = name == "" and "it is empty"
    or n > 31 and "it is longer than 31 characters"
    or name:find("[%[%]:%*%?/\\]") and "it has one of [ ] : * ? / \\"
    or name:find("%c") and "it has a control character"
    or (name:find("^'") or name:find("'$")) and "it begins or ends with '"
    or name:lower() == "history" and "Excel keeps it for itself"
  if why then
    E.raise("ERROR", "%s cannot be a sheet's name: %s", name, why)
  end
end

---A part for a new sheet.
---@param book table
---@param sheet table
function M.add_sheet(book, sheet)
  sheet.part = book:new_part("xl/worksheets/sheet%d.xml", KIND .. "worksheet+xml")
  sheet.rid = book:relate(book.main, "worksheet", sheet.part)
end

-- What the parts reached from some name, themselves too.
local function reached(book, parts)
  local seen, list = {}, {}
  for _, p in ipairs(parts) do
    list[#list + 1] = p
  end
  while list[1] do
    local part = table.remove(list)
    if not seen[part:lower()] then
      seen[part:lower()] = part
      for _, r in pairs(book:rels(part)) do
        if not r.external then
          list[#list + 1] = r.target
        end
      end
    end
  end
  return seen
end

-- Elements of a name left out of a part, those that gone(tag) says.
local function without(book, part, name, gone)
  local text = assert(book:part(part))
  local out, from = {}, 1
  for s, e, tag in X.elements(text, name) do
    if gone(tag) then
      out[#out + 1] = text:sub(from, s - 1)
      from = e + 1
    end
  end
  if out[1] then
    out[#out + 1] = text:sub(from)
    book:put(part, table.concat(out))
  end
end

---Parts taken out of the workbook, with the relationships they have.
---@param book table
---@param parts table<string, string> by their names in lowercase
function M.remove(book, parts)
  for _, part in pairs(parts) do
    book.changed[part] = false
    local rels = book.rels_of(part)
    if book:part(rels) then
      book.changed[rels] = false
    end
    book:forget(part)
    book:forget(rels)
  end
  without(book, "[Content_Types].xml", "Override", function(tag)
    return parts[(X.attr(tag, "PartName") or ""):gsub("^/", ""):lower()] ~= nil
  end)
end

---The workbook's sheets as a list says: { name, sheet } each, in order; a sheet of the workbook
---that is not in it goes, with the parts only it has.
---@param book table
---@param view table[]
function M.arrange(book, view)
  local names, tables, kept, was = {}, {}, {}, {}
  for i, slot in ipairs(view) do
    kept[slot.sheet] = i
    if slot.sheet.name ~= slot.name and not slot.sheet.new then
      names[slot.sheet.name:lower()] = slot.name
    end
  end
  local gone = {}
  for i, sheet in ipairs(book.sheets) do
    was[i - 1] = kept[sheet] and kept[sheet] - 1 or false
    if not kept[sheet] then
      gone[#gone + 1] = sheet
      names[sheet.name:lower()] = false
      for _, t in ipairs(sheet.part and book:tables(sheet) or {}) do
        tables[t.name:lower()] = false
      end
    end
  end
  shift.names(book, names, tables)
  if gone[1] then
    local lost, ids = {}, {}
    for _, sheet in ipairs(gone) do
      local r = book:rels(book.main)[sheet.rid]
      lost[#lost + 1], ids[sheet.rid] = r and r.target, true
    end
    without(book, book.rels_of(book.main), "Relationship", function(tag)
      return ids[X.attr(tag, "Id")]
    end)
    local own, others = reached(book, lost), reached(book, { "" })
    for key in pairs(others) do
      own[key] = nil
    end
    M.remove(book, own)
  end
  -- The list of sheets, and what counts by its order.
  local text = assert(book:part(book.main))
  local s, e, tag, inner = X.element(text, "sheets")
  local tags, top = {}, 0
  for _, _, t in X.elements(inner, "sheet") do
    tags[t:match("%s[%w_]+:id%s*=%s*[\"']([^\"']*)") or ""] = t
    top = math.max(top, tonumber(X.attr(t, "sheetId")) or 0)
  end
  local list = {}
  local prefix = text:match('xmlns:([%w_]+)="' .. X.RELS:gsub("%p", "%%%0") .. '"')
  for i, slot in ipairs(view) do
    local t = tags[slot.sheet.rid]
    if t then
      t = slot.sheet.name ~= slot.name and X.set_attr(t, "name", slot.name) or t
    else
      top = top + 1
      t = ('<sheet name="%s" sheetId="%d" %s="%s"%s/>'):format(
        X.escape_attr(slot.name),
        top,
        prefix and prefix .. ":id" or "r:id",
        slot.sheet.rid,
        prefix and "" or ' xmlns:r="' .. X.RELS .. '"'
      )
    end
    list[i] = t
  end
  tag = tag:gsub("%s*/>$", ">")
  text = text:sub(1, s - 1) .. tag .. table.concat(list) .. "</sheets>" .. text:sub(e + 1)
  local out, from = {}, 1
  for ds, de, t, f in X.elements(text, "definedName") do
    local at = tonumber(X.attr(t, "localSheetId"))
    if at and was[at] ~= at then
      out[#out + 1] = text:sub(from, ds - 1)
      if was[at] then
        out[#out + 1] = X.set_attr(t, "localSheetId", was[at]) .. f .. "</definedName>"
      end
      from = de + 1
    end
  end
  out[#out + 1] = text:sub(from)
  text = table.concat(out):gsub("<definedNames>%s*</definedNames>", "")
  text = text:gsub("<workbookView[%s/][^>]*>", function(t)
    for _, k in ipairs({ "activeTab", "firstSheet" }) do
      local at = tonumber(X.attr(t, k))
      if at and was[at] ~= at then
        t = X.set_attr(t, k, was[at] or nil)
      end
    end
    return t
  end)
  book:put(book.main, text)
  -- The names Windows shows without opening the file.
  local app = book:part("docProps/app.xml")
  if app then
    app =
      app:gsub("<HeadingPairs>.-</HeadingPairs>", ""):gsub("<TitlesOfParts>.-</TitlesOfParts>", "")
    book:put("docProps/app.xml", app)
  end
  book.sheets, book.by_name = {}, {}
  for i, slot in ipairs(view) do
    slot.sheet.name = slot.name
    book.sheets[i], book.by_name[slot.name:lower()] = slot.sheet, slot.sheet
  end
end

---An Excel table's part after ALTER TABLE changed its columns: at is its first column's number.
---@param text string
---@param ops table[] rows.lua M.alter's
---@return string
function M.table_columns(text, ops)
  for _, op in ipairs(ops) do
    local s, e, tag, inner = X.element(text, "tableColumns")
    local list, top, at = {}, 0, nil
    for cs, ce, t in X.elements(inner, "tableColumn") do
      top = math.max(top, tonumber(X.attr(t, "id")) or 0)
      local whole = inner:sub(cs, ce)
      local mine = (X.attr(t, "name") or "") == (op.op == "rename" and op.old or op.name)
      if mine and op.op == "rename" then
        whole = X.set_attr(t, "name", op.new) .. whole:sub(#t + 1)
      end
      if mine and op.op == "drop" then
        at = #list
      else
        list[#list + 1] = whole
      end
    end
    if op.op == "add" then
      list[#list + 1] = ('<tableColumn id="%d" name="%s"/>'):format(top + 1, X.escape_attr(op.name))
    end
    text = text:sub(1, s - 1)
      .. X.set_attr(tag, "count", #list)
      .. table.concat(list)
      .. "</tableColumns>"
      .. text:sub(e + 1)
    if at then -- a filter by it goes, those after it move
      local out, from = {}, 1
      for fs, fe, t in X.elements(text, "filterColumn") do
        local id = tonumber(X.attr(t, "colId")) or 0
        if id >= at then
          out[#out + 1] = text:sub(from, fs - 1)
          if id > at then
            out[#out + 1] = X.set_attr(t, "colId", id - 1) .. text:sub(fs + #t, fe)
          end
          from = fe + 1
        end
      end
      out[#out + 1] = text:sub(from)
      text = table.concat(out)
    end
  end
  return text
end

return M
