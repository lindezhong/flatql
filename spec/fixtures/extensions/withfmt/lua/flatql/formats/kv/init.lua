-- key=value lines: a rewrite format (the file written whole at each commit).
local NULL = require("flatql").NULL
return {
  level = "rewrite",
  infer = "text",
  decode = function(text)
    local rows = {}
    for line in text:gmatch("([^\n]*)\n") do
      local k, v = line:match("^(.-)=(.*)$")
      rows[#rows + 1] = { key = k or line, value = v }
    end
    return { columns = { "key", "value" }, rows = rows }
  end,
  encode = function(columns, rows)
    local out = {}
    for _, r in ipairs(rows) do
      local cells = {}
      for i = 1, #columns do
        cells[i] = r[i] == NULL and "" or tostring(r[i])
      end
      out[#out + 1] = table.concat(cells, "=") .. "\n"
    end
    return table.concat(out)
  end,
}
