-- quote(X) (func.c quoteFunc): X as an SQL literal: 'it''s', X'00FF', 1.5 (the fewest
-- digits that give the REAL back), NULL; TRUE / FALSE for booleans (printf.lua M.quote).
local quote = require("flatql.printf").quote

return {
  nargs = 1,
  deterministic = true,
  fn = function(_, x)
    return quote(x, false)
  end,
}
