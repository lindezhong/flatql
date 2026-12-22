-- CURRENT_TIMESTAMP [(p)] (the standard's; PostgreSQL's): the statement's date and time as a
-- TIMESTAMP WITH TIME ZONE, rounded to p fractional digits when p is given.
local datetime = require("flatql.datetime")
local T = require("flatql.types")

return {
  nargs = { 0, 1 },
  deterministic = false,
  fn = function(ctx, p)
    return datetime.current(ctx.now(), "timestamptz", p and T.intvalue(p))
  end,
}
