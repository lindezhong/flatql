-- like(X, Y [, Z]) (func.c likeFunc): Y LIKE X [ESCAPE Z], as the operator.
local T = require("flatql.types")
local E = require("flatql.error")
local U8 = require("flatql.utf8util")
local pattern = require("flatql.pattern")

return {
  nargs = { 2, 3 },
  deterministic = true,
  fn = function(_, pat, s, esc)
    local c
    if esc ~= nil then
      if esc == T.NULL then
        return T.NULL
      end
      local e = T.totext(esc) --[[@as string]]
      if U8.length(e) ~= 1 then
        E.raise("ERROR", "ESCAPE expression must be a single character")
      end
      c = U8.read(e, 1)
    end
    if pat == T.NULL or s == T.NULL then
      return T.NULL
    end
    return pattern.like(T.totext(pat) --[[@as string]], T.totext(s) --[[@as string]], c) and 1 or 0
  end,
}
