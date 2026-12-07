-- json_pretty(J [, INDENT]) (jsonPrettyFunc): J indented, one element a line, by INDENT
-- (four spaces by default).
local T = require("flatql.types")
local json = require("flatql.json")

return {
  nargs = { 1, 2 },
  deterministic = true,
  fn = function(_, j, indent)
    local root = json.arg(j)
    if not root then
      return T.NULL
    end
    local ind = "    "
    if indent ~= nil and indent ~= T.NULL then
      ind = T.totext(indent) --[[@as string]]
    end
    return json.pretty(root, ind)
  end,
}
