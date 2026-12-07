-- unlikely(X) (func.c INLINEFUNC_unlikely): X itself, a hint to SQLite's planner.
return {
  nargs = 1,
  deterministic = true,
  fn = function(_, x)
    return x
  end,
}
