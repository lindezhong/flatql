-- CURRENT_TIME (date.c, time('now')): the statement's time as HH:MM:SS, in UTC.
local date = require("flatql.date")

return {
  nargs = 0,
  deterministic = false,
  fn = function(ctx)
    return date.current(ctx, date.time)
  end,
}
