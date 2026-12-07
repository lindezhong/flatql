-- CURRENT_DATE (date.c, date('now')): the statement's time as YYYY-MM-DD, in UTC.
local date = require("flatql.date")

return {
  nargs = 0,
  deterministic = false,
  fn = function(ctx)
    return date.current(ctx, date.date)
  end,
}
