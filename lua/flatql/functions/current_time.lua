-- CURRENT_TIME [(p)] (the standard's; PostgreSQL's): the statement's time of day as a TIME
-- WITH TIME ZONE, in the session's zone, rounded to p fractional digits when p is given.
local datetime = require("flatql.datetime")
local T = require("flatql.types")

return {
  nargs = { 0, 1 },
  deterministic = false,
  fn = function(ctx, p)
    return datetime.current(ctx.now(), "timetz", p and T.intvalue(p))
  end,
}
