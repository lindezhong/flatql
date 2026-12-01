-- BINARY: bytes compared as memcmp does, then lengths (main.c binCollFunc).
local T = require("flatql.types")

return {
  compare = T.strcmp,
  key = function(s)
    return s
  end,
}
