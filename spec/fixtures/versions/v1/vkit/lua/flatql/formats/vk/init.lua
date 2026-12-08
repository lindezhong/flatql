-- key:value lines (rewrite level).
local NULL = require("flatql").NULL
return {
  level = "rewrite",
  infer = "text",
  decode = function(text)
    local rows = {}
    for line in text:gmatch("([^\n]+)") do
      local k, v = line:match("^(.-):(.*)$")
      if not k then
        error("not key:value: " .. line)
      end
      rows[#rows + 1] = { k = k, v = v }
    end
    return { columns = { "k", "v" }, rows = rows }
  end,
  encode = function(_, rows)
    local out = {}
    for _, r in ipairs(rows) do
      out[#out + 1] = (r[1] == NULL and "" or tostring(r[1]))
        .. ":"
        .. (r[2] == NULL and "" or tostring(r[2]))
        .. "\n"
    end
    return table.concat(out)
  end,
}
