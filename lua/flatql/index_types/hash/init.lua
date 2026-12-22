-- The hash index type (design 14.4, 16.13): whole keys only. A UNIQUE one is the core's
-- map alone (key -> the row, kept for the constraint: ctx.map); another keeps buckets,
-- key -> its rows. A key with a NULL is in neither (ctx.key gives nil), but in the map of a
-- NULLS NOT DISTINCT one, where no lookup asks for it.
local M = {
  unique = true,
  ordered = false,
  operators = { "=" },
}

function M.build(ctx, rows)
  if ctx.unique then
    return nil -- the core's map serves
  end
  local key, buckets = ctx.key, {}
  for _, row in ipairs(rows) do
    local k = key(row)
    if k ~= nil then
      local b = buckets[k]
      if b then
        b[#b + 1] = row
      else
        buckets[k] = { row }
      end
    end
  end
  return buckets
end

function M.insert(ctx, buckets, row)
  if not buckets then
    return
  end
  local k = ctx.key(row)
  if k ~= nil then
    local b = buckets[k]
    if b then
      b[#b + 1] = row
    else
      buckets[k] = { row }
    end
  end
end

function M.delete(ctx, buckets, row)
  if not buckets then
    return
  end
  local k = ctx.key(row)
  local b = k ~= nil and buckets[k]
  if b then
    for i = #b, 1, -1 do
      if b[i] == row then
        table.remove(b, i)
        break
      end
    end
    if #b == 0 then
      buckets[k] = nil
    end
  end
end

-- How many rows a key has (eq: the key's values, none NULL).
function M.count(ctx, buckets, eq)
  local k = ctx.key_of(eq)
  if not buckets then
    return ctx.map[k] and 1 or 0
  end
  local b = buckets[k]
  return b and #b or 0
end

-- op "=": value is the key's values, one per term, none NULL.
function M.lookup(ctx, buckets, _, vals)
  local k = ctx.key_of(vals)
  if not buckets then
    return { ctx.map[k] }
  end
  local b = buckets[k]
  if not b then
    return {}
  end
  local out = {}
  for i, row in ipairs(b) do
    out[i] = row
  end
  return out
end

return M
