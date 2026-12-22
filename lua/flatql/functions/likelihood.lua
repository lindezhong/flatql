-- likelihood(X, P) (func.c INLINEFUNC_unlikely): X itself; P, a hint to SQLite's planner, must
-- be a REAL or a decimal from 0.0 to 1.0 (resolve.c exprProbability).
local T = require("flatql.types")
local E = require("flatql.error")

return {
  nargs = 2,
  deterministic = true,
  fn = function(_, x, p)
    if not (T.is_real(p) or T.is_decimal(p)) or p.n < 0 or p.n > 1 then
      E.raise("ERROR", "second argument to likelihood() must be a constant between 0.0 and 1.0")
    end
    return x
  end,
}
