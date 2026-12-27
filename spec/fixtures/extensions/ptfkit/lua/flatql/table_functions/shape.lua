-- shape(t): what a function is told of its table, a row for each virtual processor.
return {
  columns = { "columns", "partition", "ordering", { name = "rows", type = "integer" } },
  params = { { name = "t", table = true } },
  rows = function(_, args)
    local t, c, o = args[1], {}, {}
    for i, x in ipairs(t.columns) do
      c[i] = x.name .. " " .. tostring(x.type)
    end
    for i, x in ipairs(t.order) do
      o[i] = x.name .. (x.desc and " desc" or "") .. (x.nulls_first and " nulls first" or "")
    end
    return {
      { table.concat(c, ", "), table.concat(t.partition, ", "), table.concat(o, ", "), #t.rows },
    }
  end,
}
