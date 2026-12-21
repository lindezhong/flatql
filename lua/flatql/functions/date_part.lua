-- date_part(field, x) (PostgreSQL's timestamp_part, interval_part, time_part): a field of
-- a date/time value as a REAL (float8); text is read as a timestamptz. EXTRACT(field FROM
-- x) is the same giving an exact number (stdfunctions.lua).
local datetime = require("flatql.datetime")
local T = require("flatql.types")

return {
  nargs = 2,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, field, x)
    return datetime.part(T.totext(field), x, false)
  end,
}
