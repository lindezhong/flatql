-- sizes(a, b, c): how many rows of each table a virtual processor has.
return {
  columns = { "sizes" },
  params = {
    { name = "a", table = true },
    { name = "b", table = true },
    { name = "c", table = true, semantics = "row" },
  },
  rows = function(_, args)
    return { { #args[1].rows .. "-" .. #args[2].rows .. "-" .. #args[3].rows } }
  end,
}
