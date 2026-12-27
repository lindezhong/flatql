-- A table's indexes in memory (design 14.4, 16.13; ARCHITECTURE.md#indexes): one per row
-- of flatql.indexes, made when the table is first read and kept up to date by every
-- write. None is stored: .flatql/indexes.json keeps only their definitions.
--
-- This is the core of every index, whatever its type: the key of a row (its columns or
-- expressions, a partial index's WHERE), the rows' numbers, and the UNIQUE constraint (a
-- map: key -> the row; a key with a NULL is not in it, NULLs are distinct). The structure
-- is the index type's (index_types/<name>/init.lua: ordered and hash built in, others
-- from extensions), kept through its callbacks: build, insert, delete, lookup, and for an
-- ordered one scan and flush. Each gets the index's ctx (value, compare, key, key_of,
-- less, place, desc, nterms, unique, map).
--
-- An index never changes a result: rows of one key come in the table's order, as a scan
-- finds them, so an ORDER BY read from an ordered index keeps its ties in that order, as
-- the stable sort does. For that a store with an index that is ordered or not unique
-- numbers its rows (st.ord: row -> a number increasing with the place in the table), a
-- row put between two others taking a number between theirs.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local partial = require("flatql.partial")

local NULL = T.NULL
local compare = T.compare

local DATETIME = {
  ARRAY = true,
  MULTISET = true,
  DATE = true,
  TIME = true,
  TIMETZ = true,
  TIMESTAMP = true,
  TIMESTAMPTZ = true,
  INTERVAL = true,
}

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
---in a UNIQUE index, nullinunique.html, but in one of NULLS NOT DISTINCT) or the row is not
---in the index.
---@param ix table
---@param row table
---@return string?
function M.key(ix, row)
  if ix.where and not M.member(ix, row) then
    return nil
  end
  local vals, nulls = {}, ix.nulls_not_distinct
  if ix.get then
    for n = 1, #ix.cols do
      local v = value(ix, n, row)
      if v == NULL and not nulls then
        return nil
      end
      vals[n] = v
    end
  else
    for n, cid in ipairs(ix.cols) do
      local v = row[cid]
      if v == NULL and not nulls then
        return nil
      end
      vals[n] = v
    end
  end
  return T.tuple_key(vals, #ix.cols, ix.keyfns)
end

-- Which kinds of value an index's terms hold (ix.dated, ix.texts: a set of terms), for
-- M.misses: known from a column's type, or (ix.loose: ANY, no type, an expression) seen as the
-- rows come. Once seen, a kind stays.
local function see(ix, row)
  for _, n in ipairs(ix.loose) do
    local v = value(ix, n, row)
    local t = type(v)
    if t == "string" then
      ix.texts[n] = true
    elseif t == "table" and T.reads_text(v) then
      ix.dated[n] = true
      local zone = T.zone_kind(v)
      if zone then
        ix.zones[n][zone] = true
      end
    end
  end
end

---Whether a lookup of a value in an index's term n can miss rows that a comparison finds:
---text beside a date/time value or an array is read as its type (types.beside), so its key is not
---the value's; and a value with a time zone equals one without of another key (T.meets_other;
---ix.zones: which of them a term holds).
---@param ix table
---@param n integer
---@param v any
---@return boolean
function M.misses(ix, n, v)
  local t = type(v)
  if t == "string" then
    return ix.dated[n] == true
  elseif t == "table" and T.meets_other(v, ix.zones[n]) then
    return true
  end
  return t == "table" and ix.texts[n] == true and T.reads_text(v)
end

-- The order of an ordered index: the key's values (each by its collation, DESC reversed,
-- NULL first as the smallest value), then the row's number.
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

-- The key of a row in the index (its WHERE not asked), nil with a NULL value.
local function row_key(ix, row)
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

-- The ctx an index type's callbacks get (st: the store, set at each entry).
local function context(ix)
  local cmps, keyfns, n = ix.cmps, ix.keyfns, #ix.cols
  local ctx = { nterms = n, desc = ix.desc, unique = ix.unique, types = T, name = ix.name }
  function ctx.value(row, k)
    return value(ix, k, row)
  end
  function ctx.compare(a, b, k)
    return compare(a, b, cmps[k])
  end
  function ctx.key(row)
    return row_key(ix, row)
  end
  function ctx.key_of(vals)
    return T.tuple_key(vals, n, keyfns)
  end
  function ctx.less()
    return less(ix, ctx.st)
  end
  function ctx.place(row)
    return number(ctx.st, row)
  end
  return ctx
end

-- Building --------------------------------------------------------------------------------

local function signature(d)
  local parts = {
    d.name or "",
    tostring(d.unique),
    d.type or "hash",
    d.where_sql or "",
    d.deferrable or "",
    tostring(d.nulls_not_distinct),
    d.period and d.period.from .. "-" .. d.period.to or "",
    d.over and d.over.def.name .. "\0" .. d.over.n or "", -- (a supertable's key: inherit.lua)
  }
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

-- The operators of an index type, as a set.
local function operators(d)
  local set = d.operator_set
  if not set then
    set = {}
    for _, op in ipairs(d.operators or {}) do
      set[op:upper()] = true
    end
    d.operator_set = set
  end
  return set
end
M.operators = operators

local CLAUSE = { pk = "PRIMARY KEY", u = "UNIQUE" }

---An error when a column of an index (def.indexes' d) has a type without a grouping: a multiset's.
---@param def table
---@param d table
function M.groupable(def, d)
  for _, cid in ipairs((T.multisets or T.rows or T.xml) and d.cols or {}) do
    if cid then
      T.groupable(def.columns[cid], CLAUSE[d.origin] or "an index")
    end
  end
end

---The indexes of a definition (def.indexes, in its order), empty. Those of old (a store's
---indexes before its definition was derived again) that are the same are kept, with what
---they hold: reused[ix] = true for those. compile(text, "expr" | "where") makes a row
---function of an index's expression or WHERE.
---@param realm table for collations and index types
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
  local list = def.indexes
  if def.under then -- and its supertables' keys
    list = {}
    for i, d in ipairs(def.indexes) do
      list[i] = d
    end
    for _, d in ipairs(require("flatql.inherit").indexes(def)) do
      list[#list + 1] = d
    end
  end
  for i, d in ipairs(list) do
    local sig = signature(d)
    local ix = by_sig[sig]
    if ix then
      by_sig[sig] = nil
      reused[ix] = true
    else
      local kind = d.type or "hash"
      local t = realm:index_type(kind)
      if not t then
        E.raise(
          "ERROR",
          "index %s is of the type %s, which no enabled extension provides%s",
          tostring(d.name),
          kind,
          realm:unavailable_hint()
        )
      end
      M.groupable(def, d)
      local keyfns, cmps, labels, get = {}, {}, {}, nil
      local loose, dated, texts, zones = {}, {}, {}, {}
      for n, cid in ipairs(d.cols) do
        local decl = cid and def.columns[cid].affinity or "ANY"
        if decl == "ANY" then
          loose[#loose + 1] = n
        end
        dated[n], texts[n] = DATETIME[decl], decl == "TEXT" or nil
        zones[n] = {}
        local zone = T.zone_kind_of(decl)
        if zone then
          zones[n][zone] = true
        end
        local coll = d.colls[n]
        if coll and lower(coll) ~= "binary" then
          local c = realm:collation(coll)
          keyfns[n], cmps[n] = c.key, c.compare
        end
        if cid then
          labels[n] = (d.over and d.over.def or def).name .. "." .. def.columns[cid].name
        else
          get = get or {}
          get[n] = assert(compile)(d.exprs[n], "expr")
        end
      end
      -- A deferrable UNIQUE holds a key's rows for a while (no map): the executor checks
      -- them at the statement's end or at COMMIT (executor.check_deferrable).
      local unique = d.unique ~= false and not d.deferrable
      ix = {
        deferrable = d.deferrable,
        nulls_not_distinct = d.nulls_not_distinct,
        -- WITHOUT OVERLAPS: rows of a key, at other times; checked at the statement's end
        -- (check_fresh), the keys written since kept in fresh.
        period = d.period,
        fresh = d.period and not d.deferrable and {} or nil,
        name = d.name,
        origin = d.origin,
        unique = unique,
        kind = kind,
        type = t,
        ordered = t.ordered == true,
        eq = operators(t)["="] == true,
        -- Rows numbered: an order kept, or several rows of a key to give in the table's.
        numbers = t.ordered == true or not unique,
        cols = d.cols,
        desc = d.desc,
        colls = d.colls,
        exprs = d.exprs,
        where_sql = d.where_sql,
        keyfns = keyfns,
        cmps = cmps,
        loose = loose[1] and loose or nil,
        dated = dated,
        texts = texts,
        zones = zones,
        -- An index with an expression is named (insert.c sqlite3UniqueConstraint).
        label = get and ("index '" .. d.name .. "'")
          or table.concat(labels, ", ")
            .. (d.period and (", %s.%s"):format(def.name, d.period.name) or ""),
        sig = sig,
        get = get,
        where = d.where_sql and assert(compile)(d.where_sql, "where") or nil,
        map = unique and {} or nil,
      }
      ix.ctx = context(ix)
      ix.ctx.map = ix.map
    end
    ix.on_conflict = d.on_conflict -- a policy, not a structure: kept or not, it is this
    ix.over = d.over
    idx[i] = ix
  end
  return idx, reused
end

-- Whether a store has an index needing row numbers.
local function numbered(st)
  for _, ix in ipairs(st.idx) do
    if ix.numbers then
      return true
    end
  end
  return false
end

-- Writing ---------------------------------------------------------------------------------

-- Into the structure of an index's type (not its map).
local function put(st, ix, row)
  if ix.where and not M.member(ix, row) then
    return
  end
  if ix.numbers then
    number(st, row)
  end
  if ix.loose then
    see(ix, row)
  end
  local ctx = ix.ctx
  ctx.st = st
  ix.type.insert(ctx, ix.data, row)
  if ix.fresh then
    local k = M.key(ix, row)
    if k ~= nil then
      ix.fresh[k] = row
    end
  end
end

local function take(st, ix, row)
  if ix.where and not M.member(ix, row) then
    return
  end
  local ctx = ix.ctx
  ctx.st = st
  ix.type.delete(ctx, ix.data, row)
end

-- Two rows of a store with one key of a UNIQUE index.
local function duplicate(st, ix)
  local about = { def = ix.over and ix.over.def or st.def, index = ix.name }
  require("flatql.constraint").fail(about, "UNIQUE constraint failed: %s", ix.label)
end
M.duplicate = duplicate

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
        duplicate(st, ix)
      end
      keys[i] = k
    end
  end
  for i, ix in ipairs(st.idx) do
    if keys[i] ~= nil then
      ix.map[keys[i]] = row
    end
    put(st, ix, row)
  end
  if st.track then
    partial.note(st, row, true)
  end
end

---Add a row to the structures of a store's indexes, their maps having it (an INSERT's:
---admit found its keys).
---@param st table
---@param row table
function M.add_unmapped(st, row)
  for _, ix in ipairs(st.idx) do
    put(st, ix, row)
  end
  if st.track then
    partial.note(st, row, true)
  end
end

M.note = partial.note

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
    take(st, ix, row)
  end
  if st.track then
    partial.note(st, row, false)
  end
end

---A store's rows that share a key of a deferrable UNIQUE index (PostgreSQL's
---check_unique at the statement's end or at COMMIT): raises CONSTRAINT.
---@param st table
---@param ix table
function M.check_unique(st, ix)
  local seen = {}
  if ix.period then
    local period = require("flatql.period")
    for _, row in ipairs(st.rows) do
      local k = M.key(ix, row)
      if k ~= nil then
        seen[k] = seen[k] or {}
        table.insert(seen[k], row)
      end
    end
    for _, rows in pairs(seen) do
      if period.clash(ix.period, rows) then
        duplicate(st, ix)
      end
    end
    return
  end
  for _, row in ipairs(st.rows) do
    local k = M.key(ix, row)
    if k ~= nil then
      if seen[k] then
        duplicate(st, ix)
      end
      seen[k] = true
    end
  end
end

---The keys of a WITHOUT OVERLAPS index written since the last check: raises CONSTRAINT when two
---rows of one overlap (at the statement's end). A key of a row gone since does no harm.
---@param st table
---@param ix table
function M.check_fresh(st, ix)
  local fresh, period = ix.fresh, require("flatql.period")
  ix.fresh = {}
  if ix.nulls_not_distinct then
    if next(fresh) then
      M.check_unique(st, ix)
    end
    return
  end
  for _, row in pairs(fresh) do
    local vals = {}
    for n = 1, #ix.cols do
      vals[n] = value(ix, n, row)
    end
    local rows = {}
    for i, r in ipairs(M.find(st, ix, vals)) do
      rows[i] = r -- (find's list is the index's own)
    end
    if rows[2] and period.clash(ix.period, rows) then
      duplicate(st, ix)
    end
  end
end

-- Fill an index from the store's rows (CONSTRAINT on a duplicate key of a UNIQUE one).
local function fill(st, ix)
  local map = ix.map
  if map then
    for _, row in ipairs(st.rows) do
      local k = M.key(ix, row)
      if k ~= nil then
        if map[k] ~= nil then
          duplicate(st, ix)
        end
        map[k] = row
      end
    end
  end
  local rows = st.rows
  if ix.where then
    rows = {}
    for _, row in ipairs(st.rows) do
      if M.member(ix, row) then
        rows[#rows + 1] = row
      end
    end
  end
  if ix.loose then
    for _, row in ipairs(rows) do
      see(ix, row)
    end
  end
  local ctx = ix.ctx
  ctx.st, ctx.map = st, map
  ix.data = ix.type.build(ctx, rows)
  if ix.deferrable or ix.period then
    M.check_unique(st, ix) -- rows read or kept: none may share a key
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
  st.track = nil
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

-- Let every index type apply the writes it deferred (before the rows are numbered again).
function flush(st)
  for _, ix in ipairs(st.idx or {}) do
    local f = ix.type.flush
    if f and ix.data ~= nil then
      local ctx = ix.ctx
      ctx.st = st
      f(ctx, ix.data, true)
    end
  end
end

---An ordered index's rows in its order.
---@param st table
---@param ix table
---@return table[]
function M.sorted(st, ix)
  local list = M.scan(st, ix, {})
  return list
end

---The rows of a key (values, one per key column, none NULL; an ordered index takes its
---first values too) by an index, in the table's order.
---@param st table
---@param ix table
---@param vals table
---@return table[]
function M.find(st, ix, vals)
  local ctx = ix.ctx
  ctx.st = st
  local out = ix.type.lookup(ctx, ix.data, "=", vals)
  if #out > 1 then
    M.table_order(st, out)
  end
  return out
end

---The rows an index gives for an operator of its type's (LIKE, a function's name...) and
---a value, in the table's order (a lossy type's are candidates: the WHERE is asked of
---each still).
---@param st table
---@param ix table
---@param op string
---@param v any
---@return table[]
function M.lookup(st, ix, op, v)
  local ctx = ix.ctx
  ctx.st = st
  local out = ix.type.lookup(ctx, ix.data, op, v)
  if #out > 1 then
    M.table_order(st, out)
  end
  return out
end

---The rows an ordered index's type scans (eq: the first values, range: of the next), as
---positions first..last of a list in the index's order.
---@param st table
---@param ix table
---@param eq table
---@param range table?
---@return table[] list
---@return integer first
---@return integer last
function M.scan(st, ix, eq, range)
  local ctx = ix.ctx
  ctx.st = st
  return ix.type.scan(ctx, ix.data, eq, range)
end

---How many rows an index's type says scan (or a hash's lookup of a whole key) would
---give, without making them; nil when the type has no count (an extension's may not).
---@param st table
---@param ix table
---@param eq table
---@param range table?
---@return integer?
function M.count(st, ix, eq, range)
  local count = ix.type.count
  if not count then
    return nil
  end
  local ctx = ix.ctx
  ctx.st = st
  return count(ctx, ix.data, eq, range)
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

---A table's rows in the order of an ordered index's terms after its first k, as walk gives
---them: for a lookup that would miss rows (M.misses).
---@param st table
---@param ix table
---@param k integer
---@param backward boolean?
---@return fun(): table?
function M.resorted(st, ix, k, backward)
  local rest = { cols = {}, cmps = {}, desc = {}, get = ix.get and {} }
  for n = k + 1, #ix.cols do
    rest.cols[n - k], rest.cmps[n - k], rest.desc[n - k] = ix.cols[n], ix.cmps[n], ix.desc[n]
    if ix.get then
      rest.get[n - k] = ix.get[n]
    end
  end
  local rows = {}
  for i, row in ipairs(st.rows) do
    rows[i] = row
    number(st, row)
  end
  table.sort(rows, less(rest, st))
  return M.walk(rest, rows, 1, #rows, backward)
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
