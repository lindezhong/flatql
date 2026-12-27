-- What holds of a table's rows because they are its supertables' too (the standard's S081; 9075-2
-- 4.15.9: a row of a subtable has a superrow in each of its supertables): the supertables' NOT
-- NULLs, CHECKs and keys, and, for fkey.lua and trigger.lua, their foreign keys and triggers.
--
-- A key of a supertable is unique over all its subtables. Each of them has an index of its own rows
-- for it (M.indexes, made by index.build after the table's own), so that a key is looked up once in
-- each table of the family (M.peers).
local E = require("flatql.error")
local T = require("flatql.types")
local constraint = require("flatql.constraint")
local index = require("flatql.index")
local subtable = require("flatql.subtable")

local NULL = T.NULL
local lower = string.lower
local M = {}

---@class flatql.Above
---@field def table the supertable
---@field places (integer|false)[] its columns' numbers in the subtable
---@field to table<integer, integer> the subtable's columns' numbers in it
---@field read fun(row: table): table a row of the subtable as the supertable's

---The proper supertables of a table, the nearest first (kept with its definition: a change of any
---makes them all again).
---@param def table
---@return flatql.Above[]
function M.above(def)
  if def.supers then
    return def.supers
  end
  local out, seen = {}, { [def] = true } -- (a file written by hand may go in a circle)
  local up = def.under and def.above() or nil
  while up and not seen[up] do
    seen[up] = true
    local places, to = {}, {}
    for i, c in ipairs(up.columns) do
      places[i] = def.by_name[lower(c.name)] or false
      if places[i] then
        to[places[i]] = i
      end
    end
    out[#out + 1] = {
      def = up,
      places = places,
      to = to,
      read = subtable.reader({ places = places }),
    }
    up = up.under and up.above() or nil
  end
  def.supers = out
  return out
end

-- Whether an index is of the self-referencing column alone. (That of the maximal supertable is
-- unique over the family, those of the others say no more.)
local function of_self(def, d)
  return #d.cols == 1 and d.cols[1] == 1 and def.columns[1].self_ref == true
end

---The keys of a table's supertables, as indexes of its own rows (index.build's definitions): over =
---{ def, n }, the supertable and the place among its indexes.
---@param def table
---@return table[]
function M.indexes(def)
  local out = {}
  for _, up in ipairs(def.under and M.above(def) or {}) do
    for n, d in ipairs(up.def.indexes) do
      if d.unique ~= false and not (up.def.under and of_self(up.def, d)) then
        local cols, whole = {}, true
        for i, cid in ipairs(d.cols) do
          cols[i] = cid and up.places[cid]
          whole = whole and (cols[i] ~= false or cid == false)
        end
        if whole then -- (else ALTER TYPE ... CASCADE is on its way through the family)
          out[#out + 1] = setmetatable({
            cols = cols,
            over = { def = up.def, n = n },
          }, { __index = d })
        end
      end
    end
  end
  return out
end

-- The place of a table's index n among those of the store of one of its subtables.
local function place_of(st, top, n)
  for i, ix in ipairs(st.idx) do
    if ix.over and ix.over.n == n and ix.over.def.name == top.name then
      return i
    end
  end
  return nil
end

-- A table and its proper subtables: { schema, def, st }, st found now.
local function family(session, schema, top)
  local d, sc = session.dbs:unit_of(schema)
  local out = {}
  local _, def, st = session.dbs:find(schema, top.name)
  out[1] = { schema = schema, def = def, st = st }
  for _, r in ipairs(subtable.proper(d.catalog, sc, top.name)) do
    _, def, st = session.dbs:find(schema, r[2])
    out[#out + 1] = { schema = schema, def = def, st = st }
  end
  return out
end
M.family = family

---The place of a supertable's index n in the store of one of its subtables.
---@param st table
---@param top table
---@param n integer
---@return integer?
function M.place(st, top, n)
  return place_of(st, top, n)
end

---Where the keys of a store's indexes may be too: for each that is unique over other tables, those:
---{ [ix] = { { st, def, at = the place of the index there }... } }; nil when there is none. A
---reference the system generates is no other's: written, it is not looked for, so that two sessions
---may write two tables of a family (all: it is, to check rows).
---@param session table
---@param st table
---@param all boolean?
---@return table<table, table[]>?
function M.peers(session, st, all)
  local def, d = st.def, st.owner
  if not def.of_type or not d or not def.schema then
    return nil
  end
  local schema = session.dbs:name_of(d, def.schema)
  local out, families = nil, {}
  for i, ix in ipairs(st.idx) do
    local top, n = def, i
    if ix.over then
      top, n = ix.over.def, ix.over.n
    end
    local made = not all and of_self(top, top.indexes[n]) and top.columns[1].identity
    if (ix.map or ix.deferrable) and not made then
      families[top.name] = families[top.name] or family(session, schema, top)
      local list = {}
      for _, m in ipairs(families[top.name]) do
        local at = m.st ~= st and (m.def.name == top.name and n or place_of(m.st, top, n))
        if at then
          list[#list + 1] = { st = m.st, def = m.def, at = at }
        end
      end
      if list[1] then
        out = out or {}
        out[ix] = list
      end
    end
  end
  return out
end

---The row another table of the family has with a key, of M.peers' list for its index.
---@param list table[]?
---@param key any
---@return table? row
function M.taken(list, key)
  for _, p in ipairs(list or {}) do
    local map = p.st.idx[p.at].map -- (a store read again to be written has others)
    if map and map[key] then
      return map[key]
    end
  end
  return nil
end

---A store's rows, and for a key unique over other tables theirs, share no key of a UNIQUE index
---(raises CONSTRAINT).
---@param session table
---@param st table
---@param ix table one of its indexes
function M.unique(session, st, ix)
  index.check_unique(st, ix)
  local peers = M.peers(session, st, true)
  local list = peers and peers[ix]
  if not list then
    return
  end
  local seen = {}
  ---@param one table
  ---@param i table
  local function note(one, i)
    for _, row in ipairs(one.rows) do
      local k = not (one.dead and one.dead[row]) and index.key(i, row)
      if k and seen[k] then
        index.duplicate(st, ix)
      elseif k then
        seen[k] = true
      end
    end
  end
  note(st, ix)
  for _, p in
    ipairs(list --[[@as table[] ]])
  do
    note(p.st, p.st.idx[p.at])
  end
end

---The first NOT NULL or CHECK of its supertables that a row breaks: what it is about (constraint.
---lua) and its message; nil when there is none.
---@param session table
---@param def table
---@param row table
---@return flatql.About? about
---@return string? fmt
---@return any a
---@return any b
function M.broken(session, def, row)
  for _, up in ipairs(M.above(def)) do
    local r, udef = up.read(row), up.def
    for cid, col in ipairs(udef.columns) do
      if col.notnull and up.places[cid] and r[cid] == NULL then
        local about = { def = udef, column = cid }
        return about, "NOT NULL constraint failed: %s.%s", udef.name, col.name
      end
    end
    local checks = require("flatql.planner").checks(session, udef)
    if checks then
      local failed, item = checks(r, true)
      if failed then
        return { def = udef, item = item }, "CHECK constraint failed: %s", failed
      end
    end
  end
  return nil
end

---After a constraint was added to a table: the rows of its subtables have it too, and its keys are
---unique over them all (raises CONSTRAINT).
---@param session table
---@param schema string
---@param name string
function M.added(session, schema, name)
  local _, def, st = session.dbs:find(schema, name)
  if not def.of_type or not st then
    return
  end
  local members = family(session, schema, def)
  for i = 2, #members do
    local m = members[i]
    session.dbs:wrote(m.st) -- a CHECK with a subquery is checked at the statement's end
    for _, row in ipairs(m.st.rows) do
      local about, fmt, a, b = M.broken(session, m.def, row)
      if about then
        constraint.fail(about, fmt --[[@as string]], a, b)
      end
    end
  end
  for _, ix in ipairs(members[2] and st.idx or {}) do
    if ix.map or ix.deferrable then
      M.unique(session, st, ix)
    end
  end
end

---What PRAGMA integrity_check says of a table's rows as those of its supertables, and of its keys
---over its subtables.
---@param session table
---@param st table
---@return string[]
function M.faults(session, st)
  local out, def = {}, st.def
  for _, row in ipairs(def.under and st.rows or {}) do
    local about, fmt, a, b = M.broken(session, def, row)
    if about then
      out[#out + 1] = (fmt --[[@as string]]):format(a, b) .. " in " .. def.name
    end
  end
  for _, ix in ipairs(def.of_type and st.idx or {}) do
    if (ix.map or ix.deferrable) and not ix.over then
      local ok, err = pcall(M.unique, session, st, ix)
      if not ok then
        local e = E.is(err) and err --[[@as flatql.Error]]
        if not e or e.code ~= "CONSTRAINT" then
          error(err, 0)
        end
        out[#out + 1] = e.message
      end
    end
  end
  return out
end

return M
