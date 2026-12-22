-- coalesce(X, Y, ...) (func.c, expr.c TK_FUNCTION INLINEFUNC_coalesce): the first argument
-- that is not NULL, NULL if there is none; two arguments at least. In a statement those after
-- it are not computed (lazy: the arguments as functions of the row), so an error of one is not
-- raised.
local NULL = require("flatql.types").NULL

return {
  nargs = -1,
  min_nargs = 2,
  deterministic = true,
  lazy = function(fs, n, row)
    for i = 1, n do
      local v = fs[i](row)
      if v ~= NULL then
        return v
      end
    end
    return NULL
  end,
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
