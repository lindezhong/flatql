-- file_fdw's validator (PostgreSQL's contrib/file_fdw/file_fdw.c file_fdw_validator): a
-- foreign table's options are filename (required), format (a flatql format: by default
-- the file's extension's) and that format's own options; program is refused (flatql runs
-- no external programs). The wrapper, servers and user mappings have no options, nor do
-- columns.
local E = require("flatql.error")

-- The options a context has (file_fdw.c valid_options), the format's for a table.
local function valid(context, ctx)
  if context ~= "foreign table" then
    return {}
  end
  local out = { "filename", "program", "format" }
  local fmt = ctx.map.format or (ctx.map.filename or ""):match("%.([%w_]+)$")
  local d = fmt and ctx.realm:format(fmt)
  if ctx.map.format and not d then
    E.raise("ERROR", 'COPY format "%s" not recognized', ctx.map.format)
  end
  local names = {}
  for name in pairs(d and d.options or {}) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    out[#out + 1] = name
  end
  return out
end

return {
  validate = function(options, context, ctx)
    local names = valid(context, ctx)
    local ok = {}
    for _, n in ipairs(names) do
      ok[n] = true
    end
    for _, o in ipairs(options) do
      if not ok[o[1]] then
        ctx.invalid(o[1], names)
      elseif o[1] == "program" then
        E.raise(
          "UNSUPPORTED",
          'the "program" option of file_fdw is not supported: flatql runs no external programs'
        )
      end
    end
    if context == "foreign table" then
      local filename = ctx.map.filename
      if not filename then
        E.raise("ERROR", "either filename or program is required for file_fdw foreign tables")
      end
      local ext = filename:match("%.([%w_]+)$")
      if not ctx.map.format and not (ext and ctx.realm:format(ext:lower())) then
        E.raise("ERROR", 'the format of "%s" is not known: the option format names one', filename)
      end
    end
  end,
}
