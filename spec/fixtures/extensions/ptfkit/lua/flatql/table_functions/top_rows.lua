-- top_rows(t, n): the first n rows of each partition, no column of its own (doc/extensions.md's).
return {
  columns = {},
  params = { { name = "t", table = true, pass_through = true, empty = "prune" }, "n" },
  rows = function(_, args)
    local out = {}
    for i = 1, math.min(args[2], #args[1].rows) do
      out[i] = { t = args[1].rows[i] }
    end
    return out
  end,
}
