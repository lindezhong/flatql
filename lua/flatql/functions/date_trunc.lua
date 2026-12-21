-- date_trunc(field, x [, zone]) (PostgreSQL's timestamp_trunc, timestamptz_trunc_zone,
-- interval_trunc): x to the start of its field; a date or text as a timestamptz.
local datetime = require("flatql.datetime")
local T = require("flatql.types")

return {
  nargs = { 2, 3 },
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, field, x, zone)
    return datetime.trunc(T.totext(field), x, zone)
  end,
}
