-- firsts(t): the first column of each row (row semantics). It writes over the rows it gets, which
-- are its own.
return {
  columns = { "k" },
  params = { { name = "t", table = true, semantics = "row" } },
  rows = function(_, args)
    local out = {}
    for i, r in ipairs(args[1].rows) do
      out[i] = { r[1] }
      r[1] = 0
    end
    return out
  end,
}
