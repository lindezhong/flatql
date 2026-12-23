-- UCS_BASIC (the standard's, 9075-2 4.2.6): the order of the characters' code points, which is
-- that of their bytes in UTF-8 (as BINARY).
local T = require("flatql.types")

return {
  compare = T.strcmp,
  key = function(s)
    return s
  end,
}
