-- character_length(X), char_length(X) (the standard's <char length expression>;
-- PostgreSQL's textlen): the characters of a text, all of them (where length() stops at a
-- NUL, as SQLite's); another value's text's.
local T = require("flatql.types")
local U8 = require("flatql.utf8util")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x)
    local s = type(x) == "string" and x or T.totext(x)
    local n, i = 0, 1
    while i <= #s do
      local cut = s:find("\0", i, true)
      n = n + U8.length(s:sub(i, cut and cut - 1 or #s))
      if not cut then
        break
      end
      n, i = n + 1, cut + 1 -- the NUL itself
    end
    return n
  end,
}
