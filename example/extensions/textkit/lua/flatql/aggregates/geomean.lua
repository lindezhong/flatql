-- geomean(x): the geometric mean of the positive numbers, the nth root of their product (a
-- REAL), computed as exp of the mean of their logarithms. NULL, text that is not a number
-- and numbers not above 0 are skipped; NULL when there is none.
return {
  nargs = 1,
  init = function()
    return { n = 0, logs = 0 }
  end,
  step = function(ctx, st, v)
    local kind, x = ctx.types.numeric(v)
    if kind ~= "null" and (type(v) ~= "string" or tonumber(v)) and x > 0 then
      st.n, st.logs = st.n + 1, st.logs + math.log(x)
    end
    return st
  end,
  final = function(ctx, st)
    if st.n == 0 then
      return nil -- NULL
    end
    return ctx.types.real(math.exp(st.logs / st.n))
  end,
}
