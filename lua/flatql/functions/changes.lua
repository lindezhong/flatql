-- changes() (func.c changes, sqlite3_changes64): the rows the last INSERT, UPDATE or DELETE
-- that ended changed, not its triggers' or foreign keys' (executor.lua counted); in a
-- trigger, its own statements'.
return {
  nargs = 0,
  deterministic = false,
  connection = true,
  fn = function(ctx)
    local c = ctx.connection
    return c and c.changes() or 0
  end,
}
