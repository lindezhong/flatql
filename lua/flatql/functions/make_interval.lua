-- make_interval([years [, months [, weeks [, days [, hours [, mins [, secs]]]]]]])
-- (PostgreSQL's timestamp.c): the fields left out are 0.
local datetime = require("flatql.datetime")

return {
  nargs = { 0, 1, 2, 3, 4, 5, 6, 7 },
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, ...)
    return datetime.make_interval(...)
  end,
}
