-- greatest(X, ...) (the standard's T054; PostgreSQL's MinMaxExpr): the greatest argument,
-- the NULLs left out, NULL when all are; compared with the arguments' collation. SQLite's
-- max(X, Y, ...) is NULL if any argument is.
local T = require("flatql.types")

local M = {}

---The argument kept by a comparison's sign: 1 for greatest, -1 for least.
function M.pick(sign)
  return function(ctx, ...)
    local best = T.NULL
    for i = 1, select("#", ...) do
      local v = select(i, ...)
      if v ~= T.NULL then
        local a, b = T.alike(v, best)
        if T.is_multiset(b) then
          T.no_multiset(sign > 0 and "GREATEST" or "LEAST")
        end
        if best == T.NULL or T.compare(a, b, ctx.collate) * sign > 0 then
          best = v
        end
      end
    end
    return best
  end
end

return {
  nargs = -1,
  min_nargs = 1,
  deterministic = true,
  fn = M.pick(1),
  pick = M.pick,
}
