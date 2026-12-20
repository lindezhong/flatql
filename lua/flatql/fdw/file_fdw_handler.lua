-- file_fdw's handler (PostgreSQL's contrib/file_fdw/file_fdw.c): a foreign table's rows are
-- a file's, read at each scan in a flatql format (the option format, else the file's
-- extension's) with that format's options. Read-only: no insert, update nor delete, so
-- writing is PostgreSQL's "cannot insert into foreign table". The file's columns are matched
-- with the table's by name (case ignored): a column the file lacks is NULL, a field the
-- table does not declare is left out. Values are converted to the columns' types by flatql
-- (med.lua read_row), as a table's file's are.
local storage = require("flatql.storage")
local lower = require("flatql.catalog").lower

local OWN = { filename = true, format = true }

-- The format a table's file is read in, and the format's options.
local function format_of(ctx)
  local o = ctx.options.table
  local name = o.format or o.filename:match("%.([%w_]+)$")
  local fmt = name and ctx.realm:format(lower(name))
  if not fmt then
    error(("file %s: no format (the option format names one)"):format(o.filename))
  end
  local options = {}
  for k, v in pairs(o) do
    if not OWN[k] then
      options[k] = v
    end
  end
  return fmt, options
end

return {
  scan = function(ctx)
    local fmt, options = format_of(ctx)
    local text, path = ctx.read_file(ctx.options.table.filename)
    local st = storage.load_fast(text, fmt, { file = path, name = ctx.table, options = options })
    local cid = {} -- a file column's place, by its name in lower case
    for i, c in ipairs(st.def.columns) do
      cid[lower(c.name)] = i
    end
    local at = {}
    for i, n in ipairs(ctx.names) do
      at[i] = cid[lower(n)]
    end
    local out = {}
    for r, row in ipairs(st.rows) do
      local x = {}
      for i in ipairs(ctx.names) do
        local k = at[i]
        local v = k and row[k] -- false is a value (BOOLEAN): not `k and row[k] or NULL`
        if v == nil then
          v = ctx.types.NULL
        end
        x[i] = v
      end
      out[r] = x
    end
    return out
  end,
  explain = function(ctx)
    return "Foreign File: " .. ctx.options.table.filename
  end,
}
