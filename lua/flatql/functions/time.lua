-- time(TIME, MOD, ...) (date.c:1361): the time as HH:MM:SS; now without arguments.
-- Not deterministic: "now" and "localtime" depend on the clock and the system.
local date = require("flatql.date")

return {
  nargs = -1,
  deterministic = false,
  clock = true, -- deterministic but for 'now' (ctx.not_pure): allowed in an index
  fn = function(ctx, ...)
    return date.call(ctx, date.time, ...)
  end,
}
