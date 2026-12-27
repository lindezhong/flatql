-- numbered(t, first): each row's number in its partition and the row's columns as text.
return {
  columns = function(_, args)
    local out = { { name = "n", type = "integer" } }
    for _, c in ipairs(args[1].columns) do
      out[#out + 1] = { name = c.name .. "_text", type = "text" }
    end
    return out
  end,
  params = { { name = "t", table = true }, { name = "first", default = 1 } },
  rows = function(ctx, args)
    local out = {}
    for i, r in ipairs(args[1].rows) do
      out[i] = { args[2] + i - 1 }
      for k = 1, #args[1].columns do
        out[i][k + 1] = r[k] == ctx.types.NULL and r[k] or ctx.types.totext(r[k])
      end
    end
    return out
  end,
}
