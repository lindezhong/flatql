-- 1.0 to 1.5: '=' from ':', values marked "~".
return {
  decode_old = function(text, ctx)
    return ctx.require("colon").decode(text)
  end,
  row = function(row)
    row.v = row.v .. "~"
    return row
  end,
}
