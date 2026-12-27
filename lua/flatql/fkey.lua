-- Foreign keys (fkey.c): what a write of a table owes the FOREIGN KEYs it is the child or
-- the parent of. A foreign key is a row of flatql.constraints (type 'f'); its parent is a
-- table of the same database whose PRIMARY KEY or a UNIQUE index (no WHERE, no
-- expression, the columns' own collations) is the parent key, else "foreign key mismatch".
--
-- As SQLite's, a violation is counted, not raised: a child row whose key has no parent row
-- (no NULL in it) is one, and every write adds or takes away the ones it makes or mends.
-- An immediate key's count is the statement's (session.fk_stmt: M.run fails the statement
-- when it ends above 0), a deferred key's (DEFERRABLE INITIALLY DEFERRED, or every key
-- under PRAGMA defer_foreign_keys) the transaction's (session.fk_deferred, journaled: a
-- ROLLBACK [TO] restores it; COMMIT fails while it is above 0). Counting skips what
-- cannot change a count of 0 (fkey.c OP_FkIfZero): a child row going, or a parent row
-- coming, mends violations only when some are counted.
--
-- The actions of a parent row deleted or its key changed: CASCADE, SET NULL and SET DEFAULT
-- delete or update its child rows a level deeper, as AFTER triggers would (fkey.c
-- fkActionTrigger), firing again within themselves whatever recursive_triggers says;
-- RESTRICT fails at once when the row has children.
--
-- A row of a subtable is one of its supertables too (9075-2 4.15.9): a foreign key of a table is
-- one of its subtables' rows, and one that names a table finds its subtables' rows. A link has the
-- rows as its own two tables have them: a plan for a subtable's rows reads them so (cread, pread),
-- and looks in the stores of all the tables (csts, psts). MATCH PARTIAL, whose trackers are of one
-- store, takes the family's (subtable.lua), made again after each row written.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local constraint = require("flatql.constraint")
local index = require("flatql.index")
local partial = require("flatql.partial")

local NULL = T.NULL
local lower = string.lower
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")

---Whether the session checks foreign keys: PRAGMA foreign_keys's, else the open option's,
---else the main database's setting (flatql.settings foreign_keys), else on.
---@param session table
---@return boolean
function M.enabled(session)
  local v = session.foreign_keys
  if v == nil then
    local s = session.dbs.catalog:setting("foreign_keys")
    return s == nil or M.flag(s) ~= "0"
  end
  return v
end

---The value a setting or an option of foreign_keys is ("1" or "0"), nil when it is none.
---@param v any
---@return string?
function M.flag(v)
  local w = lower(tostring(v))
  if w == "1" or w == "on" or w == "yes" or w == "true" then
    return "1"
  elseif w == "0" or w == "off" or w == "no" or w == "false" then
    return "0"
  end
  return nil
end

-- The catalog holding a database's rows, and the schema its rows name.
local function catalog_of(dbs, schema)
  if schema == "temp" then
    return dbs.catalog, "temp"
  end
  local unit, sc = dbs:unit_of(schema)
  return unit.catalog, sc
end

-- A foreign key's parent key: the cids of the parent's columns (in the key's order) and
-- the position of its index in the parent's indexes. Raises "foreign key mismatch" (fkey.c
-- sqlite3FkLocateIndex) when there is none.
local function parent_key(cdef, pdef, fk)
  local function mismatch()
    E.raise("ERROR", 'foreign key mismatch - "%s" referencing "%s"', cdef.name, pdef.name)
  end
  if pdef.view or pdef.matview then
    mismatch()
  end
  local n = #fk.names
  local pcids = {}
  if fk.ref_columns then
    for j, name in ipairs(fk.ref_columns) do
      pcids[j] = pdef.by_name[lower(name)] or mismatch()
    end
  end
  for i, dix in ipairs(pdef.indexes or {}) do
    local key = dix.unique ~= false
    if fk.ref_period then -- UNIQUE (..., p WITHOUT OVERLAPS) of that period
      key = dix.period and lower(dix.period.name) == lower(fk.ref_period)
    end
    local fits = key
      and not dix.deferrable -- PostgreSQL refuses one too
      and #dix.cols == n
      and not dix.where_sql
      and (fk.ref_columns or dix.origin == "pk")
    for m = 1, fits and n or 0 do
      local cid = dix.cols[m]
      local coll = lower(dix.colls[m] or "binary")
      fits = fits and cid and coll == lower(pdef.columns[cid].collation or "binary")
    end
    if fits and fk.ref_columns then
      -- the index's columns are the key's, in any order
      local seen = {}
      for _, cid in ipairs(pcids) do
        seen[cid] = true
      end
      for m = 1, n do
        fits = fits and seen[dix.cols[m]]
      end
    elseif fits then
      for m = 1, n do
        pcids[m] = dix.cols[m]
      end
    end
    for m = 1, fits and n or 0 do
      local a = cdef.columns[cdef.by_name[lower(fk.names[m])]]
      fits = fits and (not a or require("flatql.distinct").comparable(a, pdef.columns[pcids[m]]))
    end
    if fits then
      return pcids, i
    end
  end
  mismatch()
end

---The parent a foreign key names now: its definition, the parent key's cids in the key's
---order and its index there; nil when it has none (no such table, a mismatch).
---@param session table
---@param schema string the child's database
---@param cdef table the child
---@param fk table
---@return table? pdef, integer[]? pcids, table? index
function M.parent_of(session, schema, cdef, fk)
  local ok, _, pdef = pcall(session.dbs.find, session.dbs, schema, fk.table)
  if not ok or pdef.system then
    return nil
  end
  local fits, pcids, i = pcall(parent_key, cdef, pdef, fk)
  if not fits then
    return nil
  end
  return pdef, pcids, pdef.indexes[i]
end

local function same_family(session, schema, a, b)
  local cat = catalog_of(session.dbs, schema)
  local root = require("flatql.subtable").root
  return root(cat, a) == root(cat, b)
end

-- A link: one foreign key of a child table to its parent, resolved: { fk, cschema, cdef,
-- ccids, pdef, pcids, ixn (the parent index's position), cixn (an index of the child's
-- that finds its rows of a key, or nil), period (PERIOD p REFERENCES ... PERIOD q: { child,
-- parent } of their definitions), cwatch and pwatch (the cids it reads), err (the error resolving
-- it raised: raised when a statement needs it) }.
local function link_of(session, schema, cdef, fk)
  local l = { fk = fk, schema = schema, cdef = cdef, ccids = {} }
  for j, name in ipairs(fk.names) do
    l.ccids[j] = cdef.by_name[lower(name)]
  end
  local ok, err = pcall(function()
    local ok2, _, pdef = pcall(session.dbs.find, session.dbs, schema, fk.table)
    if not ok2 or not pdef or pdef.system then
      l.missing = true
      E.raise("ERROR", "no such table: %s.%s", schema, fk.table)
    end
    l.pdef = pdef
    -- A row may be its own parent: of one table, or of one family.
    l.own = pdef == cdef
      or pdef.of_type and cdef.of_type and same_family(session, schema, pdef, cdef)
    l.pcids, l.ixn = parent_key(cdef, pdef, fk)
    if fk.period then
      require("flatql.period").check_key(cdef, fk)
      local c, p = cdef.periods[lower(fk.period)], pdef.periods[lower(fk.ref_period)]
      if cdef.columns[c.from].affinity ~= pdef.columns[p.from].affinity then -- 11.8 SR 18 a i 8
        E.raise("ERROR", 'foreign key mismatch - "%s" referencing "%s"', cdef.name, pdef.name)
      end
      l.period = { child = c, parent = p }
    end
  end)
  if not ok then
    l.err = err
    return l
  end
  l.cwatch, l.pwatch = l.ccids, l.pcids
  if l.period then
    local c, p = l.period.child, l.period.parent
    l.cwatch, l.pwatch = { c.from, c.to, unpack(l.ccids) }, { p.from, p.to, unpack(l.pcids) }
  end
  -- A child index whose first columns are the key's, of the parent's affinities and
  -- collations: it finds the children of a parent row (else they are scanned).
  local n = #l.ccids
  for i, dix in ipairs(cdef.indexes or {}) do
    local fits = #dix.cols >= n and not dix.where_sql
    for m = 1, fits and n or 0 do
      local cid, pcid = dix.cols[m], l.pcids[m]
      fits = fits
        and cid == l.ccids[m]
        and cdef.columns[cid].affinity == l.pdef.columns[pcid].affinity
        and lower(dix.colls[m] or "binary") == lower(l.pdef.columns[pcid].collation or "binary")
    end
    if fits then
      l.cixn = i
      break
    end
  end
  return l
end

-- The links of a table, cached for the session while no definition changes: as a child
-- (its own foreign keys) and as a parent (the foreign keys of its database's tables that
-- name it), each false when none.
local links
function links(session, schema, def)
  local gen = session.dbs:generation()
  local cache = session.fkey_cache
  if not cache or cache.gen ~= gen then
    cache = { gen = gen, by = {} }
    session.fkey_cache = cache
  end
  local c = cache.by[def]
  if c then
    return c.child, c.parent
  end
  local child, parent = {}, {}
  for _, fk in ipairs(def.fkeys or {}) do
    if fk.enforced then -- (NOT ENFORCED: it has no checks and no actions)
      child[#child + 1] = link_of(session, schema, def, fk)
    end
  end
  if not def.view and not def.system then
    local cat, sc = catalog_of(session.dbs, schema)
    local lname = lower(def.name)
    for _, row in ipairs(cat.rows.constraints) do
      if row[1] == sc and row[4] == "f" and lower(tostring(row[8])) == lname then
        local ok, _, cdef = pcall(session.dbs.find, session.dbs, schema, row[2])
        if ok and cdef and cdef.fkeys then
          for _, fk in ipairs(cdef.fkeys) do
            if fk.row == row and fk.enforced then
              local l
              if cdef == def then
                for _, own in ipairs(child) do
                  l = own.fk == fk and own or l
                end
              end
              parent[#parent + 1] = l or link_of(session, schema, cdef, fk)
            end
          end
        end
      end
    end
  end
  -- Those of its supertables: up says how they have its rows.
  for _, up in ipairs(def.under and require("flatql.inherit").above(def) or {}) do
    local cs, ps = links(session, schema, up.def)
    for _, l in ipairs(cs or {}) do
      if not l.cup then
        child[#child + 1] = setmetatable({ cup = up }, { __index = l })
      end
    end
    for _, l in ipairs(ps or {}) do
      if not l.pup then
        parent[#parent + 1] = setmetatable({ pup = up }, { __index = l })
      end
    end
  end
  c = { child = child[1] and child or false, parent = parent[1] and parent or false }
  cache.by[def] = c
  return c.child, c.parent
end

---The tables whose foreign keys name a table (TRUNCATE's check, PostgreSQL heap.c
---heap_truncate_find_FKs): their defs, each once; none with foreign keys off.
---@param session table
---@param schema string
---@param def table
---@return table[]
function M.referencing(session, schema, def)
  local out, seen = {}, {}
  if not M.enabled(session) then
    return out
  end
  local _, parent = links(session, schema, def)
  for _, l in ipairs(parent or {}) do
    if not seen[l.cdef] then
      seen[l.cdef] = true
      out[#out + 1] = l.cdef
    end
  end
  return out
end

---The foreign keys (rows of flatql.constraints) that name a table and have no parent key
---there: before is none, or those of before the table lost a key (its rows as they are).
---@param session table
---@param schema string
---@param def table
---@param before table? { [row] = true }
---@return table broken { [row] = true }
---@return table[] new the ones not in before: { row, def = the child's }
function M.broken(session, schema, def, before)
  local all, new = {}, {}
  local _, parent = links(session, schema, def)
  for _, l in ipairs(parent or {}) do
    if l.err then
      all[l.fk.row] = true
      if before and not before[l.fk.row] then
        new[#new + 1] = { row = l.fk.row, def = l.cdef }
      end
    end
  end
  return all, new
end

-- Whether a list of cids names one of cids.
local function touches(list, cids)
  for _, a in ipairs(list) do
    for _, b in ipairs(cids) do
      if a == b then
        return true
      end
    end
  end
  return false
end

-- A link bound to the stores of a statement: its parent's and child's (the stores are
-- found again for each statement: a store let go and read again is a new one). of: the table whose
-- rows it is for (nil: the link's own).
local function bind(session, l, of)
  local _, pdef, pst = session.dbs:find(l.schema, l.pdef.name)
  local _, cdef, cst = session.dbs:find(l.schema, l.cdef.name)
  local out = setmetatable({
    base = l,
    pst = pst,
    cst = cst,
    ix = pst.idx[l.ixn],
    cix = l.cixn and cst.idx[l.cixn] or nil,
    cread = l.cup and l.cup.read,
    pread = l.pup and l.pup.read,
  }, { __index = l })
  if not pdef.of_type and not cdef.of_type then
    return out
  end
  local inherit, subtable = require("flatql.inherit"), require("flatql.subtable")
  local pfam = subtable.family(session, l.schema, pdef, pst)
  local cfam = subtable.family(session, l.schema, cdef, cst)
  if (pfam or cfam) and partial.is(l) then
    out.pfam, out.cfam = pfam, cfam
    out.pst, out.cst = pfam and pfam.store or pst, cfam and cfam.store or cst
    out.ix = out.pst.idx[l.ixn]
    local function shown(fam)
      for _, m in ipairs(fam and fam.members or {}) do
        if m.def.name == (of or fam.base).name then
          return function(row)
            return fam.shown(m, row)
          end
        end
      end
    end
    out.pread, out.cread = shown(pfam), shown(cfam)
    return out
  end
  if pfam then
    out.psts = {}
    for _, m in ipairs(pfam.members) do
      if m.st ~= pst then
        out.psts[#out.psts + 1] = { st = m.st, at = inherit.place(m.st, pdef, l.ixn) }
      end
    end
  end
  if cfam then
    out.csts = {}
    for i, m in ipairs(cfam.members) do
      out.csts[i] = { st = m.st, m = m, read = i > 1 and subtable.reader(m) or nil }
    end
  end
  return out
end

-- The rows of a link's families as they are now (MATCH PARTIAL).
local function anew(l)
  if l.pfam then
    l.pfam.rows()
  end
  if l.cfam then
    l.cfam.rows()
  end
end

-- Whether a parent row has a key (one of the parent's own, or of a subtable's).
local function parent_has(l, k)
  if l.ix.map[k] ~= nil then
    return true
  end
  for _, p in ipairs(l.psts or {}) do
    if p.st.idx[p.at].map[k] ~= nil then
      return true
    end
  end
  return false
end

-- Columns of a table as those of one of its supertables: of them those that it has.
local function columns_of(up, cids)
  if not up then
    return cids
  end
  local out = {}
  for _, cid in ipairs(cids) do
    out[#out + 1] = up.to[cid]
  end
  return out
end

---What a statement writing a table (def, found by schema) owes its foreign keys, or nil
---when nothing (foreign keys off, or none on it): { child = links, parent = links }. For
---"update", cids: the columns it sets (fkey.c fkChildIsModified, fkParentIsModified).
---ignore: errors resolving a key are not raised (DROP TABLE's delete, a parent's INSERT).
---@param session table
---@param schema string
---@param def table
---@param event string "insert", "update" or "delete"
---@param cids integer[]?
---@param ignore boolean?
---@return table?
function M.plan(session, schema, def, event, cids, ignore)
  if def.view or not M.enabled(session) then
    return nil
  end
  local child, parent = links(session, schema, def)
  if not child and not parent then
    return nil
  end
  local fp = { session = session, child = {}, parent = {}, marks = {} }
  for _, l in ipairs(child or {}) do
    local needed = event ~= "update"
      or touches(l.cwatch or l.ccids, columns_of(l.cup, cids or {}))
      or l.own
    if needed and l.err and not ignore then
      error(l.err, 0)
    elseif needed and not l.err then
      fp.child[#fp.child + 1] = bind(session, l, def)
    end
  end
  for _, l in ipairs(parent or {}) do
    local needed = event ~= "update" or touches(l.pwatch or l.pcids, columns_of(l.pup, cids or {}))
    if needed and l.err and not ignore and event ~= "insert" then
      error(l.err, 0)
    elseif needed and not l.err then
      fp.parent[#fp.parent + 1] = bind(session, l, def)
    end
  end
  if not fp.child[1] and not fp.parent[1] then
    return nil
  end
  return fp
end

---Let a plan have the marks of the statement another plan is of too (partial.lua): of a
---MERGE's clauses, of the actions' writes.
---@param fp table?
---@param marks table?
function M.share(fp, marks)
  if fp and marks then
    fp.marks, fp.shared = marks, true
  end
end

-- Counting -------------------------------------------------------------------------------

---A deferrable constraint's mode in the session's transaction: SET CONSTRAINTS's for its
---name, else for ALL, else its own (initial). (session.constraint_modes: { all, names }.)
---@param session table
---@param name string?
---@param initial string "deferred" | "immediate"
---@return string
function M.mode(session, name, initial)
  local m = session.constraint_modes
  if not m then
    return initial
  end
  return name and m.names[lower(name)] or m.all or initial
end

---The key in session.constraint_modes of a foreign key without a CONSTRAINT name: its
---table's and the name made for it (catalog.constraints_of).
---@param schema string the session's name of the database
---@param def table
---@param fk table
---@return string?
function M.made_key(schema, def, fk)
  for _, c in ipairs(catalog.constraints_of(def)) do
    if c.fk == fk then
      return lower(schema .. "\0" .. def.name .. "\0" .. c.name)
    end
  end
  return nil
end

local function deferred(session, l)
  local fk = l.fk
  if session.defer_fks then
    return true
  elseif not fk.deferrable then
    return false
  end
  local name = fk.name
  local m = session.constraint_modes
  if not name and m and m.made then
    name = M.made_key(l.schema, l.cdef, fk) -- SET CONSTRAINTS named one without a name
  end
  return M.mode(session, name, fk.deferred and "deferred" or "immediate") == "deferred"
end

local function count(session, l)
  if deferred(session, l) then
    return session.fk_deferred or 0
  end
  return session.fk_stmt or 0
end

-- The keys whose violations were counted since the transaction began, each once:
-- M.violated finds which one failed.
local function note(session, l)
  local list = session.fk_counted or {}
  session.fk_counted = list
  local row = l.fk.row
  if not list[row] then
    list[row] = true
    list[#list + 1] = l
  end
end

local function bump(session, l, n)
  if n == 0 then
    return
  elseif n > 0 then
    note(session, l)
  end
  if deferred(session, l) then
    local old = session.fk_deferred or 0
    session.fk_deferred = old + n
    session.journal:push(function()
      session.fk_deferred = old
    end)
  else
    session.fk_stmt = (session.fk_stmt or 0) + n
  end
end

-- The parent index's key of a child row's key (each value as the parent column stores
-- it), "null" when a value is NULL (not checked), nil when a value cannot be the parent's
-- (MATCH FULL: a key NULL in part, ri_triggers.c RI_KEYS_SOME_NULL).
local function parent_probe(l, row)
  local probe = {}
  local pcols = l.pdef.columns
  if l.fk.match == "full" then
    local nulls = 0
    for _, ccid in ipairs(l.ccids) do
      if row[ccid] == NULL then
        nulls = nulls + 1
      end
    end
    if nulls == #l.ccids then
      return "null"
    elseif nulls > 0 then
      return nil
    end
  end
  for j, ccid in ipairs(l.ccids) do
    local v = row[ccid]
    if v == NULL then
      return "null"
    end
    local pcid = l.pcids[j]
    local c = T.coerce(v, pcols[pcid].affinity)
    if c == nil then
      return nil
    end
    probe[pcid] = c
  end
  return index.key(l.ix, probe) or "null"
end

-- PERIOD keys ----------------------------------------------------------------------------
--
-- FOREIGN KEY (a, PERIOD p) REFERENCES t (b, PERIOD q) (9075-2 11.8, 4.18.3.2): the parent rows of
-- a child row's key together have all of its period. Rows are not counted: what a statement wrote
-- is noted (session.fk_periods) and checked when it ends, or when the transaction does.

-- The parent rows of a child row's key, and whether it has one (MATCH SIMPLE's with a NULL has
-- not); nil: no row can be its parent.
local function parents(l, row)
  if partial.is(l) then
    local part, key = partial.of_child(l, row)
    if not part then
      return nil, false
    end
    local out = {}
    for _, p in ipairs(key and l.pst.rows or {}) do
      if partial.of_parent(l, part, p) == key then
        out[#out + 1] = p
      end
    end
    return out, true
  end
  local k = parent_probe(l, row)
  if k == "null" then
    return nil, false
  elseif k == nil then
    return nil, true
  end
  local vals, out = {}, {}
  for n, pcid in ipairs(l.ix.cols) do
    for j, c in ipairs(l.pcids) do
      if c == pcid then
        vals[n] = T.coerce(row[l.ccids[j]], l.pdef.columns[pcid].affinity)
      end
    end
  end
  for i, p in ipairs(index.find(l.pst, l.ix, vals)) do
    out[i] = p
  end
  return out, true
end

-- Whether a child row's period has a time that no parent row of its key has.
local function uncovered(l, row)
  local rows, has = parents(l, row)
  if not has then
    return false
  end
  local c = l.period.child
  return not rows
    or not require("flatql.period").covered(l.period.parent, rows, row[c.from], row[c.to])
end

-- What the statements wrote of a link's rows: the child rows (rows), the keys of the parent rows
-- changed (keys; all: any child row may be theirs).
local function note_period(session, l, child, parent)
  local list = session.fk_periods or {}
  session.fk_periods = list
  local e = list[l.fk.row]
  if not e then
    e = { l = l.base or l, rows = {}, keys = {} }
    list[l.fk.row] = e
  end
  if child then
    e.rows[child] = true
  elseif partial.is(l) then
    e.all = true
  else
    local k = index.key(l.ix, parent)
    if k ~= nil then
      e.keys[k] = true
    end
  end
end

-- Whether a noted key has a child row without its parents. A row noted may be gone since: one that
-- fails is looked for in the table.
local function broken_period(session, e)
  local l
  local ok, _, cdef = pcall(session.dbs.find, session.dbs, e.l.schema, e.l.cdef.name)
  for _, now in ipairs(ok and links(session, e.l.schema, cdef) or {}) do
    l = now.fk.row == e.l.fk.row and not now.err and bind(session, now) or l
  end
  if not l then
    return false -- a table or the key dropped since
  end
  local bad = false
  for row in pairs(e.rows) do
    bad = bad or uncovered(l, row)
  end
  if not bad and next(e.keys) == nil and not e.all then
    return false
  end
  local dead = l.cst.dead
  for _, row in ipairs(l.cst.rows) do
    if
      not (dead and dead[row])
      and (e.all or e.rows[row] or e.keys[parent_probe(l, row) or false])
      and uncovered(l, row)
    then
      return true
    end
  end
  return false
end

-- Check what was noted: at a statement's end the keys that are immediate now, all at a
-- transaction's (all). A key that was deferred stays noted to its end: a ROLLBACK TO may bring back
-- what a check found gone.
local function check_periods(session, all)
  local list = session.fk_periods
  for row, e in pairs(list or {}) do
    if not all and deferred(session, e.l) then
      e.later = true
    else
      if broken_period(session, e) then
        constraint.fail({ def = e.l.cdef, item = e.l.fk }, "FOREIGN KEY constraint failed")
      end
      if not e.later then
        list[row] = nil
      end
    end
  end
end
M.check_periods = check_periods

---Whether a table has rows whose PERIOD keys are to be checked at COMMIT still.
---@param session table
---@param schema string
---@param name string
---@return boolean
function M.pending_periods(session, schema, name)
  for _, e in pairs(session.fk_periods or {}) do
    local l = e.l
    if l.schema == schema and (l.cdef.name == name or l.pdef.name == name) then
      return true
    end
  end
  return false
end

-- Whether a child row's key is a violation: not NULL, and no parent row has it.
local function orphan(l, row)
  if l.period then
    return uncovered(l, row)
  elseif partial.is(l) then
    return partial.orphan(l, row)
  end
  local k = parent_probe(l, row)
  if k == "null" then
    return false
  end
  return k == nil or not parent_has(l, k)
end

-- The child rows of a parent row (but skip), in the table's order; those of subtables after them
-- (of: { [row] = the member of the family it is of }).
local function children(l, prow, skip)
  local k = index.key(l.ix, prow)
  local out = {}
  for _, pcid in ipairs(l.pcids) do
    if prow[pcid] == NULL then
      k = nil -- no child row has it (a NULLS NOT DISTINCT key)
    end
  end
  if not k then
    return out
  end
  local cand = l.cst.rows
  local cix = l.cix
  if cix and (cix.ordered or #cix.cols == #l.ccids) then
    local vals = {}
    for j, pcid in ipairs(l.pcids) do
      vals[j] = prow[pcid]
    end
    cand = index.find(l.cst, cix, vals)
  end
  if l.csts then
    out.of = {}
    for i, c in ipairs(l.csts) do
      local dead = c.st.dead
      for _, r in ipairs(i == 1 and cand or c.st.rows) do
        if r ~= skip and not (dead and dead[r]) then
          if parent_probe(l, c.read and c.read(r) or r) == k then
            out[#out + 1], out.of[r] = r, c.m
          end
        end
      end
    end
    return out
  end
  local dead = l.cst.dead -- rows of a DELETE still in the list (databases.mark_dead)
  for _, r in ipairs(cand) do
    if r ~= skip and not (dead and dead[r]) and parent_probe(l, r) == k then
      out[#out + 1] = r
    end
  end
  return out
end
M.children = children

-- Whether a row's key in a link's parent index is that of another.
local function same_key(l, a, b)
  return index.key(l.ix, a) == index.key(l.ix, b)
end

local function same_values(cids, a, b)
  for _, cid in ipairs(cids) do
    if T.compare(a[cid], b[cid]) ~= 0 or (a[cid] == NULL) ~= (b[cid] == NULL) then
      return false
    end
  end
  return true
end

local function same_child_key(l, a, b)
  return same_values(l.ccids, a, b)
end

-- A plan's rows as a link's child table, or its parent, has them.
local function as_child(l, row, other)
  if l.cfam or l.pfam then
    anew(l)
  end
  if l.cread then
    return l.cread(row), other and l.cread(other)
  end
  return row, other
end

local function as_parent(l, row, other)
  if l.cfam or l.pfam then
    anew(l)
  end
  if l.pread then
    return l.pread(row), other and l.pread(other)
  end
  return row, other
end

---A row going (deleted, or the old row of an UPDATE: new), while it is still in the table.
---@param fp table M.plan's
---@param row table
---@param new table? an UPDATE's new row
function M.removing(fp, row, new)
  local session = fp.session ---@type table
  local own, new_own = row, new
  for _, l in ipairs(fp.child) do
    row, new = as_child(l, own, new_own)
    local moved = l.period or new and not l.own and same_child_key(l, row, new)
    if not moved and count(session, l) > 0 and orphan(l, row) then
      bump(session, l, -1)
    end
  end
  for _, l in ipairs(fp.parent) do
    row, new = as_parent(l, own, new_own)
    if l.period then
      note_period(session, l, nil, row)
    elseif partial.is(l) then
      bump(session, l, partial.only(l, row, new))
    elseif not (new and same_key(l, row, new)) then
      bump(session, l, #children(l, row, own))
    end
  end
end

---A row come (inserted, or the new row of an UPDATE: old), in the table now.
---@param fp table M.plan's
---@param row table
---@param old table? an UPDATE's old row
function M.added(fp, row, old)
  local session = fp.session
  local own, old_own = row, old
  for _, l in ipairs(fp.child) do
    row, old = as_child(l, own, old_own)
    local moved = l.period or old and not l.own and same_child_key(l, old, row)
    if l.period then
      note_period(session, l, row)
    end
    if not moved and orphan(l, row) then
      bump(session, l, 1)
    end
    if
      fp.shared
      and not l.period
      and partial.is(l)
      and not (old and same_child_key(l, old, row))
    then
      partial.wrote_child(fp.marks, l, row)
    end
  end
  for _, l in ipairs(fp.parent) do
    row, old = as_parent(l, own, old_own)
    -- (of a PERIOD key one more parent row breaks nothing: an old one's times are removing's)
    if not l.period and partial.is(l) then
      if count(session, l) > 0 then
        bump(session, l, -partial.only(l, row, old))
      end
      if old or fp.shared then
        partial.wrote_parent(fp.marks, l, row, old)
      end
    elseif not l.period and not (old and same_key(l, row, old)) and count(session, l) > 0 then
      bump(session, l, -#children(l, row, own))
    end
  end
end

-- Actions --------------------------------------------------------------------------------

-- SET DEFAULT's value of a child column: its DEFAULT (M.apply's).
M.DEFAULT = setmetatable({}, {
  __tostring = function()
    return "DEFAULT"
  end,
})

-- An action on no row: only the child's triggers FOR EACH STATEMENT fire.
local function act_on_none(session, l, action, new)
  local trigger = require("flatql.trigger")
  local event = action == "cascade" and not new and "delete" or "update"
  local members = l.cfam and l.cfam.members or l.csts or { { def = l.cdef } }
  for _, c in ipairs(members) do -- (the child's subtables' too)
    local def, places = (c.m or c).def, (c.m or c).places
    local cids = {}
    for j, cid in ipairs(l.ccids) do
      cids[j] = places and places[cid] or cid
    end
    trigger.begin(session, trigger.of(session, l.schema, def), event, def, cids)
  end
end

-- An action on child rows, of a table and its subtables (of: children's): in each table on its own.
-- M.apply's vals and marks.
local function act(session, l, kids, of, vals, marks)
  local nest = require("flatql.trigger").nest
  if not of then
    return nest(session, M.apply, session, l, kids, vals, marks)
  end
  local by, order = {}, {}
  for _, row in ipairs(kids) do
    local m = of[row]
    if not by[m] then
      by[m], order[#order + 1] = {}, m
    end
    table.insert(by[m], row)
  end
  for _, m in ipairs(order) do
    local ccids = {}
    for j, cid in ipairs(l.ccids) do
      ccids[j] = m.places[cid]
    end
    local one = setmetatable({ cdef = m.def, ccids = ccids }, { __index = l })
    nest(session, M.apply, session, one, by[m], vals, marks)
  end
end

-- The action of a MATCH PARTIAL key (partial.unique's rows; 9075-2 15.17 GR 9 b, 10 b): an
-- update changes only the columns whose value did and that are not NULL in the child row.
local function act_in_part(fp, l, action, old, new)
  local session = fp.session
  local groups = partial.unique(fp.marks, l, old, new, action == "restrict")
  local kids, set = {}, {}
  for _, g in pairs(groups) do
    for _, row in ipairs(g.rows) do
      kids[#kids + 1] = row
    end
    for j in pairs(g.set) do
      set[j] = true
    end
    if new and action == "cascade" and g.to.differ then
      partial.differ(l)
    end
  end
  if action == "restrict" then
    if kids[1] and not session.defer_fks then
      constraint.fail({ def = l.cdef, item = l.fk }, "FOREIGN KEY constraint failed")
    end
    return
  elseif not kids[1] then
    return act_on_none(session, l, action, new)
  end
  index.table_order(l.cst, kids)
  local js, ccids = {}, {}
  for j, ccid in ipairs(l.ccids) do
    if set[j] or not new then
      js[#js + 1], ccids[#ccids + 1] = j, ccid
    end
  end
  local vals
  if action ~= "cascade" or new then
    function vals(row)
      local g = groups[partial.of_child(l, row)]
      local out = {}
      for k, j in ipairs(js) do
        local ccid = ccids[k]
        if new and not g.set[j] then
          out[k] = row[ccid]
        elseif action == "cascade" then
          out[k] = new[l.pcids[j]]
        elseif action == "set default" and not l.cdef.columns[ccid].generated then
          out[k] = M.DEFAULT
        else
          out[k] = NULL
        end
      end
      return out
    end
  end
  local part = setmetatable({ ccids = ccids }, { __index = l })
  if not l.cfam then
    return act(session, part, kids, nil, vals, fp.marks)
  end
  -- The rows of the family's store: those of its tables.
  local rows, of, shown = {}, {}, {}
  for i, r in ipairs(kids) do
    local at = l.cfam.of[r]
    rows[i], of[at.row], shown[at.row] = at.row, at.m, r
  end
  act_on_none(session, part, action, new)
  local values = vals
    and function(row)
      return vals(shown[row] or l.cfam.shown(of[row], row))
    end
  act(session, part, rows, of, values, fp.marks)
end

-- Whether a child row has a time of a parent row's key that the row no longer has. portion: a
-- statement's FOR PORTION OF (executor.lua), outside which no time goes: rows are left over there.
local function needed_period(l, old, new, portion)
  local c, p = l.period.child, l.period.parent
  if portion then
    local cut = {}
    for i, v in ipairs(old) do
      cut[i] = v
    end
    if T.compare(cut[p.from], portion.start) < 0 then
      cut[p.from] = portion.start
    end
    if T.compare(cut[p.to], portion.stop) > 0 then
      cut[p.to] = portion.stop
    end
    old = cut
  end
  local kept = new and not partial.is(l) and same_key(l, old, new)
  local period = require("flatql.period")
  local part = partial.is(l)
  for _, r in ipairs(part and l.cst.rows or children(l, old, nil)) do
    local bits, key
    if part then
      bits, key = partial.of_child(l, r)
    end
    if not part or bits and key and partial.of_parent(l, bits, old) == key then
      local s, e = r[c.from], r[c.to]
      local gone = T.compare(old[p.from], e) < 0 and T.compare(old[p.to], s) > 0
      if gone and kept then
        -- The times of both rows, still in the new one?
        s = T.compare(s, old[p.from]) < 0 and old[p.from] or s
        e = T.compare(e, old[p.to]) > 0 and old[p.to] or e
        gone = not period.covered(p, { new }, s, e)
      end
      if gone then
        return true
      end
    end
  end
  return false
end

---The actions of a parent row deleted (new nil) or updated, once it is written (fkey.c
---sqlite3FkActions: before the statement's AFTER triggers): on the child rows children()
---finds, the very rows the counting sees (fkActionTrigger's programs compare parent and
---child keys with SQL's =, which SQLite 3.54.1 makes miss a child key of another type:
---fkey8.test's later cases). M.apply (the executor's) writes them as a DELETE or an UPDATE
---(ABORT) of the child table would, its triggers and foreign keys too.
---@param fp table M.plan's
---@param old table
---@param new table?
function M.actions(fp, old, new)
  local session = fp.session
  local own, new_own = old, new
  for _, l in ipairs(fp.parent) do
    old, new = as_parent(l, own, new_own)
    local action = l.fk.on_delete
    if new then
      action = l.fk.on_update -- none: NO ACTION
    end
    if l.period then
      -- RESTRICT (15.17 GR 9 a iv): no row may need what it had, even until COMMIT.
      if action and needed_period(l, old, new, fp.portion) then
        constraint.fail({ def = l.cdef, item = l.fk }, "FOREIGN KEY constraint failed")
      end
    elseif action and partial.is(l) then
      if not (new and same_values(l.pcids, old, new)) then
        act_in_part(fp, l, action, old, new)
      end
    elseif action and not (new and same_key(l, old, new)) then
      if action == "restrict" then
        if not session.defer_fks and children(l, old, nil)[1] then
          constraint.fail({ def = l.cdef, item = l.fk }, "FOREIGN KEY constraint failed")
        end
      else
        local kids = children(l, old, nil)
        if kids[1] then
          local vals
          if action ~= "cascade" or new then
            vals = {}
            for j, ccid in ipairs(l.ccids) do
              if action == "cascade" then
                vals[j] = new and new[l.pcids[j]]
              elseif action == "set default" and not l.cdef.columns[ccid].generated then
                vals[j] = M.DEFAULT
              else
                vals[j] = NULL
              end
            end
          end
          if kids.of then
            act_on_none(session, l, action, new)
          end
          act(session, l, kids, kids.of, vals)
        else
          act_on_none(session, l, action, new)
        end
      end
    end
  end
end

---Whether a plan has actions (its writes then go one row at a time).
---@param fp table?
---@return boolean
function M.acts(fp)
  return fp ~= nil and fp.parent[1] ~= nil
end

---Raise when violations are counted: the statement's (vdbe.c OP_FkCheck), the
---transaction's (sqlite3VdbeCheckFk at COMMIT).
---@param session table
---@param stmt boolean
---@param txn boolean
function M.check(session, stmt, txn)
  if session.fk_periods then
    check_periods(session, txn)
  end
  local now = stmt and (session.fk_stmt or 0) > 0
  if now or (txn and (session.fk_deferred or 0) > 0) then
    constraint.fail({ fkey = now and "immediate" or "any" }, "FOREIGN KEY constraint failed")
  end
end

-- A table's rows, and of its subtables' what it shows.
local function all_rows(session, schema, def, st)
  local fam = require("flatql.subtable").family(session, schema, def, st)
  return fam and fam.rows() or st.rows
end

---The foreign key a failed check is about, for its error (constraint.lua): the first, of
---those whose violations were counted since the transaction began, with a row without parent.
---@param session table
---@param which string "immediate": not one still deferred; "any"
---@return flatql.About?
function M.violated(session, which)
  for _, l in ipairs(session.fk_counted or {}) do
    local ok, about = pcall(function()
      local _, def, st = session.dbs:find(l.schema, l.cdef.name)
      for _, now in ipairs(links(session, l.schema, def) or {}) do
        if
          now.fk.row == l.fk.row
          and not now.err
          and (which == "any" or not deferred(session, now))
        then
          local bound = bind(session, now)
          for _, row in ipairs(all_rows(session, l.schema, def, st)) do
            if orphan(bound, row) then
              return { def = def, item = now.fk }
            end
          end
        end
      end
    end)
    if ok and about then
      return about
    end
  end
  return nil
end

---ALTER TABLE ... ADD FOREIGN KEY: the parent and its key must be there and every row
---have its parent row (as PostgreSQL's ATAddForeignKeyConstraint and its check of the
---rows), when the session checks foreign keys.
---@param session table
---@param schema string
---@param def table with the key
---@param fk table one of def.fkeys
function M.check_added(session, schema, def, fk)
  if not M.enabled(session) then
    return
  end
  for _, l in ipairs(links(session, schema, def) or {}) do
    if l.fk == fk then
      if l.err then
        error(l.err, 0)
      end
      local bound = bind(session, l)
      local _, _, st = session.dbs:find(schema, def.name)
      for _, row in ipairs(all_rows(session, schema, def, st)) do
        if orphan(bound, row) then
          constraint.fail({ def = def, item = fk }, "FOREIGN KEY constraint failed")
        end
      end
    end
  end
end

-- PRAGMA foreign_key_list and foreign_key_check -------------------------------------------

local ACTION_NAMES = {
  ["set null"] = "SET NULL",
  ["set default"] = "SET DEFAULT",
  cascade = "CASCADE",
  restrict = "RESTRICT",
}

---PRAGMA foreign_key_list(t) (pragma.c): id, seq, table, from, to, on_update, on_delete,
---match; the latest key first (id 0), as SQLite lists them.
---@param def table
---@return table
function M.list(def)
  local rows = {}
  local fks = def.fkeys or {}
  for id = 0, #fks - 1 do
    local fk = fks[#fks - id]
    local names, refs = fk.names, fk.ref_columns
    if fk.period then -- its periods, after its columns
      names, refs = { unpack(names) }, { unpack(refs or {}) }
      names[#names + 1], refs[#refs + 1] = fk.period, fk.ref_period
    end
    for seq, name in ipairs(names) do
      rows[#rows + 1] = {
        id,
        seq - 1,
        fk.table,
        name,
        refs and refs[seq] or NULL,
        ACTION_NAMES[fk.on_update or ""] or "NO ACTION",
        ACTION_NAMES[fk.on_delete or ""] or "NO ACTION",
        fk.match and fk.match:upper() or "NONE",
      }
    end
  end
  return {
    names = { "id", "seq", "table", "from", "to", "on_update", "on_delete", "match" },
    rows = rows,
  }
end

---PRAGMA foreign_key_check [(t)] (pragma.c): the child rows with no parent (table, rowid:
---the INTEGER PRIMARY KEY's value, else the row's position, parent, fkid). Raises when a
---key's parent is missing or has no parent key, as SQLite's.
---@param session table
---@param schema string
---@param defs table[]? the tables to check (nil: the database's with foreign keys)
---@return table
function M.check_rows(session, schema, defs)
  if not defs then
    defs = {}
    local cat, sc = catalog_of(session.dbs, schema)
    local has = {}
    for _, row in ipairs(cat.rows.constraints) do
      if row[1] == sc and row[4] == "f" then
        has[lower(row[2])] = true
      end
    end
    for _, row in ipairs(cat.rows.tables) do
      if row[1] == sc and row[3] == "table" and has[lower(row[2])] then
        defs[#defs + 1] = select(2, session.dbs:find(schema, row[2]))
      end
    end
  end
  local rows = {}
  for _, def in ipairs(defs) do
    local fks = def.fkeys or {}
    local ls = {}
    local child = links(session, schema, def) or {}
    for i, fk in ipairs(fks) do
      for _, l in ipairs(child) do
        if l.fk == fk then
          if l.err and not l.missing then
            error(l.err, 0)
          end
          -- no parent table: each key without NULL is a violation (pragma.c), and one
          -- NULL in part of MATCH FULL or PARTIAL
          ls[i] = l.missing and l or bind(session, l)
        end
      end
    end
    if next(ls) then
      local _, _, st = session.dbs:find(schema, def.name)
      local fam = require("flatql.subtable").family(session, schema, def, st)
      for _, m in ipairs(fam and fam.members or { { def = def, st = st } }) do
        for pos, own in ipairs(m.st.rows) do -- (a subtable's rows, as def's)
          local row = fam and fam.shown(m, own) or own
          for i = #fks, 1, -1 do
            local l = ls[i] -- none of a key NOT ENFORCED
            local bad
            if not l then
              bad = false
            elseif l.missing then
              local nulls = 0
              for _, cid in ipairs(l.ccids) do
                nulls = nulls + (row[cid] == NULL and 1 or 0)
              end
              local strict = l.fk.match == "partial" or l.fk.match == "full"
              bad = nulls == 0 or strict and nulls < #l.ccids
            else
              bad = orphan(l, row)
            end
            if bad then
              local id = m.def.without_rowid and NULL or m.def.rowid and own[m.def.rowid] or pos
              rows[#rows + 1] = { m.def.name, id, l.fk.table, #fks - i }
            end
          end
        end
      end
    end
  end
  return { names = { "table", "rowid", "parent", "fkid" }, rows = rows }
end

return M
