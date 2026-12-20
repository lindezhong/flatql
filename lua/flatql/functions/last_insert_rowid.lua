-- last_insert_rowid() (func.c last_insert_rowid, sqlite3_last_insert_rowid): the INTEGER
-- PRIMARY KEY of the last row an INSERT added, or its place in a table without one (where
-- SQLite gives its hidden rowid); in a trigger, its own INSERTs' until it ends; 0 before.
return {
  nargs = 0,
  deterministic = false,
  connection = true,
  fn = function(ctx)
    local c = ctx.connection
    return c and c.last_insert_rowid() or 0
  end,
}
