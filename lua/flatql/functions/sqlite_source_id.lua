-- sqlite_source_id() (func.c sourceidFunc): 'flatql ' and flatql's version, where SQLite
-- gives its check-in's date and hash.
local VERSION = require("flatql.version")

return {
  nargs = 0,
  deterministic = true,
  fn = function()
    return "flatql " .. VERSION
  end,
}
