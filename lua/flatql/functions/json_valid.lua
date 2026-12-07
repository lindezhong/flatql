-- json_valid(X [, FLAGS]) (jsonValidFunc): 1 when X is JSON: RFC 8259 JSON (FLAGS 1, the
-- default) or JSON5 (2); 0 otherwise. FLAGS 4 and 8 are JSONB blobs, which flatql does
-- not have: never valid.
local E = require("flatql.error")
local T = require("flatql.types")
local json = require("flatql.json")

return {
  nargs = { 1, 2 },
  deterministic = true,
  fn = function(_, x, flags)
    local f = 1
    if flags ~= nil then
      f = T.intvalue(flags)
      if f < 1 or f > 15 then
        E.raise("ERROR", "FLAGS parameter to json_valid() must be between 1 and 15")
      end
    end
    if x == T.NULL then
      return T.NULL
    end
    if f % 4 == 0 then
      return 0
    end
    local s = T.is_json(x) and x.s or T.totext(x) --[[@as string]]
    local node, nonstd = json.parse(s)
    if node and (f % 4 >= 2 or not nonstd) then
      return 1
    end
    return 0
  end,
}
