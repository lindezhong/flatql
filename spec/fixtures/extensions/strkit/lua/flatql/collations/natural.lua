-- Natural order: digit runs compare as numbers (a2 < a10).
local function key(s)
  return (s:lower():gsub("%d+", function(d)
    return ("%020d"):format(tonumber(d))
  end))
end
return {
  compare = function(a, b)
    local ka, kb = key(a), key(b)
    return ka < kb and -1 or (ka > kb and 1 or 0)
  end,
  key = key,
}
