-- An index type (doc/extensions.md#index-types): trigram, an index of a text's
-- three-letter pieces (ASCII letters folded, as LIKE folds them) serving x LIKE '%abc%'.
-- Lossy: it gives the rows that have every piece of the pattern's literal runs, which the
-- core checks against the LIKE again.
local M = {
  unique = false,
  ordered = false,
  lossy = true,
  operators = { "LIKE" },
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
    if not set[row] then
      set[row] = true
      idx.n[g] = (idx.n[g] or 0) + 1
    end
  end
end

function M.build(ctx, rows)
  local idx = { by = {}, n = {}, all = {} } -- n: each piece's number of rows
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
      if set and set[row] then
        set[row] = nil
        idx.n[g] = idx.n[g] - 1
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

-- The rows in every set of the pattern's pieces: the smallest set first, then kept to
-- those of the next smallest (a piece every row has costs nothing then; in pairs()'s
-- order, which changes from one process to the next, it could cost a pass of every row).
function M.lookup(_, idx, op, pattern)
  assert(op == "LIKE")
  local sets = {}
  for g in pairs(pattern_grams(tostring(pattern))) do
    local set = idx.by[g]
    if not set or idx.n[g] == 0 then
      return {} -- a piece no row has
    end
    sets[#sets + 1] = { set = set, n = idx.n[g] }
  end
  if #sets == 0 then
    local out = {}
    for row in pairs(idx.all) do
      out[#out + 1] = row
    end
    return out
  end
  table.sort(sets, function(a, b)
    return a.n < b.n
  end)
  local out = {}
  for row in pairs(sets[1].set) do
    out[#out + 1] = row
  end
  for i = 2, #sets do
    if #out == 0 then
      break
    end
    local set, kept = sets[i].set, {}
    for _, row in ipairs(out) do
      if set[row] then
        kept[#kept + 1] = row
      end
    end
    out = kept
  end
  return out
end

-- No piece in the pattern ('%ab%'): every row, as a scan.
function M.cost(_, _, _, pattern, nrows)
  return next(pattern_grams(tostring(pattern))) and 1 or nrows
end

return M
