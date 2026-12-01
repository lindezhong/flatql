-- nullif(X, Y) (func.c nullifFunc): X, or NULL when X equals Y (compared with the
-- function's collation, without affinity).
local T = require("flatql.types")

return {
  nargs = 2,
  deterministic = true,
  fn = function(ctx, x, y)
    if x ~= T.NULL and y ~= T.NULL and T.compare(x, y, ctx.collate) == 0 then
      return T.NULL
    end
    return x
  end,
}
