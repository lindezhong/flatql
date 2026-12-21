-- LOCALTIMESTAMP [(p)] (the standard's; PostgreSQL's): the statement's date and time as a
-- TIMESTAMP, in the session's zone (UTC), rounded to p fractional digits when p is given.
local datetime = require("flatql.datetime")
local T = require("flatql.types")

return {
  nargs = { 0, 1 },
  deterministic = false,
  fn = function(ctx, p)
    if p == T.NULL then
      return T.NULL
    end
    return datetime.local_now(ctx.now(), "timestamp", p and T.intvalue(p))
  end,
}
