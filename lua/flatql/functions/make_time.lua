-- make_time(hour, min, sec) (PostgreSQL's date.c): sec may have a fraction.
local datetime = require("flatql.datetime")

return {
  nargs = 3,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, h, mi, sec)
    return datetime.make_time(h, mi, sec)
  end,
}
