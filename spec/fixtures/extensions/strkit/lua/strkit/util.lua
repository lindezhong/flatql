-- luacheck: globals counter
-- The package's own module (require("strkit.util")).
local M = {}
function M.slug(s)
  return (s:lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", ""))
end
counter = (counter or 0) + 1 -- a global: the package's environment's, not _G's
M.loads = function()
  return counter
end
return M
