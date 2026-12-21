-- justify_hours(i) (PostgreSQL's interval_justify_hours): 24 hours a day.
local datetime = require("flatql.datetime")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, i)
    return datetime.justify("hours", i)
  end,
}
