-- ifnull(X, Y) (func.c): coalesce with exactly two arguments.
local coalesce = require("flatql.functions.coalesce")

return { nargs = 2, deterministic = true, lazy = coalesce.lazy, fn = coalesce.fn }
