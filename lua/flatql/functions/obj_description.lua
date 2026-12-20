-- obj_description(name [, catalog]) (PostgreSQL's, which takes an oid): the comment
-- COMMENT ON gave the object of that name, NULL when there is none. catalog is
-- PostgreSQL's name of the object's system catalog: pg_class (the default: a table, a
-- view, a foreign table, an index), pg_trigger, pg_foreign_server or
-- pg_foreign_data_wrapper (comment.lua).
local T = require("flatql.types")

return {
  nargs = { 1, 2 },
  deterministic = false,
  connection = true,
  fn = function(ctx, name, cat)
    local c = ctx.connection
    if not c or name == T.NULL or cat == T.NULL then
      return T.NULL
    end
    local text = c.comment("object", T.totext(name), cat and T.totext(cat))
    return text or T.NULL
  end,
}
