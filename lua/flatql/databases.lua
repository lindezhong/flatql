-- The databases of a session (ARCHITECTURE.md#opening-a-database): main, temp and the
-- `flatql` metadata database, which table a name means (temp first, then the current
-- database, as SQLite), and each table's rows with the hash indexes of its PRIMARY KEY and
-- UNIQUE constraints (design 14.4). Milestone 3: in memory only; directories and files
-- come with storage (milestone 6).
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")

local NULL = T.NULL
local lower = catalog.lower

local Dbs = {}
Dbs.__index = Dbs

---The databases of a new :memory: session.
---@param realm table for collations
function M.new(realm)
  return setmetatable({
    catalog = catalog.new(),
    realm = realm,
    stores = {},
    current = "main",
    names = { "main", "temp", "flatql" },
  }, Dbs)
end

---The name of a database as the session knows it, or nil.
---@param name string
---@return string?
function Dbs:database(name)
  local l = lower(name)
  for _, n in ipairs(self.names) do
    if n == l then
      return n
    end
  end
  return nil
end

---A database by name, raising when there is none.
function Dbs:need_database(name)
  local d = self:database(name)
  if not d then
    E.raise("ERROR", "unknown database %s", name)
  end
  return d
end

---Make a database the current one (USE).
function Dbs:use(name)
  local d = self:database(name)
  if not d then
    E.raise("ERROR", "no such database: %s", name)
  end
  self.current = d
end

-- A table's rows and indexes.
local function new_store(self, def)
  local s = { def = def, rows = {}, idx = {} }
  for i, ix in ipairs(def.indexes) do
    local keyfns, labels = {}, {}
    for n, cid in ipairs(ix.cols) do
      local coll = ix.colls[n]
      if coll and lower(coll) ~= "binary" then
        keyfns[n] = self.realm:collation(coll).key
      end
      labels[n] = def.name .. "." .. def.columns[cid].name
    end
    s.idx[i] = { cols = ix.cols, keyfns = keyfns, map = {}, label = table.concat(labels, ", ") }
  end
  return s
end

---The table a name means: its schema, definition and store. With no schema: temp, then
---the current database.
---@param schema string?
---@param name string
---@return string schema, table def, table store
function Dbs:find(schema, name)
  local schemas
  if schema then
    local d = self:database(schema)
    if not d then
      E.raise("ERROR", "no such table: %s.%s", schema, name)
    end
    schemas = { d }
  else
    schemas = { "temp", self.current }
  end
  for _, sc in ipairs(schemas) do
    if sc == "flatql" then
      local def = catalog.system_def(name)
      if def then
        return sc, def, { def = def, rows = self.catalog.rows[def.name], idx = {}, readonly = true }
      end
    else
      local def = self.catalog:def(sc, name)
      if def then
        local key = sc .. "\0" .. lower(name)
        local st = self.stores[key]
        if not st or st.def ~= def then
          local rows = st and st.rows
          st = new_store(self, def)
          if rows then
            st.rows = rows
            M.reindex(st)
          end
          self.stores[key] = st
        end
        return sc, def, st
      end
    end
  end
  if schema then
    E.raise("ERROR", "no such table: %s.%s", schema, name)
  end
  ---@diagnostic disable-next-line: missing-return (E.raise does not return)
  E.raise("ERROR", "no such table: %s", name)
end

---Whether a schema has a table of that name.
function Dbs:exists(schema, name)
  if schema == "flatql" then
    return catalog.system_def(name) ~= nil
  end
  return self.catalog:def(schema, name) ~= nil
end

---Forget a table's rows (DROP TABLE); returns the undo.
function Dbs:drop_store(schema, name)
  local key = schema .. "\0" .. lower(name)
  local st = self.stores[key]
  self.stores[key] = nil
  return function()
    self.stores[key] = st
  end
end

-- Indexes ----------------------------------------------------------------------------

---The key of a row in an index, nil when a key column is NULL (NULLs are distinct in a
---UNIQUE index, nullinunique.html).
function M.key(ix, row)
  local vals = {}
  for n, cid in ipairs(ix.cols) do
    local v = row[cid]
    if v == NULL then
      return nil
    end
    vals[n] = v
  end
  return T.tuple_key(vals, #ix.cols, ix.keyfns)
end

---Check that a row fits every index of a store (raises CONSTRAINT), then add it.
function M.add_keys(st, row)
  local keys = {}
  for i, ix in ipairs(st.idx) do
    local k = M.key(ix, row)
    if k ~= nil and ix.map[k] ~= nil then
      E.raise("CONSTRAINT", "UNIQUE constraint failed: %s", ix.label)
    end
    keys[i] = k
  end
  for i, ix in ipairs(st.idx) do
    if keys[i] ~= nil then
      ix.map[keys[i]] = row
    end
  end
end

---Remove a row from every index of a store.
function M.remove_keys(st, row)
  for _, ix in ipairs(st.idx) do
    local k = M.key(ix, row)
    if k ~= nil and ix.map[k] == row then
      ix.map[k] = nil
    end
  end
end

---Rebuild the indexes of a store from its rows.
function M.reindex(st)
  for _, ix in ipairs(st.idx) do
    ix.map = {}
  end
  for _, row in ipairs(st.rows) do
    M.add_keys(st, row)
  end
end

return M
