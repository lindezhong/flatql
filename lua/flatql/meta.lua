-- The computed tables of the `flatql` database (design 7.4.1): read-only views of the
-- session, made when queried, never stored. Their columns are SQLite's PRAGMA
-- database_list and table_list, with flatql's added:
--   database_list  seq, name, file, kind, origin, is_current, isolation_level
--   table_list     schema, name, type, ncol, file, format, format_level, type_source
-- table_list has every table, the ones inferred from files too (reading those files).
local M = {}

local T = require("flatql.types")
local catalog = require("flatql.catalog")
local storage = require("flatql.storage")

local NULL = T.NULL
local lower = catalog.lower

M.COMPUTED = {
  database_list = {
    { "seq", "INTEGER" },
    { "name", "TEXT" },
    { "file", "TEXT" }, -- "" for memory, as SQLite
    { "kind", "TEXT" }, -- dir, file, memory, temp
    { "origin", "TEXT" }, -- main, subdir, create, attach, builtin
    { "is_current", "BOOLEAN" },
    { "isolation_level", "TEXT" },
  },
  table_list = {
    { "schema", "TEXT" },
    { "name", "TEXT" },
    { "type", "TEXT" }, -- table; virtual (a computed table)
    { "ncol", "INTEGER" },
    { "file", "TEXT" },
    { "format", "TEXT" },
    { "format_level", "TEXT" }, -- the format's level (design 16.13): cst
    { "type_source", "TEXT" }, -- declared, inferred
  },
}
M.NAMES = { "database_list", "table_list" }

local defs = {}
for name, cols in pairs(M.COMPUTED) do
  local columns, by_name = {}, {}
  for i, c in ipairs(cols) do
    columns[i] = { name = c[1], type = c[2], affinity = T.affinity(c[2]), notnull = false, pk = 0 }
    by_name[c[1]] = i
  end
  defs[name] = {
    schema = "flatql",
    name = name,
    columns = columns,
    by_name = by_name,
    indexes = {},
    system = true,
    computed = true,
  }
end

---A computed table's definition, or nil.
---@param name string
---@return table?
function M.def(name)
  return defs[lower(name)]
end

local function abspath(dbs, path)
  local p = dbs.fs and dbs.fs.abspath(path)
  return p or path
end

-- The databases in the order database_list shows them: main, temp, flatql, the
-- subdirectories (and CREATE DATABASE's) by name, then the attached ones as attached.
local function databases(dbs)
  local subdirs = {}
  for _, n in ipairs(dbs.names) do
    if n ~= "main" and n ~= "temp" and n ~= "flatql" and not dbs.by_attached[n] then
      subdirs[#subdirs + 1] = n
    end
  end
  table.sort(subdirs)
  local out = { "main", "temp", "flatql" }
  for _, n in ipairs(subdirs) do
    out[#out + 1] = n
  end
  for _, a in ipairs(dbs.attached) do
    out[#out + 1] = a.key
  end
  return out
end

-- Where a unit's main is, and what it is.
local function main_of(dbs, unit)
  if unit.kind == "memory" then
    return "", "memory"
  elseif unit.kind == "file" then
    return abspath(dbs, unit.file), "file"
  end
  return abspath(dbs, unit.root), "dir"
end

local function database_list(dbs)
  local unit = dbs.unit
  local memory = unit.kind == "memory"
  local level = memory and NULL or dbs.isolation
  local rows = {}
  for i, n in ipairs(databases(dbs)) do
    local file, kind, origin
    local a = dbs.by_attached[n]
    if a then
      file, kind = main_of(a.dbs, a.dbs.unit)
      origin = "attach"
    elseif n == "temp" then
      file, kind, origin = "", "temp", "builtin"
    elseif memory then
      file, kind = "", "memory"
      origin = (n == "main" and "main") or (n == "flatql" and "builtin") or "create"
    elseif n == "flatql" then
      file, kind, origin = abspath(dbs, unit.meta), "dir", "builtin"
    elseif n == "main" then
      file, kind = main_of(dbs, unit)
      origin = "main"
    else
      file, kind = abspath(dbs, dbs.dirs[n].path), "dir"
      origin = dbs.dirs[n].origin or "subdir"
    end
    rows[i] = {
      i - 1,
      (a and a.name) or (dbs.dirs[n] and dbs.dirs[n].name) or n,
      file,
      kind,
      origin,
      dbs.current == n,
      (n == "temp" or (a and a.dbs.unit.kind == "memory")) and NULL or level,
    }
  end
  return rows
end

local function by_name(a, b)
  return lower(a) < lower(b) or (lower(a) == lower(b) and a < b)
end

local function table_list(dbs)
  local rows = {}
  for _, sc in ipairs(databases(dbs)) do
    if sc == "flatql" then
      local names = {}
      for _, t in ipairs(catalog.SYSTEM_NAMES) do
        names[#names + 1] = t
      end
      for _, t in ipairs(M.NAMES) do
        names[#names + 1] = t
      end
      table.sort(names)
      for _, t in ipairs(names) do
        local computed = defs[t]
        local st = dbs.sys[t]
        local file = not computed and st and st.file and abspath(dbs, st.file) or NULL
        rows[#rows + 1] = {
          "flatql",
          t,
          computed and "virtual" or "table",
          #(computed or catalog.system_def(t)).columns,
          file,
          computed and NULL or "json",
          computed and NULL or "cst",
          "declared",
        }
      end
    else
      local seen, names = {}, {}
      local function add(n)
        if not seen[lower(n)] then
          seen[lower(n)] = true
          names[#names + 1] = n
        end
      end
      local u, inner = dbs:unit_of(sc)
      local a = dbs.by_attached[sc]
      for _, n in ipairs(u.catalog:tables(inner)) do
        add(n)
      end
      local info = u.dirs[inner]
      for _, f in pairs(info and info.files or {}) do
        add(f.name)
      end
      table.sort(names, by_name)
      for _, n in ipairs(names) do
        local _, def, st = dbs:find(sc, n)
        local dbname = (a and a.name) or (sc == "main" and "main") or (info and info.name or sc)
        if def.view then
          -- Its columns are its query's (NULL when it does not plan now, or reads this
          -- list itself).
          local ok, ncol = false, nil
          if not dbs.listing then
            dbs.listing = true
            ok, ncol = pcall(function()
              local planner = require("flatql.planner")
              return #planner.view_def({ dbs = dbs, realm = dbs.realm }, sc, def).columns
            end)
            dbs.listing = nil
          end
          rows[#rows + 1] =
            { dbname, def.name, "view", ok and ncol or NULL, NULL, NULL, NULL, "declared" }
        else
          ---@cast st -nil
          local declared = u.catalog:def(inner, n) ~= nil
          local ext = st.ext
          local fmt = ext and storage.format(ext)
          local exists = st.file and not st.new and u.fs.exists(st.file) == "file"
          rows[#rows + 1] = {
            dbname,
            def.name,
            "table",
            #def.columns,
            exists and abspath(dbs, st.file) or NULL,
            ext and storage.FORMAT_NAME[ext] or NULL,
            fmt and fmt.level or NULL,
            declared and "declared" or "inferred",
          }
        end
      end
    end
  end
  return rows
end

---The rows of a computed table now.
---@param dbs table the session's databases
---@param name string database_list or table_list
---@return table[]
function M.rows(dbs, name)
  if name == "database_list" then
    return database_list(dbs)
  end
  return table_list(dbs)
end

return M
