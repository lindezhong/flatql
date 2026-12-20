-- flatql_fdw's validator, with postgres_fdw's option names (contrib/postgres_fdw/option.c
-- InitPgFdwOptions): a server's path (a flatql database: a directory or a file) and
-- updatable; a foreign table's schema_name, table_name and updatable; a column's
-- column_name. User mappings have none (there is no connection to log in to).
local VALID = {
  wrapper = {},
  server = { "path", "updatable" },
  ["user mapping"] = {},
  ["foreign table"] = { "schema_name", "table_name", "updatable" },
  column = { "column_name" },
}

return {
  validate = function(options, context, ctx)
    local names = VALID[context] or {}
    for _, o in ipairs(options) do
      local known = false
      for _, n in ipairs(names) do
        known = known or n == o[1]
      end
      if not known then
        ctx.invalid(o[1], names)
      elseif o[1] == "updatable" then
        ctx.boolean(o[1], o[2])
      end
    end
  end,
}
