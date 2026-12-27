-- unpivot(t): a row for each column of each row (doc/extensions.md's).
return {
  columns = { { name = "field", type = "text" }, { name = "value", type = "text" } },
  params = { { name = "t", table = true } },
  rows = function(ctx, args)
    local t, out = args[1], {}
    for _, row in ipairs(t.rows) do
      for i, c in ipairs(t.columns) do
        if row[i] ~= ctx.types.NULL then
          out[#out + 1] = { c.name, ctx.types.totext(row[i]) }
        end
      end
    end
    return out
  end,
}
