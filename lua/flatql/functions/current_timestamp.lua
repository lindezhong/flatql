-- CURRENT_TIMESTAMP (date.c, datetime('now')): the statement's time as YYYY-MM-DD HH:MM:SS, in UTC.
local date = require("flatql.date")

return {
  nargs = 0,
  deterministic = false,
  fn = function(ctx)
    return date.current(ctx, date.datetime)
  end,
}
