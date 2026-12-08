return {
  header = function(columns)
    return "| " .. table.concat(columns, " | ") .. " |\n"
  end,
  row = function(values, opts)
    local cells = {}
    for i, v in ipairs(values) do
      cells[i] = opts.text(v)
    end
    return "| " .. table.concat(cells, " | ") .. " |\n"
  end,
}
