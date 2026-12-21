-- lpad(X, N [, F]) (the standard's T055; PostgreSQL's varlena.c lpad): X filled to N
-- characters with F (a space without it) repeated at its left, or cut to its first N; ''
-- for N <= 0; X cut when F is ''. rpad fills at the right (pad).
local T = require("flatql.types")
local U8 = require("flatql.utf8util")

local sub = string.sub

-- The characters of s, each its UTF-8 bytes.
local function chars(s)
  local out, i = {}, 1
  while i <= #s do
    local j = U8.skip(s, i)
    out[#out + 1] = sub(s, i, j - 1)
    i = j
  end
  return out
end

local function pad(x, n, f, left)
  local s = T.totext(x) --[[@as string]]
  local len = T.intvalue(n)
  if len <= 0 then
    return ""
  end
  local cs = chars(s)
  if #cs >= len then
    return table.concat(cs, "", 1, len)
  end
  local fill = chars(f == nil and " " or T.totext(f) --[[@as string]])
  if #fill == 0 then
    return s
  end
  local out = {}
  for k = 1, len - #cs do
    out[k] = fill[(k - 1) % #fill + 1]
  end
  local p = table.concat(out)
  return left and p .. s or s .. p
end

return {
  nargs = { 2, 3 },
  deterministic = true,
  returns_null_on_null = true,
  fn = function(_, x, n, f)
    return pad(x, n, f, true)
  end,
  pad = pad,
}
