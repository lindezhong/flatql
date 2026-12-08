return {
  nargs = { 0, 1 },
  fn = function(_, why)
    error("went off: " .. tostring(why))
  end,
}
