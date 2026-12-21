-- make_timestamptz(year, month, day, hour, min, sec [, zone]) (PostgreSQL's timestamp.c):
-- the fields are the local time in the zone (an offset, as AT TIME ZONE takes), else UTC.
local datetime = require("flatql.datetime")

return {
  nargs = { 6, 7 },
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, y, m, d, h, mi, sec, zone)
    return datetime.make_timestamp("timestamptz", y, m, d, h, mi, sec, zone)
  end,
}
