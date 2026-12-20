-- total_changes() (func.c total_changes, sqlite3_total_changes64): the rows every INSERT,
-- UPDATE and DELETE of the handle changed since it opened, triggers' and foreign keys'
-- actions included (executor.lua counted).
return {
  nargs = 0,
  deterministic = false,
  connection = true,
  fn = function(ctx)
    local c = ctx.connection
    return c and c.total_changes() or 0
  end,
}
