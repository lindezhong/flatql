-- justify_days(i) (PostgreSQL's interval_justify_days): 30 days a month.
local datetime = require("flatql.datetime")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, i)
    return datetime.justify("days", i)
  end,
}
