-- top_n(t, n): the first column of the first n rows of each partition, as an iterator.
return {
  columns = { "v" },
  params = { { name = "t", table = true }, "n" },
  rows = function(_, args)
    local i = 0
    return function()
      i = i + 1
      local r = args[1].rows[i]
      return i <= args[2] and r and { r[1] } or nil
    end
  end,
}
