-- json_tree(json [, root]): a row for a JSON value and for each element within it,
-- depth first, as SQLite's json.c.
local json = require("flatql.json")

return {
  columns = { "key", "value", "type", "atom", "id", "parent", "fullkey", "path" },
  params = { "json", "root" },
  rows = function(_, args)
    if args[1] == nil then
      return {}
    end
    return json.each(args[1], args[2], true)
  end,
}
