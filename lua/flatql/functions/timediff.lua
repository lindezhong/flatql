-- timediff(A, B) (date.c:1737): the time to add to B to make A, as +YYYY-MM-DD HH:MM:SS.SSS
-- (- when A is before B).
local T = require("flatql.types")
local date = require("flatql.date")

return {
  nargs = 2,
  deterministic = false,
  clock = true, -- deterministic but for 'now' (ctx.not_pure): allowed in an index
  fn = function(ctx, a, b)
    local d1 = date.parse(ctx, { a }, 1)
    local d2 = d1 and date.parse(ctx, { b }, 1)
    if not d2 then
      return T.NULL
    end
    return date.timediff(d1 --[[@as table]], d2)
  end,
}
