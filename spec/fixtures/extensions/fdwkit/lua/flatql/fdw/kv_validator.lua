-- A validator: a server takes `dir`, nothing else takes anything.
return {
  validate = function(options, context, ctx)
    local valid = context == "server" and { "dir" } or {}
    for _, o in ipairs(options) do
      if not (context == "server" and o[1] == "dir") then
        ctx.invalid(o[1], valid)
      end
    end
  end,
}
