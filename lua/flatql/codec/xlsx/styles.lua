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

return M
