-- string_agg(X, Y) (func.c): group_concat with the separator required.
local g = require("flatql.aggregates.group_concat")

return { nargs = 2, init = g.init, step = g.step, inverse = g.inverse, final = g.final }
