-- A workbook (.xlsx, .xlsm; ECMA-376, Office Open XML): a ZIP archive of XML parts. Its sheets in
-- their order, what they share (strings, styles), the parts read when they are asked for.
--
--   book { archive, file, sheets = { sheet... }, by_name = { [lowercased name] = sheet },
--          since1904 }
--   sheet { name, part (nil: a chart sheet), id, hidden }
local M = {}

local E = require("flatql.error")
local X = require("flatql.codec.xlsx.xml")
local S = require("flatql.codec.xlsx.sheet")
local rows = require("flatql.codec.xlsx.rows")
local shift = require("flatql.codec.xlsx.shift")
local styles = require("flatql.codec.xlsx.styles")
local zip = require("flatql.codec.zip")

local Book = {}
Book.__index = Book

local function fail(file, ...)
  E.raise_at("CORRUPT", { file = file }, ...)
end

-- A part's name from a relationship's target, relative to the part that has it.
local function resolve(from, target)
  if target:sub(1, 1) == "/" then
    return target:sub(2)
  end
  local dir = from:match("^(.*/)[^/]*$") or ""
  local path = dir .. target
  repeat
    local n
    path, n = path:gsub("[^/]+/%.%./", "", 1)
  until n == 0
  return (path:gsub("%./", ""))
end

---A part's text, its prefixes gone (xml.lua plain); nil when the workbook has none of the name.
---@param name string
---@param raw boolean? with its prefixes: a part whose text is changed, not read
---@return string?
function Book:part(name, raw)
  local key = name:lower()
  local text = self.parts[key]
  if text == nil then
    text = self.changed[name]
  end
  if text == nil then
    local err
    text, err = zip.data(self.archive, name)
    if err then
      fail(self.file, "%s", err)
    end
    if text then
      if text:find("^\254\255") or text:find("^\255\254") then
        fail(self.file, "%s is UTF-16, which flatql does not read", name)
      end
      if raw then
        return text
      end
      text = X.plain(text)
    end
    self.parts[key] = text or false
  end
  return text or nil
end

---A part's text is not kept: it is read again when it is asked for.
---@param name string
function Book:forget(name)
  self.parts[name:lower()] = nil
end

---A part's new text, written by M.write.
---@param name string
---@param text string
function Book:put(name, text)
  self.changed[name] = text
  self.parts[name:lower()] = text
end

-- The part that says what a part names.
local function rels_of(part)
  local dir, file = part:match("^(.-)([^/]*)$")
  return dir .. "_rels/" .. file .. ".rels"
end

---The parts a part names: { [id] = { type (the last word of its URI), target (a part's name),
---external } }.
---@param part string
---@return table
function Book:rels(part)
  local out = {}
  local text = self:part(rels_of(part))
  for _, _, tag in X.elements(text or "", "Relationship") do
    local id, target = X.attr(tag, "Id"), X.attr(tag, "Target")
    if id and target then
      local external = X.attr(tag, "TargetMode") == "External"
      out[id] = {
        type = (X.attr(tag, "Type") or ""):match("[^/]*$"),
        target = external and target or resolve(part, target),
        external = external,
      }
    end
  end
  return out
end

-- The part a relationship of the workbook's has, by its type.
local function shared(self, kind)
  for _, r in pairs(self:rels(self.main)) do
    if r.type == kind and not r.external then
      return r.target
    end
  end
end

---The shared strings, in their order.
---@return string[]
function Book:strings()
  if not self.sst then
    local out = {}
    local part = shared(self, "sharedStrings")
    for _, _, _, inner in X.elements(part and self:part(part) or "", "si") do
      out[#out + 1] = S.text_of(inner)
    end
    self.sst = out
  end
  return self.sst
end

---The styles (styles.lua read).
---@return table
function Book:styles()
  if not self.style then
    local part = shared(self, "styles")
    self.style = styles.read(part and self:part(part))
    self.style.part = part
  end
  return self.style
end

---The Excel tables of a sheet: { name, part, c1, r1, c2, r2, headers, totals (their rows) }.
---@param sheet table
---@return table[]
function Book:tables(sheet)
  local out = {}
  for _, r in pairs(self:rels(sheet.part)) do
    local text = r.type == "table" and self:part(r.target)
    local _, _, tag = X.element(text or "", "table")
    local c1, r1, c2, r2 = S.area(X.attr(tag or "", "ref") or "")
    if c1 then
      out[#out + 1] = {
        name = X.attr(tag, "displayName") or X.attr(tag, "name") or "",
        part = r.target,
        c1 = c1,
        r1 = r1,
        c2 = c2,
        r2 = r2,
        headers = tonumber(X.attr(tag, "headerRowCount")) or 1,
        totals = tonumber(X.attr(tag, "totalsRowCount")) or 0,
      }
    end
  end
  table.sort(out, function(a, b)
    return a.part < b.part
  end)
  return out
end

---The values of a sheet's table (sheet.lua decode), kept until take is asked for; nil and why
---when the sheet is no table.
---@param sheet table
---@param take boolean? the caller's: not kept
---@return table? t, string? why, boolean? blank
function Book:decode(sheet, take)
  if not sheet.part then
    return nil, "it is a chart"
  end
  local got = sheet.read
  if not got then
    got = { S.decode(self, sheet, self:part(sheet.part) or "") }
    self.parts[sheet.part:lower()] = nil -- (far larger than what it says)
    sheet.read, sheet.is_table = got, got[1] ~= nil
  end
  if take and got[1] then
    sheet.read = nil
  end
  return got[1], got[2], got[3]
end

---Whether a sheet is a table; else why not, and whether it is blank.
---@param sheet table
---@return boolean ok, string? why, boolean? blank
function Book:check(sheet)
  if sheet.is_table then
    return true -- (its values may have been taken)
  end
  local t, why, blank = self:decode(sheet)
  return t ~= nil, why, blank
end

-- Whether a cell of the workbook has a formula.
local function has_formulas(self)
  if self.formulas == nil then
    self.formulas = self.archive.by_name["xl/calcchain.xml"] ~= nil
    for _, sheet in ipairs(self.sheets) do
      if self.formulas then
        break
      elseif sheet.part then
        self.formulas = (self:part(sheet.part) or ""):find("<f[%s/>]") ~= nil
        self:forget(sheet.part)
      end
    end
  end
  return self.formulas
end

-- The workbook's part saying that Excel computes every formula when it opens the file.
local function compute_on_load(text)
  local s, e, tag = X.element(text, "calcPr")
  if s then
    local new = X.set_attr(tag, "fullCalcOnLoad", 1)
    return text:sub(1, s - 1) .. new .. text:sub(s + #tag, e) .. text:sub(e + 1)
  end
  local at -- (the elements before it, in the order the format wants them)
  for _, name in ipairs({ "sheets", "functionGroups", "externalReferences", "definedNames" }) do
    local from, to = X.element(text, name)
    at = from and to or at
  end
  return text:sub(1, at) .. '<calcPr calcId="0" fullCalcOnLoad="1"/>' .. text:sub(at + 1)
end

-- An Excel table's part with its last row another.
local function resized(text, last)
  local s, _, tag = X.element(text, "table")
  local c1, r1, c2 = S.area(X.attr(tag, "ref") or "")
  ---@cast c1 -nil
  local totals = tonumber(X.attr(tag, "totalsRowCount")) or 0
  local function area(to)
    return ("%s%d:%s%d"):format(S.letters(c1), r1, S.letters(c2), to)
  end
  local new = X.set_attr(tag, "ref", area(last + totals))
  text = text:sub(1, s - 1) .. new .. text:sub(s + #tag)
  local fs, _, ftag = X.element(text, "autoFilter")
  if fs then
    text = text:sub(1, fs - 1) .. X.set_attr(ftag, "ref", area(last)) .. text:sub(fs + #ftag)
  end
  return text
end

-- The order Excel computes formulas in, which it makes again when there is none: it names cells
-- that moved.
local function forget_order(self)
  local rels = rels_of(self.main)
  for id, r in pairs(self:rels(self.main)) do
    if r.type == "calcChain" then
      local function without(part, name, attr, value)
        local text = assert(self:part(part))
        for s, e, tag in X.elements(text, name) do
          if X.attr(tag, attr) == value then
            self:put(part, text:sub(1, s - 1) .. text:sub(e + 1))
            return
          end
        end
      end
      without(rels, "Relationship", "Id", id)
      without("[Content_Types].xml", "Override", "PartName", "/" .. r.target)
      self.changed[r.target] = false
    end
  end
end

---The workbook's bytes with sheets changed: docs, their trees (rows.lua).
---@param docs table[]
---@return string
function Book:write(docs)
  local moves = {}
  for i, doc in ipairs(docs) do
    moves[i] = rows.moved(doc)
    self:put(doc.sheet.part, rows.serialize(doc))
  end
  for i in ipairs(docs) do
    if moves[i] then
      has_formulas(self) -- (before the chain that says so goes)
      shift.others(self, moves[i])
      forget_order(self)
    end
  end
  for i, doc in ipairs(docs) do
    local t, last = doc.layout.table, doc.records[#doc.records]
    if t and (doc.added or moves[i]) then
      -- (Excel wants a row in it, blank when there is none)
      self:put(t.part, resized(assert(self:part(t.part)), last and last.r or doc.layout.row + 1))
    end
  end
  if self.style and self.style.changed then
    self:put(self.style.part, self.style.text)
  end
  if has_formulas(self) then
    self:put(self.main, compute_on_load(assert(self:part(self.main))))
  end
  return zip.write(self.archive, self.changed)
end

---The workbook is now what M.write gave: its bytes, once they are in its file.
---@param bytes string
---@param docs table[] as M.write's
function Book:written(bytes, docs)
  self.archive = assert(zip.read(bytes))
  self.changed, self.parts = {}, {}
  if self.style then
    self.style.changed = nil
  end
  for _, doc in ipairs(docs) do
    doc.added, doc.ops, doc.sheet.read = nil, nil, nil
  end
end

---A workbook from its file's bytes; raises CORRUPT when it is none.
---@param bytes string
---@param file string? for the errors
---@return table
function M.open(bytes, file)
  if bytes:sub(1, 8) == "\208\207\17\224\161\177\26\225" then
    fail(file, "not an .xlsx workbook: one with a password, or of Excel's format before 2007")
  end
  local archive, err = zip.read(bytes)
  if not archive then
    fail(file, "not a workbook: %s", err)
  end
  local self = setmetatable({ archive = archive, file = file, parts = {}, changed = {} }, Book)
  local main
  for _, r in pairs(self:rels("")) do
    if r.type == "officeDocument" then
      main = r.target
    end
  end
  local text = main and self:part(main)
  if not text or not text:find("<workbook[%s>]") then
    fail(file, "not a workbook: it has no xl/workbook.xml")
  end
  ---@cast main -nil
  ---@cast text -nil
  self.main = main
  local _, _, pr = X.element(text, "workbookPr")
  local since = X.attr(pr or "", "date1904")
  self.since1904 = since == "1" or since == "true"
  self.sheets, self.by_name = {}, {}
  local rels = self:rels(main)
  local _, _, _, list = X.element(text, "sheets")
  for _, _, tag in X.elements(list or "", "sheet") do
    local id = tag:match("%s[%w_]+:id%s*=%s*[\"']([^\"']*)")
    local r = rels[id or ""]
    local state = X.attr(tag, "state")
    local sheet = {
      name = X.attr(tag, "name") or "",
      id = X.attr(tag, "sheetId"),
      rid = id,
      part = r and r.type == "worksheet" and r.target or nil,
      hidden = state ~= nil and state ~= "visible",
    }
    self.sheets[#self.sheets + 1] = sheet
    self.by_name[sheet.name:lower()] = sheet
  end
  return self
end

return M
