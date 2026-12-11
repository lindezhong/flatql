-- date(TIME, MOD, ...) (date.c:1403): the date as YYYY-MM-DD; now without arguments.
-- Not deterministic: "now" and "localtime" depend on the clock and the system.
local date = require("flatql.date")

return {
  nargs = -1,
  deterministic = false,
  clock = true, -- deterministic but for 'now' (ctx.not_pure): allowed in an index
  fn = function(ctx, ...)
    return date.call(ctx, date.date, ...)
  end,
}
