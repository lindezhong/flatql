-- words(text): a row for each word of a text, with its place (1, 2, ...).
--   SELECT word FROM words('call the plumber') WHERE pos > 1
return {
  columns = { "word", "pos" },
  params = { "text" }, -- a hidden column: words(x) is words WHERE text = x
  rows = function(ctx, args)
    local s = args[1]
    if s == nil or s == ctx.types.NULL then
      return {}
    end
    local out = {}
    for w in ctx.types.totext(s):gmatch("[%w']+") do
      out[#out + 1] = { w, #out + 1 }
    end
    return out
  end,
}
