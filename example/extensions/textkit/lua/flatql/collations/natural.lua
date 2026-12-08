-- COLLATE natural: digit runs compare as numbers ("item 2" before "item 10"), letters
-- without regard to ASCII case. key is what GROUP BY and DISTINCT hash: equal keys
-- exactly when compare gives 0.
local key = require("textkit.text").natural_key

return {
  compare = function(a, b)
    local ka, kb = key(a), key(b)
    if ka < kb then
      return -1
    elseif ka > kb then
      return 1
    end
    return 0
  end,
  key = key,
}
