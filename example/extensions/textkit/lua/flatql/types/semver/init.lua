-- A data type (doc/extensions.md#data-types): a version MAJOR.MINOR.PATCH, stored as TEXT
-- ('1.10.0', a leading v and zeros dropped), compared by its numbers: 1.9.0 < 1.10.0.
local function parts(s)
  local a, b, c = s:match("^(%d+)%.(%d+)%.(%d+)$")
  return tonumber(a), tonumber(b), tonumber(c)
end

return {
  storage = "TEXT",
  -- Each value written or read: the canonical text, or an error.
  input = function(v)
    local a, b, c = parts((tostring(v):gsub("^v", "")))
    if not a then
      error("not a version: " .. tostring(v))
    end
    return ("%d.%d.%d"):format(a, b, c)
  end,
  compare = function(x, y)
    local a1, b1, c1 = parts(x)
    local a2, b2, c2 = parts(y)
    if not (a1 and a2) then -- not one of its values (a plain TEXT compared with one)
      return x < y and -1 or (x > y and 1 or 0)
    end
    for _, d in ipairs({ a1 - a2, b1 - b2, c1 - c2 }) do
      if d ~= 0 then
        return d < 0 and -1 or 1
      end
    end
    return 0
  end,
  -- Equal values have one text: the text is the key that groups them.
  key = function(s)
    return s
  end,
  to_text = function(s)
    return "v" .. s
  end,
}
