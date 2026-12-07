-- json_patch(T, P) (jsonPatchFunc): T with the RFC 7396 merge patch P applied.
local T = require("flatql.types")
local json = require("flatql.json")

return {
  nargs = 2,
  deterministic = true,
  affinity = "json",
  fn = function(_, target, patch)
    local t = json.arg(target, true)
    if not t then
      return T.NULL
    end
    local p = json.arg(patch)
    if not p then
      return T.NULL
    end
    return T.json(json.text(json.patch(t, p)))
  end,
}
