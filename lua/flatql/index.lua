-- A table's indexes in memory (design 14.4; ARCHITECTURE.md#indexes): one per row of
-- flatql.indexes, made when the table is first read and kept up to date by every write.
-- None is stored: .flatql/indexes.json keeps only their definitions.
--
--   PRIMARY KEY, UNIQUE, CREATE UNIQUE INDEX   map: key -> the row (a key with a NULL is
--                                              not in it: NULLs are distinct)
--   CREATE INDEX (ordered, the default)        list: every row, by its key, then by its
--                                              place in the table
--   CREATE INDEX ... USING hash                buckets: key -> the rows (not unique)
--
-- A unique ordered index has both a map (its constraint) and a list. An index never
-- changes a result: rows of one key come in the table's order, as a scan finds them, so
-- an ORDER BY read from an ordered index keeps its ties in that order, as the stable sort
-- does. For that a store with a list or buckets numbers its rows (st.ord: row -> a number
-- increasing with the place in the table), a row put between two others taking a number
-- between theirs.
--
-- A list is kept sorted lazily: a write records the row added or removed, and the next
-- read of the list applies them, a few one by one (binary search), many by a merge (each
-- row of a statement updating many rows would otherwise move the whole list).
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")

local NULL = T.NULL
local compare = T.compare

local function lower(s)
  return (s:gsub("%u", string.lower))
end

-- Row numbers -----------------------------------------------------------------------------

local WEAK = { __mode = "k" }

-- Number every row of the store by its place.
local function renumber(st)
  local ord = setmetatable({}, WEAK)
  for i, row in ipairs(st.rows) do
    ord[row] = i
  end
  st.ord, st.ord_last = ord, #st.rows
end

local flush

-- A row's number, numbering the store again when it has none (a row put without
-- placed(): the store's rows replaced).
local function number(st, row)
  local n = st.ord[row]
  if n == nil then
    flush(st)
    renumber(st)
    n = st.ord[row]
    if n == nil then
      -- Not in the table (yet): after every row.
      n = st.ord_last + 1
      st.ord[row], st.ord_last = n, n
    end
  end
  return n
end

---A row was put at pos of the store's rows (appended, or between two rows): its number.
---@param st table
---@param row table
---@param pos integer
function M.placed(st, row, pos)
  local ord = st.ord
  if not ord then
    return
  end
  local rows = st.rows
  local before = pos > 1 and ord[rows[pos - 1]] or 0
  local after = rows[pos + 1] and ord[rows[pos + 1]]
  if before == nil then
    flush(st)
    renumber(st)
    return
  end
  if after == nil then
    if rows[pos + 1] then
      flush(st)
      renumber(st)
      return
    end
    local n = before + 1
    if n > st.ord_last then
      st.ord_last = n
    end
    ord[row] = n
    return
  end
  local n = (before + after) / 2
  if n <= before or n >= after then -- no number left between them
    flush(st)
    renumber(st)
    return
  end
  ord[row] = n
end

---A row took another's place (an UPDATE): it takes its number.
---@param st table
---@param old table
---@param new table
function M.carry(st, old, new)
  local ord = st.ord
  if ord and ord[old] then
    ord[new] = ord[old]
  end
end

-- Keys ------------------------------------------------------------------------------------

---Whether a row is in an index: a partial index's holds the rows its WHERE is true of.
---@param ix table
---@param row table
---@return boolean
function M.member(ix, row)
  local where = ix.where
  return where == nil or T.truth(where(row)) == true
end

---The value of a row for an index's term n: its column's, or its expression's.
---@param ix table
---@param n integer
---@param row table
function M.value(ix, n, row)
  local get = ix.get and ix.get[n]
  if get then
    return get(row)
  end
  return row[ix.cols[n]]
end
local value = M.value

---The key of a row in an index's map, nil when a key value is NULL (NULLs are distinct
---in a UNIQUE index, nullinunique.html) or the row is not in the index.
---@param ix table
---@param row table
---@return string?
function M.key(ix, row)
  if ix.where and not M.member(ix, row) then
    return nil
  end
  local vals = {}
  if ix.get then
    for n = 1, #ix.cols do
      local v = value(ix, n, row)
      if v == NULL then
        return nil
      end
      vals[n] = v
    end
  else
    for n, cid in ipairs(ix.cols) do
      local v = row[cid]
      if v == NULL then
        return nil
      end
      vals[n] = v
    end
  end
  return T.tuple_key(vals, #ix.cols, ix.keyfns)
end

-- The order of a list: the key's values (each by its collation, DESC reversed, NULL
-- first as the smallest value), then the row's number.
local function less(ix, st)
  local cols, cmps, desc, ord, get = ix.cols, ix.cmps, ix.desc, st.ord, ix.get
  local n = #cols
  if get then
    return function(a, b)
      for i = 1, n do
        local c = compare(value(ix, i, a), value(ix, i, b), cmps[i])
        if c ~= 0 then
          if desc[i] then
            return c > 0
          end
          return c < 0
        end
      end
      return ord[a] < ord[b]
    end
  end
  return function(a, b)
    for i = 1, n do
      local cid = cols[i]
      local c = compare(a[cid], b[cid], cmps[i])
      if c ~= 0 then
        if desc[i] then
          return c > 0
        end
        return c < 0
      end
    end
    return ord[a] < ord[b]
  end
end

-- The first place in a list whose row is not before row.
local function lower_bound(list, row, lt)
  local lo, hi = 1, #list + 1
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    if lt(list[mid], row) then
      lo = mid + 1
    else
      hi = mid
    end
  end
  return lo
end

-- Building --------------------------------------------------------------------------------

local function signature(d)
  local parts = { d.name or "", tostring(d.unique), d.type or "hash", d.where_sql or "" }
  for n, cid in ipairs(d.cols) do
    parts[#parts + 1] = tostring(cid)
      .. ":"
      .. tostring(d.colls[n] or "")
      .. ":"
      .. tostring(d.desc[n])
      .. ":"
      .. tostring(d.exprs and d.exprs[n] or "")
  end
  return table.concat(parts, "\0")
end

---The indexes of a definition (def.indexes, in its order), empty. Those of old (a store's
---indexes before its definition was derived again) that are the same are kept, with what
---they hold: reused[ix] = true for those. compile(text, "expr" | "where") makes a row
---function of an index's expression or WHERE.
---@param realm table for collations
---@param def table
---@param old table[]?
---@param compile (fun(text: string, what: string): fun(row: table): any)?
---@return table[] idx
---@return table reused
function M.build(realm, def, old, compile)
  local by_sig = {}
  for _, ix in ipairs(old or {}) do
    by_sig[ix.sig] = ix
  end
  local idx, reused = {}, {}
  for i, d in ipairs(def.indexes) do
    local sig = signature(d)
    local ix = by_sig[sig]
    if ix then
      by_sig[sig] = nil
      reused[ix] = true
    else
      local keyfns, cmps, labels, get = {}, {}, {}, nil
      for n, cid in ipairs(d.cols) do
        local coll = d.colls[n]
        if coll and lower(coll) ~= "binary" then
          local c = realm:collation(coll)
          keyfns[n], cmps[n] = c.key, c.compare
        end
        if cid then
          labels[n] = def.name .. "." .. def.columns[cid].name
        else
          get = get or {}
          get[n] = assert(compile)(d.exprs[n], "expr")
        end
      end
      local unique = d.unique ~= false
      local kind = d.type == "ordered" and "ordered" or "hash"
      ix = {
        name = d.name,
        origin = d.origin,
        unique = unique,
        kind = kind,
        cols = d.cols,
        desc = d.desc,
        colls = d.colls,
        exprs = d.exprs,
        where_sql = d.where_sql,
        keyfns = keyfns,
        cmps = cmps,
        -- An index with an expression is named (insert.c sqlite3UniqueConstraint).
        label = get and ("index '" .. d.name .. "'") or table.concat(labels, ", "),
        sig = sig,
        get = get,
        where = d.where_sql and assert(compile)(d.where_sql, "where") or nil,
        map = unique and {} or nil,
        list = kind == "ordered" and {} or nil,
        buckets = kind == "hash" and not unique and {} or nil,
      }
    end
    ix.on_conflict = d.on_conflict -- a policy, not a structure: kept or not, it is this
    idx[i] = ix
  end
  return idx, reused
end

-- Whether a store has an index needing row numbers.
local function numbered(st)
  for _, ix in ipairs(st.idx) do
    if ix.list or ix.buckets then
      return true
    end
  end
  return false
end

-- Writing ---------------------------------------------------------------------------------

-- Into the list and the buckets of an index (not its map).
local function put(st, ix, row)
  if ix.where and not M.member(ix, row) then
    return
  end
  if ix.list then
    number(st, row)
    local dels = ix.dels
    if dels and dels[row] then
      dels[row] = nil -- still in the list
      ix.ndels = ix.ndels - 1
    else
      ix.adds = ix.adds or {}
      ix.adds[row] = true
      ix.nadds = (ix.nadds or 0) + 1
    end
  end
  local buckets = ix.buckets
  if buckets then
    local k = M.key(ix, row)
    if k ~= nil then
      number(st, row)
      local b = buckets[k]
      if b then
        b[#b + 1] = row
      else
        buckets[k] = { row }
      end
    end
  end
end

local function take(ix, row)
  if ix.where and not M.member(ix, row) then
    return
  end
  if ix.list then
    local adds = ix.adds
    if adds and adds[row] then
      adds[row] = nil
      ix.nadds = ix.nadds - 1
    else
      ix.dels = ix.dels or {}
      ix.dels[row] = true
      ix.ndels = (ix.ndels or 0) + 1
    end
  end
  local buckets = ix.buckets
  if buckets then
    local k = M.key(ix, row)
    local b = k ~= nil and buckets[k]
    if k ~= nil and b then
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
end

---Check that a row fits every UNIQUE index of a store (raises CONSTRAINT), then add it to
---every index. A row of an UPDATE takes the old row's number first (carry).
---@param st table
---@param row table
function M.add(st, row)
  local keys = {}
  for i, ix in ipairs(st.idx) do
    if ix.map then
      local k = M.key(ix, row)
      if k ~= nil and ix.map[k] ~= nil then
        E.raise("CONSTRAINT", "UNIQUE constraint failed: %s", ix.label)
      end
      keys[i] = k
    end
  end
  for i, ix in ipairs(st.idx) do
    if keys[i] ~= nil then
      ix.map[keys[i]] = row
    end
    if ix.list or ix.buckets then
      put(st, ix, row)
    end
  end
end

---Add a row to the lists and buckets of a store's indexes, its maps having it (an
---INSERT's: admit found its keys).
---@param st table
---@param row table
function M.add_unmapped(st, row)
  for _, ix in ipairs(st.idx) do
    if ix.list or ix.buckets then
      put(st, ix, row)
    end
  end
end

---Remove a row from every index of a store.
---@param st table
---@param row table
function M.remove(st, row)
  for _, ix in ipairs(st.idx) do
    local map = ix.map
    if map then
      local k = M.key(ix, row)
      if k ~= nil and map[k] == row then
        map[k] = nil
      end
    end
    if ix.list or ix.buckets then
      take(ix, row)
    end
  end
end

-- Fill an index from the store's rows (CONSTRAINT on a duplicate key of a UNIQUE one).
local function fill(st, ix)
  local map, buckets = ix.map, ix.buckets
  ix.adds, ix.dels, ix.nadds, ix.ndels = nil, nil, 0, 0
  if map then
    for _, row in ipairs(st.rows) do
      local k = M.key(ix, row)
      if k ~= nil then
        if map[k] ~= nil then
          E.raise("CONSTRAINT", "UNIQUE constraint failed: %s", ix.label)
        end
        map[k] = row
      end
    end
  end
  if buckets then
    for _, row in ipairs(st.rows) do
      local k = M.key(ix, row)
      if k ~= nil then
        local b = buckets[k]
        if b then
          b[#b + 1] = row
        else
          buckets[k] = { row }
        end
      end
    end
  end
  if ix.list then
    local list = {}
    for _, row in ipairs(st.rows) do
      if not ix.where or M.member(ix, row) then
        list[#list + 1] = row
      end
    end
    table.sort(list, less(ix, st))
    ix.list = list
  end
end

---Fill the indexes of a store that only (else all) from its rows: CONSTRAINT when a
---UNIQUE one finds a duplicate key.
---@param st table
---@param only table? { [ix] = true }
function M.fill(st, only)
  if only and next(only) == nil and (st.ord or not numbered(st)) then
    return -- nothing to fill, the numbers as they are
  end
  if numbered(st) then
    flush(st)
    renumber(st)
  else
    st.ord, st.ord_last = nil, nil
  end
  for _, ix in ipairs(st.idx) do
    if not only or only[ix] then
      if ix.map then
        ix.map = {}
      end
      if ix.buckets then
        ix.buckets = {}
      end
      fill(st, ix)
    end
  end
end

---Rebuild every index of a store from its rows.
---@param st table
function M.reindex(st)
  M.fill(st, nil)
end

-- Reading ---------------------------------------------------------------------------------

-- Apply the writes recorded for a list.
local function apply(st, ix)
  local nadds, ndels = ix.nadds or 0, ix.ndels or 0
  if nadds == 0 and ndels == 0 then
    return
  end
  local adds, dels = ix.adds or {}, ix.dels or {}
  ix.adds, ix.dels, ix.nadds, ix.ndels = nil, nil, 0, 0
  local list, lt = ix.list, less(ix, st)
  if nadds + ndels <= 16 then
    for row in pairs(dels) do
      local p = lower_bound(list, row, lt)
      if list[p] == row then
        table.remove(list, p)
      end
    end
    for row in pairs(adds) do
      table.insert(list, lower_bound(list, row, lt), row)
    end
    return
  end
  local new = {}
  for row in pairs(adds) do
    new[#new + 1] = row
  end
  table.sort(new, lt)
  local out, i, j, n = {}, 1, 1, 0
  local nl, nn = #list, #new
  while i <= nl or j <= nn do
    local a, b = list[i], new[j]
    if a ~= nil and dels[a] then
      i = i + 1
    elseif b == nil or (a ~= nil and lt(a, b)) then
      n = n + 1
      out[n] = a
      i = i + 1
    else
      n = n + 1
      out[n] = b
      j = j + 1
    end
  end
  ix.list = out
end

-- Apply every list's recorded writes (before the rows are numbered again).
function flush(st)
  for _, ix in ipairs(st.idx or {}) do
    if ix.list then
      apply(st, ix)
    end
  end
end

---An ordered index's rows in its order.
---@param st table
---@param ix table
---@return table[]
function M.sorted(st, ix)
  apply(st, ix)
  return ix.list
end

---The rows of a key (values, one per key column, none NULL) by an index's map or buckets,
---in the table's order.
---@param st table
---@param ix table
---@param vals table
---@return table[]
function M.find(st, ix, vals)
  local k = T.tuple_key(vals, #ix.cols, ix.keyfns)
  if ix.map then
    return { ix.map[k] }
  end
  local b = ix.buckets[k]
  if not b then
    return {}
  end
  local out = {}
  for i, row in ipairs(b) do
    out[i] = row
  end
  if #out > 1 then
    for _, row in ipairs(out) do
      number(st, row)
    end
    local ord = st.ord
    table.sort(out, function(a, b2)
      return ord[a] < ord[b2]
    end)
  end
  return out
end

---The rows of an ordered index whose first #eq values are eq's (each may be NULL: IS)
---and, when range is given, whose next value is in it: { lo, lo_incl, hi, hi_incl } (lo
---or hi nil: no bound; NULL never in a range), as positions first..last of its list
---(empty when last < first). The list is in the index's order.
---@param st table
---@param ix table
---@param eq table
---@param range table?
---@return table[] list
---@return integer first
---@return integer last
function M.scan(st, ix, eq, range)
  local list = M.sorted(st, ix)
  local n, cmps, desc = #eq, ix.cmps, ix.desc
  -- The sign of a row against eq in the list's order.
  local function prefix(row)
    for i = 1, n do
      local c = compare(value(ix, i, row), eq[i], cmps[i])
      if c ~= 0 then
        return desc[i] and -c or c
      end
    end
    return 0
  end
  local before, after
  if range then
    local k = n + 1
    local cmp, lo, hi = cmps[k], range.lo, range.hi
    local function below(v) -- under the range in value order (NULL is)
      if v == NULL then
        return true
      end
      if lo == nil then
        return false
      end
      local c = compare(v, lo, cmp)
      return c < 0 or (c == 0 and not range.lo_incl)
    end
    local function above(v)
      if hi == nil or v == NULL then
        return false
      end
      local c = compare(v, hi, cmp)
      return c > 0 or (c == 0 and not range.hi_incl)
    end
    local d = desc[k]
    before = function(row)
      local p = prefix(row)
      if p ~= 0 then
        return p < 0
      end
      local v = value(ix, k, row)
      if d then
        return above(v)
      end
      return below(v)
    end
    after = function(row)
      local p = prefix(row)
      if p ~= 0 then
        return p > 0
      end
      local v = value(ix, k, row)
      if d then
        return below(v)
      end
      return above(v)
    end
  else
    before = function(row)
      return prefix(row) < 0
    end
    after = function(row)
      return prefix(row) > 0
    end
  end
  local function search(pred) -- the first place whose row is not pred (pred holds first)
    local lo, hi = 1, #list + 1
    while lo < hi do
      local mid = math.floor((lo + hi) / 2)
      if pred(list[mid]) then
        lo = mid + 1
      else
        hi = mid
      end
    end
    return lo
  end
  local first = search(before)
  local last = search(function(row)
    return not after(row)
  end) - 1
  return list, first, last
end

---Rows in the table's order (sorted in place by their numbers, made when the store has
---none yet: a lookup through a map of several keys).
---@param st table
---@param rows table[]
function M.table_order(st, rows)
  if #rows < 2 then
    return rows
  end
  if not st.ord then
    renumber(st)
  end
  for _, row in ipairs(rows) do
    number(st, row)
  end
  local ord = st.ord
  table.sort(rows, function(a, b)
    return ord[a] < ord[b]
  end)
  return rows
end

---An iterator over list[first..last] in the index's order, or backward: then rows of
---one key still in the table's order (as a stable sort gives them).
---@param ix table
---@param list table[]
---@param first integer
---@param last integer
---@param backward boolean?
---@return fun(): table?
function M.walk(ix, list, first, last, backward)
  if not backward then
    local i = first - 1
    return function()
      i = i + 1
      if i <= last then
        return list[i]
      end
      return nil
    end
  end
  local n, cmps = #ix.cols, ix.cmps
  local function same(a, b)
    for k = 1, n do
      if compare(value(ix, k, a), value(ix, k, b), cmps[k]) ~= 0 then
        return false
      end
    end
    return true
  end
  local hi = last -- the group ending at hi is next, from its start
  local i, stop = 0, -1
  return function()
    if i > stop then
      if hi < first then
        return nil
      end
      local lo = hi
      while lo > first and same(list[lo - 1], list[hi]) do
        lo = lo - 1
      end
      i, stop, hi = lo, hi, lo - 1
    end
    local row = list[i]
    i = i + 1
    return row
  end
end

return M
