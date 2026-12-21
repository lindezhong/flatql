-- justify_interval(i) (PostgreSQL's interval_justify_interval): both, then the fields of one sign.
local datetime = require("flatql.datetime")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, i)
    return datetime.justify("interval", i)
  end,
}
