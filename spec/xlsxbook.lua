-- Workbooks for the specs, made from what their cells hold: as small as Excel opens them. A cell
-- is a number, a string (a shared one), a boolean, or its XML with %s for ' r="B2"' ("<c%s ...").
local zip = require("flatql.codec.zip")
local S = require("flatql.codec.xlsx.sheet")
local X = require("flatql.codec.xlsx.xml")

local M = {}

local HEAD = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\r\n'
local REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
local PKG = "http://schemas.openxmlformats.org/package/2006/"
local KIND = "application/vnd.openxmlformats-officedocument.spreadsheetml."

-- The styles of the cells: s="1" a date, 2 a time, 3 both, 4 [h]:mm, 5 0.00, 6 a custom date.
M.STYLES = HEAD
  .. '<styleSheet xmlns="'
  .. X.MAIN
  .. '"><numFmts count="2"><numFmt numFmtId="164" formatCode="[h]:mm"/>'
  .. '<numFmt numFmtId="165" formatCode="yyyy\\-mm\\-dd;@"/></numFmts>'
  .. '<fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts>'
  .. '<fills count="2"><fill><patternFill patternType="none"/></fill>'
  .. '<fill><patternFill patternType="gray125"/></fill></fills>'
  .. '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>'
  .. '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
  .. '<cellXfs count="7">'
  .. ("0,14,21,22,164,2,165"):gsub("(%d+),?", function(id)
    return ('<xf numFmtId="%s" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>'):format(
      id
    )
  end)
  .. '</cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>'
  .. "</styleSheet>"

---The bytes of a workbook. o: { sheets = { { name, rows (each a list of cells, false for none; or
---{ r = number, ... }), xml? (its part instead), after? (XML after the rows), rels? (a list of
---{ id, type, target }), state? } ... }, parts? ({ [name] = text }), types? ({ [part] = its
---kind }), workbook? (XML after the sheets), pr? (workbookPr's attributes) }
---@param o table
---@return string
function M.make(o)
  local parts, names, strings, index = {}, {}, {}, {}
  local function part(name, text)
    parts[name] = text
    names[#names + 1] = name
  end
  local function cell(v, ref)
    local at = (' r="%s"'):format(ref)
    if type(v) == "number" then
      return ("<c%s><v>%s</v></c>"):format(at, ("%.17g"):format(v))
    elseif type(v) == "boolean" then
      return ('<c%s t="b"><v>%d</v></c>'):format(at, v and 1 or 0)
    elseif v:sub(1, 2) == "<c" then
      return (v:gsub("%%s", at, 1))
    end
    if not index[v] then
      strings[#strings + 1] = v
      index[v] = #strings - 1
    end
    return ('<c%s t="s"><v>%d</v></c>'):format(at, index[v])
  end
  part("[Content_Types].xml", "")
  part(
    "_rels/.rels",
    HEAD
      .. ('<Relationships xmlns="%srelationships"><Relationship Id="rId1" Type="%s/officeDocument" Target="xl/workbook.xml"/></Relationships>'):format(
        PKG,
        REL
      )
  )
  part("xl/workbook.xml", "")
  part("xl/_rels/workbook.xml.rels", "")
  local list, rels, types = {}, {}, {}
  for i, sheet in ipairs(o.sheets) do
    local file = ("xl/worksheets/sheet%d.xml"):format(i)
    local rows = {}
    for r, row in ipairs(sheet.rows or {}) do
      local n = row.r or r
      local cells = {}
      for c = 1, #row do
        if row[c] ~= false or row.keep then
          cells[#cells + 1] = cell(row[c], S.letters(c) .. n)
        end
      end
      rows[r] = ('<row r="%d">%s</row>'):format(n, table.concat(cells))
    end
    part(
      file,
      sheet.xml
        or HEAD
          .. ('<worksheet xmlns="%s" xmlns:r="%s"><sheetData>%s</sheetData>%s</worksheet>'):format(
            X.MAIN,
            REL,
            table.concat(rows),
            sheet.after or ""
          )
    )
    types[file] = KIND .. "worksheet+xml"
    if sheet.rels then
      local out = {}
      for k, r in ipairs(sheet.rels) do
        out[k] = ('<Relationship Id="%s" Type="%s/%s" Target="%s"/>'):format(r[1], REL, r[2], r[3])
      end
      part(
        ("xl/worksheets/_rels/sheet%d.xml.rels"):format(i),
        HEAD
          .. ('<Relationships xmlns="%srelationships">%s</Relationships>'):format(
            PKG,
            table.concat(out)
          )
      )
    end
    list[i] = ('<sheet name="%s" sheetId="%d"%s r:id="rId%d"/>'):format(
      X.escape_attr(sheet.name),
      i,
      sheet.state and (' state="%s"'):format(sheet.state) or "",
      i
    )
    rels[i] = ('<Relationship Id="rId%d" Type="%s/worksheet" Target="worksheets/sheet%d.xml"/>'):format(
      i,
      REL,
      i
    )
  end
  local n = #o.sheets
  rels[n + 1] = ('<Relationship Id="rId%d" Type="%s/styles" Target="styles.xml"/>'):format(
    n + 1,
    REL
  )
  part("xl/styles.xml", M.STYLES)
  types["xl/styles.xml"] = KIND .. "styles+xml"
  if #strings > 0 then
    rels[n + 2] = ('<Relationship Id="rId%d" Type="%s/sharedStrings" Target="sharedStrings.xml"/>'):format(
      n + 2,
      REL
    )
    local si = {}
    for i, s in ipairs(strings) do
      si[i] = ('<si><t xml:space="preserve">%s</t></si>'):format(X.of_text(s))
    end
    part(
      "xl/sharedStrings.xml",
      HEAD
        .. ('<sst xmlns="%s" count="%d" uniqueCount="%d">%s</sst>'):format(
          X.MAIN,
          #si,
          #si,
          table.concat(si)
        )
    )
    types["xl/sharedStrings.xml"] = KIND .. "sharedStrings+xml"
  end
  local extra = {}
  for name in pairs(o.parts or {}) do
    extra[#extra + 1] = name
  end
  table.sort(extra)
  for _, name in ipairs(extra) do
    if parts[name] == nil then
      part(name, "")
    end
    parts[name] = o.parts[name]
  end
  for name, kind in pairs(o.types or {}) do
    types[name] = kind:find("/", 1, true) and kind or KIND .. kind .. "+xml"
  end
  parts["xl/workbook.xml"] = HEAD
    .. ('<workbook xmlns="%s" xmlns:r="%s"><workbookPr%s/><sheets>%s</sheets>%s</workbook>'):format(
      X.MAIN,
      REL,
      o.pr and " " .. o.pr or "",
      table.concat(list),
      o.workbook or ""
    )
  types["xl/workbook.xml"] = KIND .. "sheet.main+xml"
  parts["xl/_rels/workbook.xml.rels"] = HEAD
    .. ('<Relationships xmlns="%srelationships">%s%s</Relationships>'):format(
      PKG,
      table.concat(rels),
      o.rels or ""
    )
  local over = {}
  for _, name in ipairs(names) do
    if types[name] then
      over[#over + 1] = ('<Override PartName="/%s" ContentType="%s"/>'):format(name, types[name])
    end
  end
  parts["[Content_Types].xml"] = HEAD
    .. ('<Types xmlns="%scontent-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Default Extension="vml" ContentType="application/vnd.openxmlformats-officedocument.vmlDrawing"/>%s</Types>'):format(
      PKG,
      table.concat(over)
    )
  return zip.write(nil, parts, names)
end

---An Excel table's part.
---@param id integer
---@param name string
---@param ref string
---@param columns string[]
---@param more string? attributes
---@return string
function M.table(id, name, ref, columns, more)
  local cols = {}
  for i, c in ipairs(columns) do
    cols[i] = ('<tableColumn id="%d" name="%s"/>'):format(i, X.escape_attr(c))
  end
  return HEAD
    .. ('<table xmlns="%s" id="%d" name="%s" displayName="%s" ref="%s"%s><tableColumns count="%d">%s</tableColumns></table>'):format(
      X.MAIN,
      id,
      name,
      name,
      ref,
      more or "",
      #cols,
      table.concat(cols)
    )
end

return M
