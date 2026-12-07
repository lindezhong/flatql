-- json_array_length(J [, PATH]) (jsonArrayLengthFunc): the number of elements of the array
-- (at PATH); 0 for another value, NULL when PATH is not there.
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
    local node = json.at(root, path, "@")
    if not node then
      return T.NULL
    end
    return node.t == json.ARRAY and node.n or 0
  end,
}
