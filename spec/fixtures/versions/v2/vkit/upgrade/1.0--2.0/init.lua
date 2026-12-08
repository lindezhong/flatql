-- 1.0 to 2.0: the separator becomes '=' (decode_old reads ':'); values upper-cased; the
-- key "drop" goes; the key "boom" fails the upgrade.
return {
  decode_old = function(text, ctx)
    return ctx.require("colon").decode(text)
  end,
  row = function(row)
    if row.k == "drop" then
      return nil
    elseif row.k == "boom" then
      error("cannot upgrade boom")
    end
    if type(row.v) == "string" then
      row.v = row.v:upper()
    end
    return row
  end,
}
