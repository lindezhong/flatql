-- NOCASE: ASCII letters compared without case, other bytes as they are (main.c
-- nocaseCollatingFunc, sqlite3StrNICmp).
local T = require("flatql.types")
local U8 = require("flatql.utf8util")

local lower = U8.lower

return {
  compare = function(a, b)
    return T.strcmp(lower(a), lower(b))
  end,
  key = lower,
}
