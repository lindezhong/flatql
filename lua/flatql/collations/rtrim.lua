-- RTRIM: as BINARY, ignoring trailing spaces (main.c rtrimCollFunc).
local T = require("flatql.types")

local function strip(s)
  return (s:gsub(" +$", ""))
end

return {
  compare = function(a, b)
    return T.strcmp(strip(a), strip(b))
  end,
  key = strip,
}
