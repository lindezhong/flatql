-- The csv output mode: RFC 4180 as flatql writes CSV files (codec/csv.lua): a field in
-- double quotes when it holds a comma, a quote or a line break, or is the empty string
-- (an empty field is NULL); lines end with CRLF.
local T = require("flatql.types")

local function field(s, null)
  if null then
    return ""
  elseif s == "" or s:find('[,"\r\n]') then
    return '"' .. s:gsub('"', '""') .. '"'
  end
  return s
end

return {
  header = function(names)
    local t = {}
    for i, n in ipairs(names) do
      t[i] = field(n)
    end
    return table.concat(t, ",") .. "\r\n"
  end,
  row = function(values, opts)
    local t = {}
    for i = 1, #opts.names do
      local v = values[i]
      if v == T.NULL then
        t[i] = opts.nullvalue ~= "" and field(opts.nullvalue) or ""
      else
        t[i] = field(opts.text(v), false)
      end
    end
    return table.concat(t, ",") .. "\r\n"
  end,
}
