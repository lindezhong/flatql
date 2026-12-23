-- MATCH PARTIAL (9075-2 4.18.3.2, 15.17; the standard's F741): a foreign key's row matches
-- the parent rows that have its values that are not NULL. fkey.lua asks here for the keys
-- of several columns; one of a single column is as MATCH SIMPLE's.
--
-- A child row's values that are not NULL are its part: "101" is the first and the third
-- column of three. Two trackers, made when first asked for and kept by the indexes' writes
-- (index.lua, st.track), count the parent rows of each part's key and hold the child rows.
--
-- The actions of a parent row (15.17 GR 6-7) are for its unique matching rows: the child
-- rows that no other parent row matches, of those there before the statement. What the
-- statement wrote is in its marks: parent rows with a key they did not have (fresh), child
-- rows it gave a key (kids), and what became of a key several parent rows had (to).
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")

local NULL = T.NULL

-- The columns of a part of a link's key: { js (places in the key), pcids, keyfns }.
local function columns(l, part)
  local base = l.base or l
  local parts = base.parts
  if not parts then
    parts = {}
    base.parts = parts
  end
  local p = parts[part]
  if not p then
    p = { js = {}, pcids = {}, keyfns = {} }
    for j, pcid in ipairs(l.pcids) do
      if part:byte(j) == 49 then
        local n = #p.js + 1
        p.js[n], p.pcids[n] = j, pcid
        for m, cid in ipairs(l.ix.cols) do
          if cid == pcid then
            p.keyfns[n] = l.ix.keyfns[m]
          end
        end
      end
    end
    parts[part] = p
  end
  return p
end

---Whether a link's key is matched in part: MATCH PARTIAL, of several columns.
---@param l table
---@return boolean
function M.is(l)
  return l.fk.match == "partial" and #l.ccids > 1
end

---A child row's part, nil when its key is all NULL, and its key there: each value as the
---parent's column stores it (nil: one cannot be the parent's).
---@param l table
---@param row table
---@return string? part
---@return string? key
function M.of_child(l, row)
  local bits, some = {}, false
  for j, ccid in ipairs(l.ccids) do
    local has = row[ccid] ~= NULL
    bits[j] = has and "1" or "0"
    some = some or has
  end
  if not some then
    return nil
  end
  local part = table.concat(bits)
  local p, vals = columns(l, part), {}
  for n, j in ipairs(p.js) do
    local v = T.coerce(row[l.ccids[j]], l.pdef.columns[p.pcids[n]].affinity)
    if v == nil then
      return part, nil
    end
    vals[n] = v
  end
  return part, T.tuple_key(vals, #vals, p.keyfns)
end

---A parent row's key of a part, nil when a value there is NULL.
---@param l table
---@param part string
---@param row table
---@return string?
function M.of_parent(l, part, row)
  local p, vals = columns(l, part), {}
  for n, pcid in ipairs(p.pcids) do
    vals[n] = row[pcid]
    if vals[n] == NULL then
      return nil
    end
  end
  return T.tuple_key(vals, #vals, p.keyfns)
end

-- Trackers ------------------------------------------------------------------------------

-- A tracker of a store's rows, by name: made with every row (but those of a DELETE still
-- in the list), then told of each row put (add) and taken away by index.lua.
local function tracker(l, st, name, make)
  local track = st.track or {}
  st.track = track
  local mine = track[l.fk.row]
  if not mine or mine.pdef ~= l.pdef or mine.cdef ~= l.cdef then
    mine = { pdef = l.pdef, cdef = l.cdef, by = {} } -- the definitions it is of
    track[l.fk.row] = mine
  end
  local t = mine.by[name]
  if not t then
    t = make()
    for _, row in ipairs(st.rows) do
      if not (st.dead and st.dead[row]) then
        t.note(row, true)
      end
    end
    mine.by[name] = t
  end
  return t
end

---A row put in a store or taken away: its trackers told (index.lua).
---@param st table
---@param row table
---@param add boolean
function M.note(st, row, add)
  for _, mine in pairs(st.track) do
    for _, t in pairs(mine.by) do
      t.note(row, add)
    end
  end
end

-- The child rows of a link: by[part][key] = { [row] = true }.
local function kids(l)
  return tracker(l, l.cst, "kids", function()
    local t, at = { by = {} }, {}
    function t.note(row, add)
      if add then
        local part, key = M.of_child(l, row)
        if part and key then
          local keys = t.by[part] or {}
          t.by[part] = keys
          keys[key] = keys[key] or {}
          keys[key][row], at[row] = true, { part, key }
        end
      elseif at[row] then
        local keys, key = t.by[at[row][1]], at[row][2]
        keys[key][row], at[row] = nil, nil
        if next(keys[key]) == nil then
          keys[key] = nil
        end
      end
    end
    return t
  end).by
end

-- How many parent rows have each key of a part.
local function counts(l, part)
  return tracker(l, l.pst, part, function()
    local t, at = { n = {} }, {}
    function t.note(row, add)
      if add then
        local key = not at[row] and M.of_parent(l, part, row)
        if key then
          t.n[key], at[row] = (t.n[key] or 0) + 1, key
        end
      elseif at[row] then
        local key = at[row]
        local n = t.n[key] - 1
        t.n[key], at[row] = n > 0 and n or nil, nil
      end
    end
    return t
  end).n
end

---Whether a child row's key is a violation: a value not NULL, and no parent row has them.
---@param l table
---@param row table
---@return boolean
function M.orphan(l, row)
  local part, key = M.of_child(l, row)
  if not part then
    return false
  end
  return key == nil or counts(l, part)[key] == nil
end

---How many child rows (but the row itself) have a parent row as the only one of their
---keys, the row being in the table; other: what the row was or will be, whose keys that
---are the same do not count.
---@param l table
---@param row table
---@param other table?
---@return integer
function M.only(l, row, other)
  local n = 0
  for part, keys in pairs(kids(l)) do
    local key = M.of_parent(l, part, row)
    local set = key and keys[key]
    if set and counts(l, part)[key] == 1 and not (other and M.of_parent(l, part, other) == key) then
      for kid in pairs(set) do
        if kid ~= row then
          n = n + 1
        end
      end
    end
  end
  return n
end

-- What a statement did -------------------------------------------------------------------

local function mark(marks, l)
  local row = l.fk.row
  local m = marks[row]
  if not m then
    m = { rows = {}, n = {}, kids = {}, to = {} }
    marks[row] = m
  end
  return m
end

---The statement wrote a parent row (old: what it was): fresh for the parts whose key it
---did not have.
---@param marks table
---@param l table
---@param row table
---@param old table?
function M.wrote_parent(marks, l, row, old)
  local m = mark(marks, l)
  for part in pairs(kids(l)) do
    local rows, n = m.rows[part] or {}, m.n[part] or {}
    m.rows[part], m.n[part] = rows, n
    local key = M.of_parent(l, part, row)
    local was = old and M.of_parent(l, part, old)
    if key == was then
      rows[row] = old and rows[old]
    else
      if was and rows[old] then
        n[was] = n[was] - 1
      end
      if key then
        rows[row], n[key] = true, (n[key] or 0) + 1
      end
    end
  end
end

---The statement gave a child row a key.
---@param marks table
---@param l table
---@param row table
function M.wrote_child(marks, l, row)
  mark(marks, l).kids[row] = true
end

---The unique matching rows of a parent row deleted (new nil) or updated, once it is
---written: a set of child rows by part, with the columns (places in the key) to change
---there; every: for RESTRICT, whichever columns changed.
---@param marks table
---@param l table
---@param old table
---@param new table?
---@param every boolean?
---@return table<string, table> groups { [part] = { rows, set = { [j] = true }, to } }
function M.unique(marks, l, old, new, every)
  local m, now = mark(marks, l), new or old
  local out = {}
  for part, keys in pairs(kids(l)) do
    local key = M.of_parent(l, part, old)
    local set = key and keys[key]
    if set then
      local p = columns(l, part)
      -- What became of the key: its columns' values now, in each parent row that had it.
      local id = part .. key
      local to = m.to[id] or { set = {}, moved = false }
      for n, j in ipairs(new and p.js or {}) do
        local a, b = old[p.pcids[n]], now[p.pcids[n]]
        if T.tuple_key({ a }, 1, { p.keyfns[n] }) ~= T.tuple_key({ b }, 1, { p.keyfns[n] }) then
          to.set[j], to.moved = true, true
        end
      end
      local left = (counts(l, part)[key] or 0) - (m.n[part] and m.n[part][key] or 0)
      if to.moved then
        for n, j in ipairs(p.js) do
          local v = now[p.pcids[n]]
          to.differ = to.differ or to[j] ~= nil and T.compare(to[j], v) ~= 0
          to[j] = v
        end
        m.to[id] = to
      end
      if every and new and not to.moved then
        left = left - 1 -- the row itself has the key still
      end
      if left <= 0 and (not new or to.moved or every) then
        local rows = {}
        for kid in pairs(set) do
          if not m.kids[kid] then
            rows[#rows + 1] = kid
          end
        end
        if rows[1] then
          out[part] = { rows = rows, set = to.set, to = to }
        end
      end
    end
  end
  return out
end

---ON UPDATE CASCADE of a key several parent rows had, given different values (15.17 GR
---10 b i): 27000.
---@param l table
function M.differ(l)
  E.raise(
    "ERROR",
    'the rows of table "%s" a key of table "%s" matches were given different values',
    l.pdef.name,
    l.cdef.name
  )
end

return M
