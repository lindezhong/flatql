-- make_date(year, month, day) (PostgreSQL's date.c): a negative year is BC.
local datetime = require("flatql.datetime")

return {
  nargs = 3,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, y, m, d)
    return datetime.make_date(y, m, d)
  end,
}
