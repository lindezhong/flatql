local util = require("strkit.util")
return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, s)
    return util.slug(tostring(s))
  end,
}
