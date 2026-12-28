-- The number formats of a workbook (xl/styles.xml): which cells hold dates, their value being
-- days since 1900 like any other number's, only their format saying that they are.
local M = {}

local X = require("flatql.codec.xlsx.xml")

-- The formats every workbook has, by number, that are of dates (ECMA-376, 18.8.30), the East
-- Asian ones too; 46 is [h]:mm:ss, a length of time, which stays a number.
local BUILTIN = { [22] = "timestamp", [45] = "time", [47] = "time" }
for _, r in ipairs({ { 14, 17, "date" }, { 18, 21, "time" }, { 27, 31, "date" } }) do
  for id = r[1], r[2] do
    BUILTIN[id] = r[3]
  end
end
for id = 32, 35 do
  BUILTIN[id] = "time"
end
for _, id in ipairs({ 36, 50, 51, 52, 53, 54, 57, 58 }) do
  BUILTIN[id] = "date"
end
BUILTIN[55], BUILTIN[56] = "time", "time"

---What a number format shows: "date", "time", "timestamp", or nil for a number.
---@param code string
---@return string?
function M.kind_of(code)
  -- Its first section, without what it says in so many words, colours, locales and fills.
  local s = code:gsub('"[^"]*"', ""):gsub("\\.", ""):gsub("[_*].", "")
  s = s:match("^[^;]*"):lower()
  if s:find("%[[hms]+%]") then
    return nil
  end
  s = s:gsub("%[[^%]]*%]", ""):gsub("general", ""):gsub("[ap]m?/[ap]m?", "h"):gsub("e[+-]", "")
  local day = s:find("[ydeg]") ~= nil
  local clock = s:find("[hs]") ~= nil
  if not day and not clock and s:find("m") then
    day = true
  end
  if day and clock then
    return "timestamp"
  end
  return day and "date" or clock and "time" or nil
end

---The styles of a workbook: kinds[s] is what the cells of style s show (M.kind_of).
---@param text string? xl/styles.xml
---@return table styles { text, kinds, count }
function M.read(text)
  local out = { text = text, kinds = {}, count = 0 }
  if not text then
    return out
  end
  local codes = {}
  local _, _, _, formats = X.element(text, "numFmts")
  for _, _, tag in X.elements(formats or "", "numFmt") do
    codes[tonumber(X.attr(tag, "numFmtId")) or -1] = X.attr(tag, "formatCode")
  end
  local _, _, _, cells = X.element(text, "cellXfs")
  for tag in (cells or ""):gmatch("<xf[%s/>][^>]*>?") do
    local id = tonumber(X.attr(tag, "numFmtId")) or 0
    if codes[id] then
      out.kinds[out.count] = M.kind_of(codes[id])
    else
      out.kinds[out.count] = BUILTIN[id]
    end
    out.count = out.count + 1
  end
  return out
end

-- The first and last places of the content of an element, its count set to n.
local function counted(text, name, n)
  local s, _, tag, inner, at = X.element(text, name)
  assert(s, name)
  local new = X.set_attr(tag, "count", n)
  text = text:sub(1, s - 1) .. new .. text:sub(at)
  at = at + #new - #tag
  return text, at, at + #inner - 1
end

---The number format of a style, of those M.with gives: nil for General and for Excel's others.
---@param styles table
---@param s integer
---@return string?
function M.code(styles, s)
  local _, _, _, cells = X.element(styles.text, "cellXfs")
  local n = 0
  for _, _, tag in X.elements(cells or "", "xf") do
    if n == s then
      local id = X.attr(tag, "numFmtId")
      local _, _, _, formats = X.element(styles.text, "numFmts")
      for _, _, f in X.elements(formats or "", "numFmt") do
        if X.attr(f, "numFmtId") == id then
          return X.attr(f, "formatCode")
        end
      end
      return ({ ["1"] = "0", ["2"] = "0.00", ["49"] = "@" })[id]
    end
    n = n + 1
  end
  return nil
end

---The style that is another one with a number format (nil: General): one there is already, or a
---new one, added at the end, so that no other's number changes. styles.changed is set then.
---@param styles table M.read's, with a text
---@param s integer the other's number
---@param code string?
---@return integer
function M.with(styles, s, code)
  styles.made = styles.made or {}
  local key = s .. " " .. (code or "")
  if styles.made[key] then
    return styles.made[key]
  end
  local text = styles.text
  local id = 0 ---@type integer?
  if code then
    local _, _, _, formats = X.element(text, "numFmts")
    local top = 163
    id = nil
    for _, _, tag in X.elements(formats or "", "numFmt") do
      local n = tonumber(X.attr(tag, "numFmtId")) or 0
      top = math.max(top, n)
      if X.attr(tag, "formatCode") == code then
        id = n
      end
    end
    if code == "0.00" or code == "@" or code == "0" then
      id = ({ ["0"] = 1, ["0.00"] = 2, ["@"] = 49 })[code]
    end
    if not id then
      id = top + 1
      local tag = ('<numFmt numFmtId="%d" formatCode="%s"/>'):format(id, X.escape_attr(code))
      if formats and formats ~= "" then
        local _, n = formats:gsub("<numFmt[%s/>]", "")
        local to
        text, _, to = counted(text, "numFmts", n + 1)
        text = text:sub(1, to) .. tag .. text:sub(to + 1)
      else
        text = text:gsub("<numFmts[^>]*/>", ""):gsub("<numFmts[^>]*></numFmts>", "")
        text = text:gsub("(<styleSheet[^>]*>)", function(root)
          return root .. '<numFmts count="1">' .. tag .. "</numFmts>"
        end, 1)
      end
    end
  end
  -- The other's <xf>, with what is in it (alignment, protection).
  local _, _, _, cells = X.element(text, "cellXfs")
  local at, n, xf = 1, 0, nil
  while true do
    local from, _, tag, inner = X.element(cells, "xf", at)
    if not from then
      break
    end
    local whole = inner == "" and tag:sub(-2) == "/>" and tag or tag .. inner .. "</xf>"
    if n == s then
      xf = whole
      break
    end
    at, n = from + #whole, n + 1
  end
  xf = xf or '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>'
  local tag = xf:match("^<xf[^>]*>")
  local new = X.set_attr(X.set_attr(tag, "numFmtId", id), "applyNumberFormat", id ~= 0 and 1 or nil)
  xf = new .. xf:sub(#tag + 1)
  local to
  text, _, to = counted(text, "cellXfs", styles.count + 1)
  styles.text = text:sub(1, to) .. xf .. text:sub(to + 1)
  styles.kinds[styles.count] = code and M.kind_of(code) or nil
  styles.made[key], styles.count, styles.changed = styles.count, styles.count + 1, true
  return styles.count - 1
end

return M
