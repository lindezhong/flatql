-- json_error_position(X) (jsonErrorFunc): the character position (from 1) of the first
-- error in X as JSON5, 0 when it is JSON.
local T = require("flatql.types")
local json = require("flatql.json")

return {
  nargs = 1,
  deterministic = true,
  fn = function(_, x)
    if x == T.NULL then
      return T.NULL
    end
    return json.error_position(T.is_json(x) and x.s or T.totext(x) --[[@as string]])
  end,
}
