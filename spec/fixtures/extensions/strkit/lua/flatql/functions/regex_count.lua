-- luacheck: globals builds, no unused args
-- regex_count(text, pattern): how many times a Lua pattern matches; the pattern is
-- "compiled" (here: checked) once per statement when it is a constant.
builds = 0
return {
  nargs = 2,
  deterministic = true,
  fn = function(ctx, s, p)
    local pat = ctx.auxdata(2, function(v)
      builds = builds + 1
      return tostring(v)
    end)
    local n = 0
    for _ in tostring(s):gmatch(pat) do
      n = n + 1
    end
    return n
  end,
  builds = function()
    return builds
  end,
}
