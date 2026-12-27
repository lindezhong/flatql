-- Subtables (the standard's S081; 9075-2 4.15.9, 11.3): CREATE TABLE students OF student UNDER
-- people. Each table has its own rows, with all its columns, in its own file; the rows of a
-- supertable are its own and those of its subtables, of which it shows its own columns (the
-- standard's superrows).
--
-- A family is what a statement on a supertable without ONLY reads: a store like a table's, with
-- its indexes, whose rows are made of the rows of the table and of all its subtables (the
-- members). It is kept with the table's own store and made again when a member was written; a row
-- not changed keeps its row there, so that a cursor's place holds. Nothing writes a family: an
-- UPDATE, a DELETE or a MERGE picks rows of it, and each is written in the table it is of
-- (executor.lua).
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local index = require("flatql.index")

local NULL = T.NULL
local lower = catalog.lower
local M = {}

local UNDER = 13 -- the place in a row of flatql.tables
-- (a family's row holds the member's, never the other way round: both go when it does)
local WEAK, WEAKER = { __mode = "k" }, { __mode = "kv" }

---The rows of flatql.tables of a table's direct subtables, in the order they were made.
---@param cat table the catalog
---@param sc string
---@param name string
---@return table[]
function M.direct(cat, sc, name)
  local out, key = {}, lower(name)
  for _, r in ipairs(cat.rows.tables) do
    if r[1] == sc and type(r[UNDER]) == "string" and lower(r[UNDER]) == key then
      out[#out + 1] = r
    end
  end
  return out
end

---The rows of flatql.tables of all its proper subtables, each before its own.
---@param cat table
---@param sc string
---@param name string
---@return table[]
function M.proper(cat, sc, name)
  local out, seen = {}, { [lower(name)] = true } -- (a file written by hand may go in a circle)
  local at = name ---@type string?
  local i = 0
  while at do
    for _, r in ipairs(M.direct(cat, sc, at)) do
      if not seen[lower(r[2])] then
        seen[lower(r[2])], out[#out + 1] = true, r
      end
    end
    i = i + 1
    at = out[i] and out[i][2]
  end
  return out
end

---The definition of the table a subtable is under, else nil.
---@param cat table
---@param def table
---@return table?
function M.super(cat, def)
  return def.under and cat:def(def.schema, def.under) or nil
end

---The maximal supertable of a table: itself without one.
---@param cat table
---@param def table
---@return table
function M.root(cat, def)
  local up, seen = M.super(cat, def), {}
  while up and not seen[up] do
    seen[up] = true
    def, up = up, M.super(cat, up)
  end
  return def
end

-- The columns of a member that are the family's, by the family's numbers. (By name: ALTER TYPE ...
-- CASCADE puts new columns last.)
local function places(def, member)
  local out = {}
  for i, c in ipairs(def.columns) do
    -- (false while ALTER TYPE ... CASCADE has changed one of the tables and not the other yet)
    out[i] = member.by_name[lower(c.name)] or false
  end
  return out
end

local function value(row, k)
  if k then
    return row[k]
  end
  return NULL
end

-- A family's row for one of a member, the same as long as that one is.
local function shown(fam, m, row)
  local r = m.made[row]
  if not r then
    r = {}
    for i, k in ipairs(m.places) do
      r[i] = value(row, k)
    end
    m.made[row] = r
    fam.of[r] = { m = m, row = row }
  end
  return r
end

-- Make a family's rows and indexes again if a member was written, or a write undone.
local function refresh(fam)
  local key = { fam.journal.undone or 0 } ---@type any[]
  for _, m in ipairs(fam.members) do
    -- (its rows are others once it is read to be written: Dbs:materialize)
    key[#key + 1], key[#key + 2] = m.st.writes or 0, m.st.was or false
  end
  local same = fam.key and #fam.key == #key
  for i, v in ipairs(key) do
    same = same and fam.key[i] == v
  end
  if same then
    return fam.store.rows
  end
  local rows = {}
  for _, m in ipairs(fam.members) do
    local dead = m.st.dead
    for _, row in ipairs(m.st.rows) do
      if not (dead and dead[row]) then
        rows[#rows + 1] = shown(fam, m, row)
      end
    end
  end
  local st = fam.store
  st.rows, st.writes = rows, (st.writes or 0) + 1
  index.reindex(st)
  fam.key = key
  return rows
end

---What a statement on a table reads with its subtables, nil when it has none.
---@param session table
---@param schema string the session's name of the table's
---@param def table
---@param st table its store
---@return table? family { def, store, members, of = { [row] = { m, row } }, rows(), shown(m, row) }
function M.family(session, schema, def, st)
  if not def.of_type then
    return nil
  end
  local d, sc = session.dbs:unit_of(schema)
  local subs = M.proper(d.catalog, sc, def.name)
  if not subs[1] then
    return nil
  end
  local members = { { schema = schema, def = def, st = st } } ---@type table[]
  for i, r in ipairs(subs) do
    local _, mdef, mst = session.dbs:find(schema, r[2])
    members[i + 1] = { schema = schema, def = mdef, st = mst }
  end
  local fam = st.family
  local same = fam and fam.base == def and #fam.members == #members
  for i, m in ipairs(members) do
    same = same and fam.members[i].st == m.st and fam.members[i].def == m.def
  end
  if not same then
    -- Its indexes find rows, a key may be there more than once.
    local plain = {}
    for i, ix in ipairs(def.indexes) do
      plain[i] = setmetatable({ unique = false, deferrable = false }, { __index = ix })
    end
    fam = {
      base = def,
      def = setmetatable({ rowid = false }, { __index = def }),
      members = members,
      journal = session.journal,
      of = setmetatable({}, WEAK), -- the member and its row, by the family's row
    }
    for _, m in ipairs(members) do
      m.places, m.made = places(def, m.def), setmetatable({}, WEAKER)
    end
    local idef = setmetatable({ indexes = plain, under = false }, { __index = fam.def })
    local planner = require("flatql.planner")
    fam.store = { rows = {}, def = fam.def, writes = 0 }
    fam.store.idx = index.build(session.realm, idef, nil, function(text, what)
      return planner.index_expr(session, def, text, what).f
    end)
    fam.def.family = fam -- (for a cursor)
    fam.rows = function()
      return refresh(fam)
    end
    fam.shown = function(m, row)
      return shown(fam, m, row)
    end
    st.family = fam
  end
  refresh(fam)
  return fam
end

---The rows a statement picked of a family, by member: { m, rows, vals? }, those with rows, in the
---family's order.
---@param fam table
---@param found table { rows, vals? }
---@return table[]
function M.split(fam, found)
  local by, out = {}, {}
  for _, r in ipairs(found.rows) do
    local at = fam.of[r]
    local x = by[at.m]
    if not x then
      x = { m = at.m, rows = {}, vals = found.vals and {} or nil }
      by[at.m] = x
    end
    x.rows[#x.rows + 1] = at.row
    if found.vals then
      x.vals[at.row] = found.vals[r]
    end
  end
  for _, m in ipairs(fam.members) do
    out[#out + 1] = by[m]
  end
  return out
end

---What reads a member's row as the supertable's.
---@param m table a member of a family
---@return fun(row: table): table
function M.reader(m)
  return function(row)
    local r = {}
    for i, k in ipairs(m.places) do
      r[i] = value(row, k)
    end
    return r
  end
end

---A RETURNING of the supertable for the rows of a member.
---@param ret table planner.returning's
---@param m table
---@return table
function M.returning(ret, m)
  local read = M.reader(m)
  return setmetatable({
    values = function(row)
      return ret.values(read(row))
    end,
  }, { __index = ret })
end

---The member of a family a reference's row is in, and that row; nil when there is none.
---@param fam table
---@param oid any
---@return table? member
---@return table? row
function M.find(fam, oid)
  if oid == NULL then
    return nil
  end
  if not fam.by_oid or fam.by_key ~= fam.key or fam.by_rows ~= fam.rows() then
    local by = {}
    for _, r in ipairs(fam.rows()) do
      by[r[1]] = by[r[1]] or r
    end
    fam.by_oid, fam.by_key, fam.by_rows = by, fam.key, fam.store.rows
  end
  local at = fam.of[fam.by_oid[oid]]
  return at and at.m, at and at.row
end

---Refuse what CREATE TABLE ... UNDER may not say, and give the supertable (11.3 SR 11 d).
---@param session table
---@param s table the statement: name, of, ref
---@param d table
---@param sc string
---@param dom table its type
---@return table def the direct supertable
function M.above(session, s, d, sc, dom)
  local under = s.of.under
  if under.schema then
    local ud, usc = session.dbs:unit_of(session.dbs:need_database(under.schema))
    if ud ~= d or usc ~= sc then
      E.raise("ERROR", "table %s is not of the schema of its supertable %s", s.name, under.name)
    end
  end
  local up = d.catalog:def(sc, under.name)
  local view = s.kind == "create_view"
  if not up then
    E.raise("ERROR", "no such %s: %s", view and "view" or "table", under.name)
  elseif view and not (up.view and up.of_type) then -- (11.32 SR 21 i)
    E.raise("ERROR", "%s is no view of a type", up.name)
  elseif s.ref then
    E.raise("ERROR", "subtable %s has the self-referencing column of its supertable", s.name)
  elseif s.primary_key then
    E.raise("ERROR", "subtable %s cannot have a PRIMARY KEY", s.name)
  elseif not up.of_type or up.view and not view then
    E.raise("ERROR", "table %s is no typed table", up.name)
  elseif not require("flatql.reference").self_column(up) then
    E.raise("ERROR", "table %s has no self-referencing column: it has no subtables", up.name)
  end
  local above = d.catalog:domain(sc, up.of_type)
  if not above or not dom.super or dom.super.key ~= above.key then
    E.raise("ERROR", "type %s is no direct subtype of %s", dom.name, up.of_type)
  end
  local root = M.root(d.catalog, up)
  for _, r in ipairs(M.proper(d.catalog, sc, root.name)) do
    local other = d.catalog:domain(sc, r[12])
    if other and other.key == dom.key and lower(r[2]) ~= lower(s.name) then
      E.raise("ERROR", "the family of table %s has a table of type %s: %s", up.name, dom.name, r[2])
    end
  end
  return up
end

---A row of flatql.tables with the name of its supertable changed, or nil: it is not under it.
---@param row table
---@param sc string
---@param old string
---@return boolean
function M.is_under(row, sc, old)
  return row[1] == sc and type(row[UNDER]) == "string" and lower(row[UNDER]) == lower(old)
end

M.UNDER = UNDER

return M
