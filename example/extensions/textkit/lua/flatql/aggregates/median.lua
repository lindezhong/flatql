-- median(x): the middle value of the numbers, as it is (INTEGER or REAL); for an even
-- count the mean of the two middle ones, a REAL (as avg). NULL and text that is not a
-- number are skipped; NULL when there is none.
return {
  nargs = 1,
  init = function()
    return {}
  end,
  step = function(ctx, xs, v)
    local kind, n = ctx.types.numeric(v)
    if kind ~= "null" and (type(v) ~= "string" or tonumber(v)) then
      xs[#xs + 1] = { n = n, v = v }
    end
    return xs
  end,
  final = function(ctx, xs)
    if #xs == 0 then
      return nil -- NULL
    end
    table.sort(xs, function(a, b)
      return a.n < b.n
    end)
    local mid = math.floor(#xs / 2)
    if #xs % 2 == 1 then
      return xs[mid + 1].v
    end
    return ctx.types.real((xs[mid].n + xs[mid + 1].n) / 2)
  end,
}
