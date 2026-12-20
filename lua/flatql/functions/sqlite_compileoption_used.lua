-- sqlite_compileoption_used(X) (main.c sqlite3_compileoption_used): 1 when X, without a
-- leading SQLITE_ (any case), is an option of compileoptions.lua, or the start of one
-- before its `=` (case ignored); else 0. NULL gives NULL.
local T = require("flatql.types")
local OPTIONS = require("flatql.compileoptions")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x)
    local s = T.is_blob(x) and x.s or T.totext(x) --[[@as string]]
    s = s:match("^[^%z]*"):upper()
    if s:sub(1, 7) == "SQLITE_" then
      s = s:sub(8)
    end
    for _, o in ipairs(OPTIONS) do
      -- sqlite3IsIdChar: the option goes on with a letter, digit, _, $ or a byte >= 0x80.
      if o:sub(1, #s):upper() == s and not o:sub(#s + 1, #s + 1):find("^[%w_$\128-\255]") then
        return 1
      end
    end
    return 0
  end,
}
