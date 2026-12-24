-- nullif(X, Y) (func.c nullifFunc): X, or NULL when X equals Y (compared with the
-- function's collation, without affinity; text beside a date/time value is read as its type).
local T = require("flatql.types")

return {
  nargs = 2,
  deterministic = true,
  fn = function(ctx, x, y)
    if x ~= T.NULL and y ~= T.NULL then
      local a, b = T.beside(x, y)
      local unknown = (T.is_multiset(a) or T.is_row(a)) and T.unknown(a, b)
      if T.compare(a, b, ctx.collate) == 0 and not unknown then
        return T.NULL
      end
    end
    return x
  end,
}
