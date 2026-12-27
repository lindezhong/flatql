-- joined(l, r): each row of l's partition with each of r's, those of l that have none too (the
-- UDJoin of the paper on SQL:2016).
return {
  columns = {},
  params = {
    { name = "l", table = true, pass_through = true, empty = "prune" },
    { name = "r", table = true, pass_through = true },
  },
  rows = function(_, args)
    local out = {}
    for _, a in ipairs(args[1].rows) do
      for _, b in ipairs(args[2].rows) do
        out[#out + 1] = { l = a, r = b }
      end
      if #args[2].rows == 0 then
        out[#out + 1] = { l = a }
      end
    end
    return out
  end,
}
