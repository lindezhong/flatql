-- .mode markdown: a GitHub-flavored Markdown table (the header always shown).
local function cell(s)
  return (s:gsub("|", "\\|"):gsub("\r?\n", " "))
end

return {
  always_header = true,
  header = function(names)
    local h, rule = {}, {}
    for i, n in ipairs(names) do
      h[i], rule[i] = cell(n), "---"
    end
    return "| " .. table.concat(h, " | ") .. " |\n|" .. table.concat(rule, "|") .. "|\n"
  end,
  row = function(values, opts)
    local t = {}
    for i = 1, #opts.names do
      t[i] = cell(opts.text(values[i])) -- NULL as .nullvalue says
    end
    return "| " .. table.concat(t, " | ") .. " |\n"
  end,
}
