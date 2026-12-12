-- semver: MAJOR.MINOR.PATCH as TEXT, ordered by its numbers ('1.2.10' after '1.2.9'); a
-- leading v and leading zeros are dropped; shown with its v (to_text).
local function parts(s)
  local a, b, c = s:match("^(%d+)%.(%d+)%.(%d+)$")
  return tonumber(a), tonumber(b), tonumber(c)
end

return {
  storage = "TEXT",
  input = function(v)
    if type(v) ~= "string" then
      error("not a version: " .. tostring(v))
    end
    local a, b, c = parts((v:gsub("^v", "")))
    if not a then
      error("not a version: " .. v)
    end
    return ("%d.%d.%d"):format(a, b, c)
  end,
  compare = function(x, y)
    local a1, b1, c1 = parts(x)
    local a2, b2, c2 = parts(y)
    if not (a1 and a2) then
      return x < y and -1 or (x > y and 1 or 0)
    end
    if a1 ~= a2 then
      return a1 < a2 and -1 or 1
    elseif b1 ~= b2 then
      return b1 < b2 and -1 or 1
    elseif c1 ~= c2 then
      return c1 < c2 and -1 or 1
    end
    return 0
  end,
  key = function(s)
    return s -- canonical: one text per version
  end,
  to_text = function(s)
    return "v" .. s
  end,
}
