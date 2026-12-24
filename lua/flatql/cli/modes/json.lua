-- The json output mode (sqlite3 -json): an array of one object per row, a row per line;
-- nothing for no rows. Numbers and booleans as JSON's, JSON values as they are, arrays as
-- JSON's, BLOBs in base64 (as flatql writes them to files).
local T = require("flatql.types")
local J = require("flatql.jsonvalue")
local base64 = require("flatql.storage.base64")

local function value(v) ---@return string
  local ty = T.typeof(v)
  if ty == "null" then
    return "null"
  elseif ty == "integer" or ty == "boolean" or ty == "decimal" or ty == "decfloat" then
    return T.totext(v) --[[@as string]]
  elseif ty == "real" then
    local n = v.n
    if n ~= n then
      return "null"
    elseif n == math.huge or n == -math.huge then
      return n > 0 and "1e999" or "-1e999"
    end
    return T.format_real(n)
  elseif ty == "json" then
    return v.s
  elseif ty == "blob" then
    return J.quote(base64.encode(v.s))
  elseif ty == "array" or ty == "multiset" then
    local t = {}
    for i = 1, v.n do
      t[i] = value(v[i])
    end
    return "[" .. table.concat(t, ",") .. "]"
  elseif ty == "row" then
    return require("flatql.rowvalue").text(v, value)
  elseif T.is_datetime(v) then
    return J.quote(require("flatql.datetime").xsd(v)) -- as PostgreSQL's to_json
  end
  return J.quote(v)
end

return {
  row = function(values, opts)
    local t = {}
    for i, name in ipairs(opts.names) do
      t[i] = J.quote(name) .. ":" .. value(values[i])
    end
    local first = not opts.state.started
    opts.state.started = true
    return (first and "[" or ",\n") .. "{" .. table.concat(t, ",") .. "}"
  end,
  footer = function(opts)
    return opts.state.started and "]\n" or ""
  end,
}
