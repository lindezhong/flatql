-- lines_fdw's validator: a foreign table takes `rows` and `delimiter` (one character);
-- the wrapper, servers, user mappings and columns take nothing.
return {
  validate = function(options, context, ctx)
    local valid = context == "foreign table" and { "rows", "delimiter" } or {}
    for _, o in ipairs(options) do
      local name, value = o[1], o[2]
      if context ~= "foreign table" or (name ~= "rows" and name ~= "delimiter") then
        ctx.invalid(name, valid)
      elseif name == "delimiter" and #value ~= 1 then
        error("delimiter must be a single character")
      end
    end
  end,
}
