-- overlay(s, r, start [, count]), OVERLAY(s PLACING r FROM start [FOR count]) (PostgreSQL's
-- varlena.c text_overlay): s with count characters from the start-th replaced by r; count
-- is r's length unless given. Bytes when s is a blob. A start below 1 is an error.
local E = require("flatql.error")
local T = require("flatql.types")
local U8 = require("flatql.utf8util")

local sub = string.sub

-- The characters (bytes for a blob) from the i-th (from 1) to the j-th, j nil: to the end.
local function slice(s, blob, i, j)
  if blob then
    return sub(s, i, j or -1)
  end
  local n, at = #s, 1
  local k = 1
  while k < i and at <= n do
    at = U8.skip(s, at)
    k = k + 1
  end
  local bi = at
  if j == nil then
    return sub(s, bi)
  end
  while k <= j and at <= n do
    at = U8.skip(s, at)
    k = k + 1
  end
  return sub(s, bi, at - 1)
end

return {
  nargs = { 3, 4 },
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, s, r, start, count)
    local blob = T.is_blob(s)
    local str = blob and s.s or T.totext(s) --[[@as string]]
    local rep = T.is_blob(r) and r.s or T.totext(r) --[[@as string]]
    local sp = T.intvalue(start)
    if sp <= 0 then
      E.raise("ERROR", "negative substring length not allowed")
    end
    local sl
    if count == nil then
      sl = blob and #rep or U8.length(rep)
    else
      sl = T.intvalue(count)
    end
    local rest = sp + sl
    local out = slice(str, blob, 1, sp - 1) .. rep .. slice(str, blob, rest < 1 and 1 or rest)
    return blob and T.blob(out) or out
  end,
}
