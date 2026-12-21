-- make_timestamp(year, month, day, hour, min, sec) (PostgreSQL's timestamp.c).
local datetime = require("flatql.datetime")

return {
  nargs = 6,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, y, m, d, h, mi, sec)
    return datetime.make_timestamp("timestamp", y, m, d, h, mi, sec)
  end,
}
