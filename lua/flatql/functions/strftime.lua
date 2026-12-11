-- strftime(FORMAT, TIME, MOD, ...) (date.c:1528): the date as FORMAT says (%Y %m %d %H %M
-- %S %f %s %j %J %w %u %U %V %W %G %g %F %T %R %e %k %I %l %p %P %%); NULL for another
-- conversion. Now without a time.
local T = require("flatql.types")
local date = require("flatql.date")

return {
  nargs = -1,
  deterministic = false,
  clock = true, -- deterministic but for 'now' (ctx.not_pure): allowed in an index
  fn = function(ctx, fmt, ...)
    if fmt == nil or fmt == T.NULL then
      return T.NULL
    end
    local p = date.parse(ctx, { ... }, select("#", ...))
    if not p then
      return T.NULL
    end
    return date.strftime(T.totext(fmt) --[[@as string]], p) or T.NULL
  end,
}
