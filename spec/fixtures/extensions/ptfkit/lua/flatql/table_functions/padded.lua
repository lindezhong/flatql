-- padded(t): each row passed through, with its place, then a row that passes none, with how many.
return {
  columns = { { name = "place", type = "integer" } },
  params = { { name = "t", table = true, pass_through = true } },
  rows = function(_, args)
    local out, rows = {}, args[1].rows
    for i, r in ipairs(rows) do
      out[i] = { i, t = r }
    end
    out[#out + 1] = { -#rows }
    return out
  end,
}
