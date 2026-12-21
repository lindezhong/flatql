-- listagg(X [, SEP]) WITHIN GROUP (ORDER BY ...) (the standard's T625): string_agg, the
-- separator '' without one; the parser makes the WITHIN GROUP its ORDER BY.
local g = require("flatql.aggregates.group_concat")

return {
  nargs = { 1, 2 },
  init = g.init,
  step = function(ctx, st, x, sep)
    return g.step(ctx, st, x, sep == nil and "" or sep)
  end,
  inverse = g.inverse,
  final = g.final,
}
