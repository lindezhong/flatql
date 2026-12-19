-- json_each(json [, root]): a row for each element of a JSON array or object (or the
-- value itself when it is neither), as SQLite's json.c.
local json = require("flatql.json")

return {
  columns = { "key", "value", "type", "atom", "id", "parent", "fullkey", "path" },
  params = { "json", "root" },
  rows = function(_, args)
    if args[1] == nil then
      return {} -- no json given: no rows (jsonEachBestIndex's plan 0)
    end
    return json.each(args[1], args[2], false)
  end,
}
