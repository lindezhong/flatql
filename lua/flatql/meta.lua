-- The computed tables of the `flatql` database (design 7.4.1): read-only views of the
-- session, made when queried, never stored. Their columns are SQLite's PRAGMA
-- database_list and table_list, with flatql's added:
--   database_list  seq, name, file, kind, origin, is_current, isolation_level
--   table_list     schema, name, type, ncol, file, format, format_level, type_source
--   extension_status       the enabled extensions (design 7.4.1)
--   available_extensions   PostgreSQL's pg_available_extensions: those in the search path
--   sequence_list  PostgreSQL's pg_sequences: each database's sequences, with their values
-- table_list has every table, the ones inferred from files too (reading those files).
local M = {}

local T = require("flatql.types")
local catalog = require("flatql.catalog")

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
    -- table, view, matview, foreign (SQL/MED); virtual (a computed table)
    { "type", "TEXT" },
    { "ncol", "INTEGER" },
    { "file", "TEXT" },
    { "format", "TEXT" },
    { "format_level", "TEXT" }, -- the format's level (design 16.13): cst
    { "type_source", "TEXT" }, -- declared, schema (the file's $schema), inferred
  },
  extension_status = {
    { "extname", "TEXT" },
    { "extversion", "TEXT" }, -- the data's version (CREATE EXTENSION's); NULL when LOADed
    { "code_version", "TEXT" }, -- the package's (its .control)
    { "scope", "TEXT" }, -- declared, session
    { "state", "TEXT" }, -- enabled, pending_upgrade, unavailable (main's)
    { "location", "TEXT" },
  },
  extension_update_paths = {
    { "extname", "TEXT" },
    { "source", "TEXT" },
    { "target", "TEXT" }, -- the code's version
    { "path", "TEXT" }, -- "1.0--1.1--2.0"; NULL when there is none
    { "has_downgrade", "BOOLEAN" },
  },
  sequence_list = {
    { "schema", "TEXT" },
    { "name", "TEXT" },
    { "data_type", "TEXT" },
    { "start_value", "INTEGER" },
    { "min_value", "INTEGER" },
    { "max_value", "INTEGER" },
    { "increment_by", "INTEGER" },
    { "cycle", "BOOLEAN" },
    { "cache_size", "INTEGER" },
    { "last_value", "INTEGER" }, -- NULL until nextval or setval gave one
    { "owned_by", "TEXT" }, -- table.column of OWNED BY
  },
  available_extensions = {
    { "name", "TEXT" },
    { "default_version", "TEXT" },
    { "installed_version", "TEXT" },
    { "location", "TEXT" },
    { "comment", "TEXT" },
    { "requires", "TEXT" },
    { "flatql_api", "INTEGER" },
  },
}
M.NAMES = {
  "available_extensions",
  "database_list",
  "extension_status",
  "extension_update_paths",
  "sequence_list",
  "table_list",
}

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
    if not a.hidden then -- a foreign server's (flatql_fdw) is not listed
      out[#out + 1] = a.key
    end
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
      local info = dbs.dirs[n]
      file = abspath(dbs, info.book and info.book.path or info.path)
      kind = info.book and "file" or "dir"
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
      for _, n in ipairs(u:file_tables(inner)) do
        add(n)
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
          local fmt = st.fmt
          local exists = st.file and not st.new and u.fs.exists(st.file) == "file"
          rows[#rows + 1] = {
            dbname,
            def.name,
            def.foreign and "foreign" or def.matview and "matview" or "table",
            #def.columns,
            exists and abspath(dbs, st.file) or NULL,
            fmt and fmt.name or NULL,
            fmt and fmt.level or NULL,
            declared and "declared" or def.described and "schema" or "inferred",
          }
        end
      end
    end
  end
  return rows
end

local function sequence_list(dbs)
  local rows = {}
  local seq = require("flatql.sequence")
  local session = { dbs = dbs }
  for _, sc in ipairs(databases(dbs)) do
    if sc ~= "flatql" then
      local a = dbs.by_attached[sc]
      local u, inner = dbs:unit_of(sc)
      local info = u.dirs and u.dirs[inner]
      local dbname = (a and a.name) or (sc == "main" and "main") or (info and info.name or sc)
      for _, r in ipairs(seq.list(session, sc, dbname)) do
        rows[#rows + 1] = r
      end
    end
  end
  return rows
end

local function text_or_null(v)
  if v == nil or v == "" then
    return NULL
  end
  return v
end

-- The extensions of the session: those this handle enabled, and those main declares (with
-- what opening it made of them).
local function extension_status(dbs)
  local r, rows = dbs.realm, {}
  local names, seen = {}, {}
  for _, n in ipairs(r.order) do
    seen[n] = true
    names[#names + 1] = n
  end
  local states = dbs.ext_state or {}
  local extra = {}
  for n in pairs(states) do
    if not seen[n] then
      extra[#extra + 1] = n
    end
  end
  table.sort(extra)
  for _, n in ipairs(extra) do
    names[#names + 1] = n
  end
  for _, n in ipairs(names) do
    local pkg, st = r.packages[n], states[n]
    local u = r.unavailable[n]
    rows[#rows + 1] = {
      n,
      text_or_null(dbs.catalog:extension(n)),
      text_or_null(pkg and pkg.version or (st and st.code) or (u and u.code_version)),
      pkg and pkg.scope or "declared",
      st and st.state or (pkg and "enabled" or "unavailable"),
      pkg and abspath(dbs, pkg.dir) or (u and u.dir and abspath(dbs, u.dir)) or NULL,
    }
  end
  return rows
end

-- PostgreSQL's pg_extension_update_paths, for every enabled extension: from each version
-- its graph knows to the code's.
local function extension_update_paths(dbs)
  local r, rows = dbs.realm, {}
  local versions = require("flatql.versions")
  for _, n in ipairs(r.order) do
    local pkg = r.packages[n]
    local edges, vertices = versions.graph(r:fs(), pkg.env, pkg)
    for _, v in ipairs(vertices) do
      if v ~= pkg.version then
        local path = versions.path(edges, vertices, v, pkg.version, true)
        rows[#rows + 1] = {
          n,
          v,
          pkg.version,
          path and versions.show(v, path) or NULL,
          path == nil and NULL or versions.has_downgrade(path),
        }
      end
    end
  end
  return rows
end

-- The packages in the search path (each directory listed; the first of a name is the one
-- found), and the enabled ones (all a backend without listing can tell).
local function available_extensions(dbs)
  local r, ext = dbs.realm, require("flatql.extension")
  local fs = r:fs()
  local names, seen = {}, {}
  for _, n in ipairs(r.order) do
    seen[n] = true
    names[#names + 1] = n
  end
  if fs.capabilities().listdir then
    for _, d in ipairs(r.extension_path) do
      for _, n in ipairs(fs.listdir(d) or {}) do
        if not seen[n] and fs.exists(ext.join(ext.join(d, n), n .. ".control")) == "file" then
          seen[n] = true
          names[#names + 1] = n
        end
      end
    end
  end
  table.sort(names)
  local rows = {}
  for _, n in ipairs(names) do
    local pkg = r.packages[n]
    if not pkg then
      local ok, found = pcall(ext.find, fs, r.extension_path, n)
      pkg = ok and found or { name = n, dir = "", requires = {} }
    end
    rows[#rows + 1] = {
      n,
      text_or_null(pkg.version),
      text_or_null(dbs.catalog:extension(n)),
      pkg.dir ~= "" and abspath(dbs, pkg.dir) or NULL,
      text_or_null(pkg.comment),
      #pkg.requires > 0 and table.concat(pkg.requires, ",") or NULL,
      pkg.flatql_api or NULL,
    }
  end
  return rows
end

---The rows of a computed table now.
---@param dbs table the session's databases
---@param name string one of M.NAMES
---@return table[]
function M.rows(dbs, name)
  if name == "database_list" then
    return database_list(dbs)
  elseif name == "extension_status" then
    return extension_status(dbs)
  elseif name == "available_extensions" then
    return available_extensions(dbs)
  elseif name == "extension_update_paths" then
    return extension_update_paths(dbs)
  elseif name == "sequence_list" then
    return sequence_list(dbs)
  end
  return table_list(dbs)
end

M.databases = databases

return M
