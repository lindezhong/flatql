-- "C", PostgreSQL's name for the order of bytes (as BINARY and UCS_BASIC).
local T = require("flatql.types")

return {
  name = "C",
  compare = T.strcmp,
  key = function(s)
    return s
  end,
}
