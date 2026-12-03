-- The line output mode (sqlite3 .mode line): one "name = value" line per column, names
-- right-aligned, a blank line between rows.
local U8 = require("flatql.utf8util")

return {
  row = function(values, opts)
    local w = 0
    for _, name in ipairs(opts.names) do
      w = math.max(w, U8.width(name))
    end
    local t = {}
    if opts.state.started then
      t[1] = "\n"
    end
    opts.state.started = true
    for i, name in ipairs(opts.names) do
      t[#t + 1] = string.rep(" ", w - U8.width(name))
        .. name
        .. " = "
        .. opts.text(values[i])
        .. "\n"
    end
    return table.concat(t)
  end,
}
