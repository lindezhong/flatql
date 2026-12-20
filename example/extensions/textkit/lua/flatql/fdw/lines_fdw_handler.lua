-- A foreign-data wrapper's handler (doc/extensions.md#foreign-data-wrappers): a table's
-- rows are the text of its option `rows`, one row per `;`, fields split by the option
-- `delimiter` (default `|`). Writes change the rows in memory, for the session (the
-- option keeps its text). WHERE's `=` on a TEXT column narrows the rows read (the fields are
-- text: other columns' values are converted after, by flatql).
local tables = {} -- by server and table: the rows as the session changed them

local function rows_of(ctx)
  local key = ctx.server .. "\0" .. ctx.table
  if not tables[key] then
    local opts = ctx.options.table
    local sep = opts.delimiter or "|"
    local list = {}
    for line in ((opts.rows or "") .. ";"):gmatch("(.-);") do
      if line ~= "" then
        local row, i = {}, 1
        for field in (line .. sep):gmatch("(.-)" .. sep:gsub("%p", "%%%0")) do
          row[ctx.names[i] or i] = field
          i = i + 1
        end
        list[#list + 1] = row
      end
    end
    tables[key] = list
  end
  return tables[key]
end

-- A row as the wrapper keeps it: by column name.
local function keyed(ctx, values)
  local row = {}
  for i, n in ipairs(ctx.names) do
    row[n] = values[i]
  end
  return row
end

local function find(list, row)
  for i, r in ipairs(list) do
    if r == row then
      return i
    end
  end
  error("the row is gone")
end

return {
  scan = function(ctx, quals)
    local text = {}
    for _, c in ipairs(ctx.columns) do
      text[c.name] = c.type and c.type:upper() == "TEXT"
    end
    local out = {}
    for _, row in ipairs(rows_of(ctx)) do
      local keep = true
      for _, q in ipairs(quals) do
        if q.op == "=" and text[q.column] and row[q.column] ~= q.value then
          keep = false -- a BINARY comparison of text with the value as the column compares
        end
      end
      if keep then
        out[#out + 1] = row -- read as the columns' types (a text '3' in an INTEGER: 3)
      end
    end
    return out
  end,
  insert = function(ctx, values)
    local list = rows_of(ctx)
    list[#list + 1] = keyed(ctx, values)
    return list[#list]
  end,
  update = function(ctx, old, values)
    local list = rows_of(ctx)
    local i = find(list, old)
    list[i] = keyed(ctx, values)
    return list[i]
  end,
  delete = function(ctx, old)
    local list = rows_of(ctx)
    table.remove(list, find(list, old))
  end,
  explain = function(ctx)
    return ("Lines: %d rows"):format(#rows_of(ctx))
  end,
}
