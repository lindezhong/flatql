-- coalesce(X, Y, ...) (func.c, expr.c TK_FUNCTION INLINEFUNC_coalesce): the first argument
-- that is not NULL, NULL if there is none; two arguments at least.
local NULL = require("flatql.types").NULL

return {
  nargs = -1,
  min_nargs = 2,
  deterministic = true,
  fn = function(_, ...)
    for i = 1, select("#", ...) do
      local v = select(i, ...)
      if v ~= NULL then
        return v
      end
    end
    return NULL
  end,
}
