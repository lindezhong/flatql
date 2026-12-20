-- currval(sequence) (PostgreSQL's): the value nextval last gave this session of the
-- sequence; an error before it did (sequence.lua).
local T = require("flatql.types")

return {
  nargs = 1,
  deterministic = false,
  connection = true,
  returns_null_on_null = true,
  fn = function(ctx, name)
    return ctx.connection.sequence("currval", T.totext(name))
  end,
}
