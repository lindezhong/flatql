-- unistr_quote(X) (func.c quoteFunc with escapes): quote(X), but text with control characters
-- becomes unistr('...') with \\uXXXX escapes, and its backslashes doubled.
local quote = require("flatql.printf").quote

return {
  nargs = 1,
  deterministic = true,
  fn = function(_, x)
    return quote(x, true)
  end,
}
