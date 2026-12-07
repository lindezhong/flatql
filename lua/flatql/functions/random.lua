-- random() (func.c randomFunc): a random integer, in flatql's range +-(2^53-1) (SQLite's:
-- 64 bits). Lua's math.random: not for secrets.
local random = math.random

return {
  nargs = 0,
  fn = function()
    local v = random(0, 67108863) * 134217728 + random(0, 134217727) -- 26 + 27 bits
    if v == 0 or random(0, 1) == 0 then
      return v
    end
    return -v
  end,
}
