-- randomblob(N) (func.c randomBlob): N random bytes, at least one. Lua's math.random: not
-- for secrets.
local T = require("flatql.types")
local E = require("flatql.error")

local random, char = math.random, string.char

return {
  nargs = 1,
  fn = function(_, n)
    n = T.intvalue(n)
    if n < 1 then
      n = 1
    end
    if n > 1000000000 then
      E.raise("TOOBIG", "string or blob too big")
    end
    local out = {}
    for i = 1, n do
      out[i] = char(random(0, 255))
    end
    return T.blob(table.concat(out))
  end,
}
