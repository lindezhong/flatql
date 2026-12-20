-- col_description(table, column) (PostgreSQL's, which takes the table's oid and the
-- column's number): the comment COMMENT ON COLUMN gave a column, NULL when there is none;
-- the column by its name, or its number from 1 (comment.lua).
local T = require("flatql.types")

return {
  nargs = 2,
  deterministic = false,
  connection = true,
  fn = function(ctx, tbl, column)
    local c = ctx.connection
    if not c or tbl == T.NULL or column == T.NULL then
      return T.NULL
    end
    local n = type(column) == "number" and column or nil -- an INTEGER
    local text = c.comment("column", T.totext(tbl), n or T.totext(column))
    return text or T.NULL
  end,
}
