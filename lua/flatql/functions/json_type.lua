-- json_type(J [, PATH]) (jsonTypeFunc): 'null', 'true', 'false', 'integer', 'real',
-- 'text', 'array' or 'object' (at PATH); NULL when PATH is not there.
local T = require("flatql.types")
local json = require("flatql.json")

return {
  nargs = { 1, 2 },
  deterministic = true,
  fn = function(_, j, path)
    local root = json.arg(j)
    if not root then
      return T.NULL
    end
    local node = json.at(root, path)
    if not node then
      return T.NULL
    end
    return json.type_name(node)
  end,
}
