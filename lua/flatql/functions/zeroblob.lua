-- zeroblob(N) (func.c zeroblobFunc): a blob of N zero bytes (none when N < 0).
local T = require("flatql.types")
local E = require("flatql.error")

return {
  nargs = 1,
  deterministic = true,
  fn = function(_, n)
    n = T.intvalue(n)
    if n < 0 then
      n = 0
    end
    if n > 1000000000 then
      E.raise("TOOBIG", "string or blob too big")
    end
    return T.blob(string.rep("\0", n))
  end,
}
