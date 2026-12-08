return {
  nargs = 1,
  init = function()
    return { best = nil }
  end,
  step = function(_, state, s)
    if type(s) == "string" and (state.best == nil or #s > #state.best) then
      return { best = s }
    end
    return state
  end,
  final = function(_, state)
    return state.best
  end,
}
