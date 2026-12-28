-- A database copied into another handle's files (the shell's .save), as SQLite's backup and
-- PostgreSQL's pg_dump do: every object of its databases, as the rows of flatql's system tables
-- they are, the values of its sequences, and the tables' rows as they are, so that nothing is
-- computed, checked or fired again.
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")

local NULL = T.NULL
local lower = catalog.lower
local M = {}

-- The system tables whose rows are of a database, its name first, and the column of an object's
-- name in those that say whether there is one of that name already.
local OBJECTS = {
  tables = 2,
  columns = false,
  indexes = false,
  index_columns = false,
  constraints = false,
  periods = false,
  comments = false,
  sequences = 2,
  domains = 2,
  domain_constraints = false,
  routines = 12,
  assertions = 2,
  types = 2,
  collations = 2,
  casts = false,
  xmlschemas = 2,
  character_sets = 2,
  translations = 2,
}

-- The foreign tables of a database, whose rows are their servers', and the triggers on them.
local function left_out(rows, sc, note)
  local out = {}
  for _, r in ipairs(rows.tables) do
    if r[1] == sc and r[3] == "foreign" then
      out[lower(r[2])] = true
      note(r[2])
    end
  end
  for _, r in ipairs(next(out) and rows.tables or {}) do
    if r[1] == sc and r[3] == "trigger" then
      local s = require("flatql.parser").parse(tostring(r[6]))[1]
      if out[lower(s.table)] then
        out[lower(r[2])] = true
      end
    end
  end
  return out
end

-- The rows of a database's objects, put in the other's catalog.
local function put_rows(db, target, sc, note)
  local rows, dst = db.dbs.catalog.rows, target.dbs.catalog
  local gone = left_out(rows, sc, note)
  local list, tables = {}, {}
  for _, t in ipairs(catalog.SYSTEM_NAMES) do
    local name = OBJECTS[t]
    local there = {}
    for _, r in ipairs(name and dst.rows[t] or {}) do
      there[lower(tostring(r[1])) .. "\0" .. lower(tostring(r[name]))] = true
    end
    for _, r in ipairs(name ~= nil and rows[t] or {}) do
      local of = OBJECTS[t] == false and r[2]
        or t == "tables" and r[2]
        or t == "sequences" and r[11]
      if r[1] == sc and not (type(of) == "string" and gone[lower(of)]) then
        if name and there[lower(sc) .. "\0" .. lower(tostring(r[name]))] then
          E.raise("ERROR", "%s already exists", tostring(r[name]))
        end
        local copy = {}
        for k = 1, #catalog.SYSTEM[t] do
          copy[k] = r[k] == nil and NULL or r[k]
        end
        if t == "tables" and (r[3] == "table" or r[3] == "matview") then
          tables[#tables + 1] = copy
        end
        list[#list + 1] = { t, copy }
      end
    end
  end
  return list, tables
end

---Copy a database (its name in both) with all that is in it; the tables without a declaration
---(inferred) are the caller's. In the target's transaction.
---@param db table
---@param target table
---@param name string
---@param note fun(name: string) a foreign table, which is not copied
function M.database(db, target, name, note)
  local sc = db.dbs:database(name)
  local rows, dst = db.dbs.catalog.rows, target.dbs.catalog
  local list, tables = put_rows(db, target, sc, note)
  local unit = target.dbs.unit
  for _, r in ipairs(tables) do
    if unit.table and lower(r[2]) ~= lower(unit.table) then
      E.raise("ERROR", "a database of one file has one table: %s", unit.table)
    end
    local file = target.dbs:data_file(sc, r[2])
    if file then
      E.raise("ERROR", "the file %s already exists", file.file)
    end
    local format, other = target.dbs:format_there(sc, r[4] ~= NULL and r[4] or nil)
    if other then
      r[4], r[5] = format or NULL, NULL
    end
    local undo = target.dbs:new_sheet(sc, r[2])
    if undo then
      target.journal:push(undo)
    end
    if r[4] == NULL then -- (memory's: the format of the target's new tables)
      r[4] = (unit.table and target.dbs.dirs.main.single.ext or target.dbs.format):lower()
    end
  end
  -- Its search path and default character set (CREATE SCHEMA ... PATH, DEFAULT CHARACTER SET).
  for _, r in ipairs(rows.databases) do
    if lower(r[1]) == sc and (r[3] ~= NULL or r[4] ~= nil and r[4] ~= NULL) then
      target.journal:push(dst:edit({ "databases" }, function(_, x)
        return lower(x[1]) == sc and { x[1], x[2], r[3], r[4] or NULL } or nil
      end))
    end
  end
  target.journal:push(dst:insert_rows(list))
  target.dbs.gen = (target.dbs.gen or 0) + 1
  local seq = require("flatql.sequence")
  for _, x in ipairs(list) do
    if x[1] == "sequences" then
      local value = seq.current({ d = db.dbs, sc = sc, row = x[2] })
      if value then
        seq.put(target, { d = target.dbs, sc = sc, row = x[2], schema = sc }, value)
      end
    end
  end
  for _, r in ipairs(tables) do
    local _, def, st = db.dbs:find(sc, r[2])
    local _, tdef, tst = target.dbs:find(sc, r[2])
    require("flatql.sysversion").copy(target, def, st, tdef, tst)
    if def.autoincrement then
      local mark = db.dbs:autoinc_mark(sc .. "\0" .. lower(def.name))
      tst.seq = math.max(st.seq or 0, mark)
    end
  end
end

---What is of no database: the extensions its tables need, its settings.
---@param db table
---@param target table
function M.unit(db, target)
  local rows, dst = db.dbs.catalog.rows, target.dbs.catalog
  for _, r in ipairs(rows.extensions) do
    assert(target:exec("CREATE EXTENSION IF NOT EXISTS " .. catalog.quote_name(r[1])))
  end
  for _, r in ipairs(rows.settings) do
    if not dst:setting(r[1]) then
      target.journal:push(dst:set_setting(r[1], r[2]))
    end
  end
end

return M
