-- sqlite_version() (func.c versionFunc): flatql's version (flatql._VERSION), not SQLite's:
-- what a program asking it learns is which flatql it talks to.
local VERSION = require("flatql.version")

return {
  nargs = 0,
  deterministic = true,
  fn = function()
    return VERSION
  end,
}
