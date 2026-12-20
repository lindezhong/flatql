-- setval(sequence, value [, is_called]) (PostgreSQL's sequence.c do_setval): the
-- sequence's value set at once, outside the transaction; the next nextval gives the one
-- after it, or it when is_called is false (sequence.lua). Returns value.
local T = require("flatql.types")

return {
  nargs = { 2, 3 },
  deterministic = false,
  connection = true,
  returns_null_on_null = true,
  fn = function(ctx, name, value, called)
    local v = T.coerce(value, "INTEGER")
    if type(v) ~= "number" then
      require("flatql.error").raise(
        "ERROR",
        'invalid input syntax for type bigint: "%s"',
        tostring(T.totext(value))
      )
    end
    local c = true
    if called ~= nil then
      c = T.truth(called) == true
    end
    return ctx.connection.sequence("setval", T.totext(name), v, c)
  end,
}
