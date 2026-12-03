-- The table output mode (sqlite3 .mode table): a grid of ASCII lines, the column names
-- always on top. Columns are as wide as their widest value on a terminal (wide CJK
-- characters take two columns), so the rows are kept until the footer.
local U8 = require("flatql.utf8util")

local function pad(s, w)
  return s .. string.rep(" ", w - U8.width(s))
end

return {
  always_header = true,
  header = function(names, opts)
    opts.state.rows = { names }
    return ""
  end,
  row = function(values, opts)
    local t = {}
    for i = 1, #opts.names do
      t[i] = opts.text(values[i])
    end
    local rows = opts.state.rows
    rows[#rows + 1] = t
    return ""
  end,
  footer = function(opts)
    local rows = opts.state.rows
    if not rows or #rows == 1 then
      return ""
    end
    local widths = {}
    for i = 1, #opts.names do
      local w = 0
      for _, r in ipairs(rows) do
        w = math.max(w, U8.width(r[i]))
      end
      widths[i] = w
    end
    local dashes = {}
    for i, w in ipairs(widths) do
      dashes[i] = string.rep("-", w + 2)
    end
    local rule = "+" .. table.concat(dashes, "+") .. "+\n"
    local out = { rule }
    for k, r in ipairs(rows) do
      local cells = {}
      for i, w in ipairs(widths) do
        cells[i] = " " .. pad(r[i], w) .. " "
      end
      out[#out + 1] = "|" .. table.concat(cells, "|") .. "|\n"
      if k == 1 then
        out[#out + 1] = rule
      end
    end
    out[#out + 1] = rule
    return table.concat(out)
  end,
}
