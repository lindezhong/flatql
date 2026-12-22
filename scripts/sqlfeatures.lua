-- lua/flatql/sqlfeatures.lua (the rows of INFORMATION_SCHEMA.SQL_FEATURES) written from
-- spec/standard/features.tsv: run by hand after the table is changed, by hand too. It only
-- reads the table; spec/standard_spec.lua fails when the module is not what this writes.
--   deps/lua/jit/bin/luajit scripts/sqlfeatures.lua
package.path = "lua/?.lua;lua/?/init.lua;./?.lua;" .. package.path
local M = {}

M.PATH = "lua/flatql/sqlfeatures.lua"

local HEAD = [[
-- The SQL standard's features and flatql's status of each, for
-- INFORMATION_SCHEMA.SQL_FEATURES (infoschema.lua): { id, name, status, note? }. Written by
-- scripts/sqlfeatures.lua from spec/standard/features.tsv: change that, not this.
local M = {
]]

-- A string as StyLua leaves it: in double quotes, unless single ones save escapes.
local function quote(s)
  s = s:gsub("\\", "\\\\")
  if s:find('"', 1, true) and not s:find("'", 1, true) then
    return "'" .. s .. "'"
  end
  return '"' .. s:gsub('"', '\\"') .. '"'
end

---The module's text for a list of features (spec.standardtest features).
---@param list table[]
---@return string
function M.text(list)
  local out = {}
  for _, e in ipairs(list) do
    local cells = { quote(e.id), quote(e.name), quote(e.status) }
    if e.note ~= "" then
      cells[4] = quote(e.note)
    end
    local line = "  { " .. table.concat(cells, ", ") .. " },"
    if #line > 100 then
      line = "  {\n    " .. table.concat(cells, ",\n    ") .. ",\n  },"
    end
    out[#out + 1] = line
  end
  return HEAD .. table.concat(out, "\n") .. "\n}\n\nreturn M\n"
end

if arg and arg[0] and arg[0]:find("sqlfeatures.lua", 1, true) then
  local list = require("spec.standardtest").features(require("spec.standardcheck").FEATURES)
  local f = assert(io.open(M.PATH, "wb"))
  f:write(M.text(list))
  f:close()
  print(("%s: %d features"):format(M.PATH, #list))
end

return M
