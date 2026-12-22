-- CURRENT_DATE (the standard's; PostgreSQL's): the statement's day as a DATE, in the
-- session's zone (UTC).
local datetime = require("flatql.datetime")

return {
  nargs = 0,
  deterministic = false,
  fn = function(ctx)
    return datetime.current(ctx.now(), "date")
  end,
}
