-- nextval(sequence) (PostgreSQL's sequence.c nextval): the sequence's next value, by its
-- name ('s', 'db.s'); committed at once, and not taken back by ROLLBACK (sequence.lua).
local T = require("flatql.types")

return {
  nargs = 1,
  deterministic = false,
  connection = true,
  returns_null_on_null = true,
  fn = function(ctx, name)
    return (ctx.connection.sequence("nextval", T.totext(name)))
  end,
}
