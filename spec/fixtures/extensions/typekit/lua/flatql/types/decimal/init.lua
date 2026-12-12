-- decimal(p, s): a decimal number of p digits, s of them after the point, as TEXT with
-- exactly s decimals ('12.50' for decimal(5, 2)); more decimals are refused, not rounded.
---@return string? sign, string int, string frac
local function split(t)
  local sign, int, frac = t:match("^([+-]?)(%d*)%.?(%d*)$")
  if not sign or (int == "" and frac == "") then
    return nil, "", ""
  end
  return sign == "-" and "-" or "", int, frac
end

local function compare(x, y)
  local sx, ix, fx = split(x)
  local sy, iy, fy = split(y)
  if sx ~= sy then
    return sx == "-" and -1 or 1
  end
  local function abs_cmp()
    ix, iy = ix:gsub("^0+", ""), iy:gsub("^0+", "")
    if #ix ~= #iy then
      return #ix < #iy and -1 or 1
    end
    local n = math.max(#fx, #fy)
    local a, b = ix .. fx .. ("0"):rep(n - #fx), iy .. fy .. ("0"):rep(n - #fy)
    return a < b and -1 or (a > b and 1 or 0)
  end
  local c = abs_cmp()
  return sx == "-" and -c or c
end

return {
  storage = "TEXT",
  params = function(args)
    local p, s = args[1], args[2] or 0
    if type(p) ~= "number" or type(s) ~= "number" or s < 0 or p < 1 or s > p then
      error("decimal(p, s) needs 0 <= s <= p, 1 <= p")
    end
    return { p = p, s = s }
  end,
  input = function(v, params)
    local t = type(v) == "string" and v or tostring(v)
    local sign, int, frac = split(t)
    if not sign then
      error("not a decimal: " .. t)
    end
    frac = frac:gsub("0+$", "")
    if #frac > params.s then
      error(("%s has more than %d decimals"):format(t, params.s))
    end
    int = int:gsub("^0+", "")
    if #int > params.p - params.s then
      error(("%s has more than %d digits before the point"):format(t, params.p - params.s))
    end
    frac = frac .. ("0"):rep(params.s - #frac)
    int = int == "" and "0" or int
    if (int .. frac):match("^0*$") then
      sign = ""
    end
    return sign .. int .. (params.s > 0 and ("." .. frac) or "")
  end,
  compare = compare,
  key = function(s)
    return s -- canonical for its column; across scales 1.5 and 1.50 differ (a key per text)
  end,
}
