-- unhex(X [, Y]) (func.c unhexFunc): the blob that the hex digits of X spell, pairs of digits
-- possibly separated by characters of Y; NULL when X has another character or an odd digit.
local T = require("flatql.types")
local U8 = require("flatql.utf8util")

return {
  nargs = { 1, 2 },
  deterministic = true,
  fn = function(_, x, pass)
    if x == T.NULL or pass == T.NULL then
      return T.NULL
    end
    local s = T.totext(x) --[[@as string]]
    local allowed = {}
    if pass then
      local p = T.totext(pass) --[[@as string]]
      local i = 1
      while i <= #p do
        local cp, nxt = U8.read(p, i)
        allowed[cp] = true
        i = nxt
      end
    end
    local out, i = {}, 1
    while i <= #s do
      local c = s:sub(i, i)
      if c:find("%x") then
        local d = s:sub(i + 1, i + 1)
        if not d:find("^%x$") then
          return T.NULL
        end
        out[#out + 1] = string.char(tonumber(c .. d, 16))
        i = i + 2
      else
        local cp, nxt = U8.read(s, i)
        if not allowed[cp] then
          return T.NULL
        end
        i = nxt
      end
    end
    return T.blob(table.concat(out))
  end,
}
