-- The text of version 2.0: key=value lines.
local M = {}
function M.decode(text)
  local rows = {}
  for line in text:gmatch("([^\n]+)") do
    local k, v = line:match("^(.-)=(.*)$")
    rows[#rows + 1] = { k = k, v = v }
  end
  return { columns = { "k", "v" }, rows = rows }
end
return M
