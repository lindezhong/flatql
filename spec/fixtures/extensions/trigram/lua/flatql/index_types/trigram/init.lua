-- trigram: an index of a text's three-letter pieces (ASCII letters folded, as LIKE
-- folds them) serving x LIKE '%abc%'. Lossy: it gives the rows that have every piece of
-- the pattern's literal runs, which the core checks against the LIKE again.
local M = {
  unique = false,
  ordered = false,
  lossy = true,
  operators = { "LIKE" },
  lookups = 0, -- for the specs: the lookups it answered
}

local function grams(s, out)
  s = s:lower()
  for i = 1, #s - 2 do
    out[s:sub(i, i + 2)] = true
  end
  return out
end

local function text(ctx, row)
  local v = ctx.value(row, 1)
  return type(v) == "string" and v or nil
end

local function add(ctx, idx, row)
  local s = text(ctx, row)
  if not s then
    return
  end
  for g in pairs(grams(s, {})) do
    local set = idx.by[g]
    if not set then
      set = {}
      idx.by[g] = set
    end
    set[row] = true
  end
end

function M.build(ctx, rows)
  local idx = { by = {}, all = {} }
  for _, row in ipairs(rows) do
    idx.all[row] = true
    add(ctx, idx, row)
  end
  return idx
end

function M.insert(ctx, idx, row)
  idx.all[row] = true
  add(ctx, idx, row)
end

function M.delete(ctx, idx, row)
  idx.all[row] = nil
  local s = text(ctx, row)
  if s then
    for g in pairs(grams(s, {})) do
      local set = idx.by[g]
      if set then
        set[row] = nil
      end
    end
  end
end

-- The pieces of a pattern's literal runs (between % and _).
local function pattern_grams(p)
  local out = {}
  for run in p:gmatch("[^%%_]+") do
    grams(run, out)
  end
  return out
end

function M.lookup(_, idx, op, pattern)
  assert(op == "LIKE")
  M.lookups = M.lookups + 1
  local best
  for g in pairs(pattern_grams(tostring(pattern))) do
    local set = idx.by[g] or {}
    if not best then
      best = set
    else
      local both = {}
      for row in pairs(best) do
        if set[row] then
          both[row] = true
        end
      end
      best = both
    end
  end
  local out = {}
  for row in pairs(best or idx.all) do
    out[#out + 1] = row
  end
  return out
end

-- No piece in the pattern ('%ab%'): every row, as a scan.
function M.cost(_, _, _, pattern, nrows)
  return next(pattern_grams(tostring(pattern))) and 1 or nrows
end

return M
