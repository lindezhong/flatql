-- split(t, fields, sep): the first column of each row cut at sep into the columns of a descriptor
-- (as the CSVreader of the paper on SQL:2016); an empty field is NULL. It refuses a null
-- descriptor.
return {
  columns = function(ctx, args)
    if args[2] == ctx.types.NULL then
      error("fields is needed")
    end
    return args[2]
  end,
  params = {
    { name = "t", table = true, semantics = "row" },
    { name = "fields", descriptor = true, default = { { name = "line", type = "text" } } },
    { name = "sep", default = "," },
  },
  rows = function(ctx, args)
    local out, sep = {}, args[3]
    for i, r in ipairs(args[1].rows) do
      local row, text = {}, ctx.types.totext(r[1]) .. sep
      for k = 1, #args[2] do
        local at = text:find(sep, 1, true)
        row[k] = at and at > 1 and text:sub(1, at - 1) or nil
        text = at and text:sub(at + #sep) or ""
      end
      out[i] = row
    end
    return out
  end,
}
