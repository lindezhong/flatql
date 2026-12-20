-- sqlite_compileoption_get(N) (main.c sqlite3_compileoption_get): the Nth option of
-- compileoptions.lua, from 0, N read as an integer (NULL as 0); NULL out of range.
local T = require("flatql.types")
local OPTIONS = require("flatql.compileoptions")

return {
  nargs = 1,
  deterministic = true,
  fn = function(_, x)
    local n = T.intvalue(x)
    return n >= 0 and OPTIONS[n + 1] or T.NULL
  end,
}
