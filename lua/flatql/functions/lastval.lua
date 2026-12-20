-- lastval() (PostgreSQL's): the value nextval last gave this session, of any sequence
-- (sequence.lua).
return {
  nargs = 0,
  deterministic = false,
  connection = true,
  fn = function(ctx)
    return ctx.connection.sequence("lastval")
  end,
}
