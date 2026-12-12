-- next_major('1.2.3') = 'v2.0.0': a semver, through its input (returns).
return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  returns = "semver",
  fn = function(_, s)
    return "v" .. (tonumber(s:match("^(%d+)")) + 1) .. ".0.0"
  end,
}
