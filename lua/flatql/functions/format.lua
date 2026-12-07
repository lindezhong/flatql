-- format(FORMAT, ...) (func.c printfFunc, printf under another name): SQLite's printf
-- (printf.lua); NULL when FORMAT is NULL or missing.
local T = require("flatql.types")
local printf = require("flatql.printf")

return {
  nargs = -1,
  deterministic = true,
  fn = function(_, fmt, ...)
    if fmt == nil or fmt == T.NULL then
      return T.NULL
    end
    return printf.format(T.totext(fmt) --[[@as string]], { ... }, select("#", ...))
  end,
}
