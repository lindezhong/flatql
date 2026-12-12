-- count(X), count(*) and count() (func.c countStep): the rows, or the rows where X is not
-- NULL.
local NULL = require("flatql.types").NULL

return {
  nargs = { 0, 1 },
  init = function()
    return 0
  end,
  step = function(_, n, ...)
    if select("#", ...) == 0 or ... ~= NULL then
      return n + 1
    end
    return n
  end,
  inverse = function(_, n, ...) -- func.c countInverse
    if select("#", ...) == 0 or ... ~= NULL then
      return n - 1
    end
    return n
  end,
  final = function(_, n)
    return n
  end,
}
