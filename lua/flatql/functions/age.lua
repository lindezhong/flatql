-- age(a [, b]) (PostgreSQL's timestamp_age): a - b in years, months, days and time; with
-- one argument, from midnight of the statement's day (in the session's zone).
local datetime = require("flatql.datetime")
local T = require("flatql.types")

return {
  nargs = { 1, 2 },
  deterministic = false,
  clock = true, -- deterministic with two arguments (ctx.not_pure): allowed in an index
  returns_null_on_null = true,
  fn = function(ctx, a, b)
    if b == nil then
      if ctx.not_pure then
        ctx.not_pure()
      end
      local today = math.floor((ctx.now() + T.east * 1000) / 86400000)
      return datetime.age(datetime.timestamp(today, 0), a)
    end
    return datetime.age(a, b)
  end,
}
