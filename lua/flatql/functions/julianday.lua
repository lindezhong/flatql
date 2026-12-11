-- julianday(TIME, MOD, ...) (date.c:1262): the julian day, a REAL.
-- Not deterministic: "now" and "localtime" depend on the clock and the system.
local date = require("flatql.date")

return {
  nargs = -1,
  deterministic = false,
  clock = true, -- deterministic but for 'now' (ctx.not_pure): allowed in an index
  fn = function(ctx, ...)
    return date.call(ctx, date.julianday, ...)
  end,
}
