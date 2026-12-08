return {
  downgrade = true,
  decode_old = function(text, ctx)
    return ctx.require("equals").decode(text)
  end,
  row = function(row)
    row.v = row.v:lower()
    return row
  end,
}
