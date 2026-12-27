-- stray(t): passes a row through that is not the table's.
return {
  columns = {},
  params = { { name = "t", table = true, pass_through = true } },
  rows = function()
    return { { t = { 1, 2, 3 } } }
  end,
}
