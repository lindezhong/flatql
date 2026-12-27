-- misnamed(t): two columns of one name.
return {
  columns = { "a", "A" },
  params = { { name = "t", table = true } },
  rows = function()
    return {}
  end,
}
