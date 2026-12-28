-- The databases of a session (ARCHITECTURE.md#opening-a-database, design 7.1-7.6, 7.9): main,
-- temp, the `flatql` metadata database and, in directory mode, a database per first-level
-- subdirectory or workbook (workbook.lua); which table a name means (temp first, then the
-- current database, as SQLite); each table's rows (storage/) with the hash indexes of its
-- PRIMARY KEY and UNIQUE constraints (design 14.4); and the commit that writes what changed.
--
-- A storage unit is :memory:, a directory (main is its root) or one file (main has that one
-- table, or a workbook's sheets). Metadata is the rows of the system tables (catalog.lua): in
-- .flatql/ at the root of a directory, in .<file>.flatql/ beside a file, in memory for
-- :memory:. A commit hands what changed to commit.lua (journal, renames, recovery); a
-- transaction starts by checking that what is cached is still what is on disk (design 7.10.7)
-- and keeps what it read, which the commit checks again (design 7.10.4).
--
-- ATTACH (design 7.4) opens another unit as a Dbs of its own, whose main is the attached
-- database: names route to it (Dbs:unit_of), transactions begin, end and commit on every
-- unit, and a commit writing two or more units goes through a super-journal
-- (commit.commit_all).
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local sysversion = require("flatql.sysversion")
local catalog = require("flatql.catalog")
local index = require("flatql.index")
local commit = require("flatql.commit")
local infoschema = require("flatql.infoschema")
local meta = require("flatql.meta")
local storage = require("flatql.storage")
local txt = require("flatql.codec.text")
local workbook = require("flatql.workbook")
local xtype = require("flatql.xtype")

local NULL = T.NULL
local lower = catalog.lower

local RESERVED = { main = true, temp = true, flatql = true }

-- attach.c: SQLITE_MAX_ATTACHED.
local MAX_ATTACHED = 10

local Dbs = {}
Dbs.__index = Dbs

local function join(dir, name)
  if dir == "" or dir == "." then
    return name
  end
  return (dir:gsub("[/\\]$", "")) .. "/" .. name
end
M.join = join

-- The hash indexes of a definition (design 14.4).
local function base(self)
  return setmetatable({
    realm = self.realm,
    stores = {},
    current = "main",
    names = { "main", "temp", "flatql" },
    dirty = {},
    -- What the commit does besides writing the dirty stores: files to remove (with the
    -- text expected there), directories to make (CREATE DATABASE) and to remove (DROP).
    pending = { removes = {}, mkdirs = {}, rmdirs = {}, files = {} },
    dirs = {},
    attached = {}, -- { name, key, path, dbs } in ATTACH order
    by_attached = {},
    sys = {},
    reads = {},
    files = {}, -- what closes each file open for a stream (at the transaction's end)
    books = {}, -- the workbooks read, by path (workbook.lua)
  }, Dbs)
end

---The databases of a new :memory: session. opts: what ATTACH opens other units with ({
-- The unit's catalog sees the data types of the realm's extensions (design 16.10).
local function with_types(self)
  local realm = self.realm
  self.catalog:set_types({
    resolve = function(typename)
      return xtype.resolve(realm, typename)
    end,
    owner = function(typename)
      local name = xtype.parse(typename)
      return name and realm:type(name) and realm:owner("types", name) or nil
    end,
    generation = function()
      return realm.generation
    end,
    collation = function(name)
      return realm:collation(name)
    end,
  })
end

---fs = a function giving the fs backend, format, busy_timeout, three_phase }).
---@param realm table for collations
---@param opts table?
function M.new(realm, opts)
  local self = base({ realm = realm })
  self.catalog = catalog.new()
  with_types(self)
  self.unit = { kind = "memory" }
  self.attach_opts = opts or {}
  self.busy_timeout = tonumber(self.attach_opts.busy_timeout) or 0
  self:set_cache_size(self.attach_opts.cache_size or 0)
  self:set_stream_size(self.attach_opts.stream_size)
  self:set_work_mem(self.attach_opts.work_mem)
  return self
end

-- What stat says of a file, to tell cheaply that it did not change (design 7.10.7): a
-- string, false when there is no file, nil when the backend cannot stat (the text is
-- compared instead).
local function stamp(fs, path)
  if not fs.capabilities().stat then
    return nil
  end
  local st = fs.stat(path)
  if not st then
    return false
  end
  return ("%d:%d:%d:%s"):format(st.size, st.mtime, st.mtime_nsec or 0, tostring(st.inode))
end

-- Whether a store's file is still what was read.
local function fresh(self, st)
  local other = st.load_opts and st.load_opts.schema_file -- the one its $schema names
  if other and self.fs.read(other.path) ~= other.text then
    return false
  end
  if st.stamp ~= nil then
    return stamp(self.fs, st.file) == st.stamp
  end
  -- One read, no exists() first: a file that is not there (or not read) is nil either way,
  -- and every statement checks each system table's file so.
  local text = self.fs.read(st.file) or nil
  return text == st.source
end

local take

local function settle(self)
  local recovered = commit.settle(
    self.fs,
    self.unit,
    { readonly = self.readonly, busy_timeout = self.busy_timeout }
  )
  if recovered and self.held then
    -- Recovery took the unit's EXCLUSIVE lock and let go of every level: take ours again
    -- (a journal found while we held a lock was a dead process's).
    local level = self.held
    self.held = nil
    take(self, level)
  end
  return recovered
end

-- Discovery ---------------------------------------------------------------------------

-- A format whose files hold many tables: a workbook is a database (workbook.lua).
local function container(self, ext)
  local fmt = ext and self.realm:format(ext)
  return fmt ~= nil and fmt.container == true
end

-- The table files of a directory (and its subdirectories and workbooks, when asked): files keyed
-- by the ASCII-lowercased name without extension; two with one key are an error (design 7.9).
local function scan(self, path, dbname, want_dirs)
  local fs = self.fs
  local files, dirs, books = {}, {}, {}
  if not fs.capabilities().listdir then
    return files, dirs, books
  end
  local names, err, kind = fs.listdir(path)
  if not names then
    if kind == "notfound" then
      return files, dirs, books
    end
    E.raise("IOERR", "%s", tostring(err))
  end
  for _, name in ipairs(names) do
    if name:sub(1, 1) ~= "." then
      local full = join(path, name)
      local what = fs.exists(full)
      if what == "directory" then
        if want_dirs then
          dirs[#dirs + 1] = name
        end
      else
        local stem, ext = name:match("^(.+)%.([^.]+)$")
        if container(self, ext) then
          -- (~$x.xlsx is what Excel keeps beside a workbook it has open)
          if want_dirs and name:sub(1, 2) ~= "~$" then
            books[#books + 1] = { name = stem, path = full, ext = ext }
          end
        elseif stem and self.realm:format(ext) then
          local key = lower(stem)
          if files[key] then
            E.raise(
              "CORRUPT",
              "%s and %s are both the table %s of %s (design 7.9)",
              files[key].file,
              name,
              stem,
              dbname
            )
          end
          files[key] = { name = stem, path = full, ext = lower(ext), file = name }
        end
      end
    end
  end
  return files, dirs, books
end

-- The file of a table that a listing did not show (stdlib, or a spelling the file system
-- folds): its registered spelling, the SQL spelling, all lowercase, each extension.
local function probe(self, info, spellings)
  for _, sp in ipairs(spellings) do
    for _, ext in ipairs(self.realm:format_extensions()) do
      local path = join(info.path, sp .. "." .. ext)
      if not container(self, ext) and self.fs.exists(path) == "file" then
        return { name = sp, path = path, ext = ext, file = sp .. "." .. ext }
      end
    end
  end
  return nil
end

local function check_name(name, book)
  if name:sub(1, 1) == "." then
    E.raise("ERROR", "a database name may not start with '.': %s", name)
  elseif RESERVED[lower(name)] then
    E.raise(
      "CORRUPT",
      "a %s may not be named %s (a reserved database name)",
      book and "workbook" or "subdirectory",
      book and book.path:match("[^/\\]+$") or name
    )
  end
end

-- book: the workbook it is ({ path, ext }), whose directory path is.
local function mount(self, name, path, origin, book)
  check_name(name, book)
  local key = lower(name)
  if self.dirs[key] then
    E.raise(
      "CORRUPT",
      "%s and %s are both the database %s (design 7.9)",
      self.dirs[key].name,
      name,
      key
    )
  end
  origin = origin or "subdir"
  if book then
    self.dirs[key] = workbook.info(name, path, book.path, book.ext, origin)
  else
    self.dirs[key] =
      { name = name, path = path, files = (scan(self, path, name, false)), origin = origin }
  end
  self.names[#self.names + 1] = key
end

-- A directory unit's databases: main, every first-level subdirectory and workbook, and those
-- CREATE DATABASE recorded (all a backend that cannot list directories knows, design
-- 12.3); then the attached ones.
local function discover(self)
  local root = self.unit.root
  self.dirs, self.names = {}, { "main", "temp", "flatql" }
  local files, subdirs, books = scan(self, root, "main", true)
  self.dirs.main = { name = "main", path = root, files = files }
  for _, d in ipairs(subdirs) do
    mount(self, d, join(root, d))
  end
  for _, b in ipairs(books) do
    mount(self, b.name, root, nil, b)
  end
end

-- The workbook of a database a listing did not show (stdlib).
local function probe_book(self, name)
  for _, ext in ipairs(self.realm:format_extensions()) do
    local path = join(self.unit.root, name .. "." .. ext)
    if container(self, ext) and self.fs.exists(path) == "file" then
      return { path = path, ext = ext }
    end
  end
end

local function mount_recorded(self)
  if self.unit.kind ~= "dir" then
    return
  end
  for _, d in ipairs(self.catalog:databases()) do
    local key = lower(d.name)
    if self.dirs[key] then
      self.dirs[key].origin = "create"
    else
      mount(self, d.name, join(self.unit.root, d.name), "create")
    end
  end
end

local function name_attached(self)
  for _, a in ipairs(self.attached) do
    if not a.hidden then
      self.names[#self.names + 1] = a.key
    end
  end
end

-- The catalog: the system tables' files in the metadata directory (absent: empty).
local function load_catalog(self)
  local jsonfmt = self.realm:format("json")
  local rows = {}
  for _, t in ipairs(catalog.SYSTEM_NAMES) do
    local def = catalog.system_def(t)
    local path = join(self.unit.meta, t .. ".json")
    local st
    if self.unit.meta_exists and self.fs.exists(path) == "file" then
      local text, err = self.fs.read(path)
      if not text then
        E.raise("IOERR", "%s", tostring(err))
      end
      st = storage.load(text, assert(jsonfmt), { file = path, name = t, def = def })
      st.source = text
    else
      st = storage.empty(assert(jsonfmt), def, { file = path })
    end
    st.stamp = stamp(self.fs, path)
    st.system = true
    self.sys[t] = st
    rows[t] = st.rows
  end
  self.catalog = catalog.new(rows)
  with_types(self)
  M.validate(self)
  -- The extensions it declares, before its files are scanned: their formats make tables.
  local declared = self.catalog:extensions()
  self.ext_state, self.upgrades = {}, {}
  if #declared > 0 then
    require("flatql.versions").open_unit(self, declared, {
      readonly = self.readonly,
      manual = self.extension_upgrade == "manual",
    })
  end
end

-- A single file of an extension's format: its metadata directory declares the extension
-- (read before the file is known to be a table).
local function declared_in(self, metadir)
  local path = join(metadir, "extensions.json")
  if self.fs.exists(path) ~= "file" then
    return
  end
  local text, err = self.fs.read(path)
  if not text then
    E.raise("IOERR", "%s", tostring(err))
  end
  local def = catalog.system_def("extensions")
  local st = storage.load(text, assert(self.realm:format("json")), { file = path, def = def })
  for _, row in ipairs(st.rows) do
    if type(row[1]) == "string" then
      pcall(self.realm.enable, self.realm, lower(row[1]), "declared") -- decided at load_catalog
    end
  end
end

-- What a created or altered may be: a time (catalog.now), or none.
local function is_time(v)
  return v == NULL
    or type(v) == "string" and pcall(require("flatql.datetime").parse, "timestamptz", v)
end

-- A constraint's ON CONFLICT as recorded: NULL (none) or an algorithm.
local ALGORITHMS = "NULL, rollback, abort, fail, ignore or replace"
local function conflict_ok(v)
  return v == nil
    or v == NULL
    or v == "rollback"
    or v == "abort"
    or v == "fail"
    or v == "ignore"
    or v == "replace"
end

---Check hand-edited metadata (design 7.5): every column, index, index column and
---constraint belongs to a recorded table, column numbers run 0, 1, 2..., DEFAULTs, CHECKs
---and views parse. Raises CORRUPT at the file and line; with sql (a write to the system
---tables, syswrite.lua), ERROR naming the system table.
---@param sql boolean?
function M.validate(self, sql)
  -- Whether the types above a row of flatql.types, by their names, are structured and none twice.
  local function supertype(types, row)
    local seen = {}
    while type(row[9]) == "string" and not seen[row] do
      seen[row] = true
      local at, name = catalog.type_parts(catalog.lower(row[9]))
      local up
      for _, r in ipairs(types) do
        local l = catalog.lower(tostring(r[2]))
        if r[1] == row[1] and l == catalog.lower(row[9]) or r[1] == at and l == name then
          up = r
        end
      end
      if not up or type(up[6]) ~= "string" then
        return false
      end
      row = up
    end
    return not seen[row]
  end
  local parser = require("flatql.parser")
  local function fail(t, row, fmt, ...)
    if sql then
      local msg = fmt:format(...):gsub("(%a+)%.json", "flatql.%1")
      E.raise("ERROR", "flatql.%s: %s", t, msg)
    end
    local st = self.sys[t]
    local rec = st and st.recof[row]
    local line, col
    if rec and st.source then
      line, col = txt.where(st.source, rec.pos or 1)
    end
    E.raise_at("CORRUPT", { file = st and st.file, line = line, col = col }, fmt, ...)
  end
  local r = self.catalog.rows
  local tables, triggers, trigger_names = {}, {}, {}
  for _, row in ipairs(r.tables) do
    if type(row[1]) ~= "string" or type(row[2]) ~= "string" then
      fail("tables", row, "a table needs its schema and name")
    end
    if row[3] == "view" then
      local ok, s = pcall(parser.parse, tostring(row[6]))
      if not ok or #s ~= 1 or s[1].kind ~= "create_view" then
        fail("tables", row, "the view %s is not CREATE VIEW ... AS SELECT ...", row[2])
      end
      local of = s[1].of or {} -- (a view of a type: typedview.lua)
      local under = of.under and of.under.name
      if (type(row[12]) == "string" and row[12] or nil) ~= of.type then
        fail("tables", row, "the of_type of view %s is not that of its sql", row[2])
      elseif (type(row[13]) == "string" and row[13] or nil) ~= under then
        fail("tables", row, "the under of view %s is not that of its sql", row[2])
      end
    elseif row[3] == "trigger" then
      local ok, s = pcall(parser.parse, tostring(row[6]))
      if not ok or #s ~= 1 or s[1].kind ~= "create_trigger" then
        fail("tables", row, "the trigger %s is not CREATE TRIGGER ... END", row[2])
      end
      triggers[#triggers + 1] = { row = row, table = s[1].table }
    elseif row[3] == "foreign" then
      if type(row[8]) ~= "string" then
        fail("tables", row, "the foreign table %s needs its server", row[2])
      end
    elseif row[3] == "matview" then
      local ok, s = pcall(parser.parse, tostring(row[6]))
      if not ok or #s ~= 1 or s[1].kind ~= "create_matview" then
        fail(
          "tables",
          row,
          "the materialized view %s is not CREATE MATERIALIZED VIEW ... AS SELECT ...",
          row[2]
        )
      elseif type(row[10]) ~= "boolean" then
        fail("tables", row, "the materialized view %s needs populated: true or false", row[2])
      end
    elseif row[3] ~= "table" then
      fail(
        "tables",
        row,
        "the type of %s is %s: table, view, trigger, foreign or matview",
        row[2],
        tostring(row[3])
      )
    end
    if not is_time(row[11]) then
      fail("tables", row, "the created of %s is a time, or NULL", row[2])
    end
    local key = row[1] .. "\0" .. lower(row[2])
    local seen = row[3] == "trigger" and trigger_names or tables -- names of their own
    if seen[key] then
      fail("tables", row, "%s.%s is recorded twice", row[1], row[2])
    end
    seen[key] = row[3] == "trigger" or { cids = {}, names = {}, view = row[3] == "view" }
  end
  for _, tr in ipairs(triggers) do
    local t = tables[tr.row[1] .. "\0" .. lower(tr.table)]
    if not t then
      fail("tables", tr.row, "the trigger %s is on %s, which is not recorded", tr.row[2], tr.table)
    end
  end
  for _, row in ipairs(r.columns) do
    local t = nil ---@type table?
    if type(row[1]) == "string" and type(row[2]) == "string" then
      t = tables[row[1] .. "\0" .. lower(row[2])]
    end
    if not t then
      fail("columns", row, "a column of a table tables.json does not record: %s", tostring(row[2]))
    elseif type(row[3]) ~= "number" or type(row[4]) ~= "string" then
      fail("columns", row, "a column needs its cid (a number) and name")
    else
      t.cids[#t.cids + 1] = row[3]
      t.names[row[3]] = row[4]
    end
    if row[7] ~= NULL and not pcall(parser.parse, "SELECT " .. tostring(row[7])) then
      fail(
        "columns",
        row,
        "the default value %s of column %s does not parse",
        tostring(row[7]),
        row[4]
      )
    end
    if not conflict_ok(row[11]) then
      fail("columns", row, "the notnull_conflict of column %s is one of %s", row[4], ALGORITHMS)
    end
    local gen = row[13] ~= nil and row[13] ~= NULL
    if gen and not pcall(parser.parse, "SELECT " .. tostring(row[13])) then
      fail("columns", row, "the generated column %s's expression does not parse", row[4])
    elseif gen and row[14] ~= "virtual" and row[14] ~= "stored" then
      fail("columns", row, "the generated_kind of column %s is virtual or stored", row[4])
    elseif not gen and row[14] ~= nil and row[14] ~= NULL then
      fail("columns", row, "column %s has a generated_kind without generated", row[4])
    end
    local id = row[16]
    if id ~= nil and id ~= NULL and id ~= "always" and id ~= "by default" then
      fail("columns", row, "the identity of column %s is always or by default", row[4])
    elseif id ~= nil and id ~= NULL and (gen or row[7] ~= NULL or row[6] ~= true) then
      fail("columns", row, "identity column %s is NOT NULL, without a default", row[4])
    end
  end
  for key, t in pairs(tables) do
    table.sort(t.cids)
    for i, cid in ipairs(t.cids) do
      if cid ~= i - 1 then
        local msg = ("the columns of %s are numbered %s: cid must run 0, 1, 2..."):format(
          (key:gsub("%z", ".")),
          table.concat(t.cids, ", ")
        )
        if sql then
          E.raise("ERROR", "flatql.columns: %s", msg)
        end
        E.raise_at("CORRUPT", { file = self.sys.columns.file }, "%s", msg)
      end
    end
  end
  for _, kind in ipairs({ "indexes", "index_columns", "constraints" }) do
    for _, row in ipairs(r[kind]) do
      local t = type(row[1]) == "string"
        and type(row[2]) == "string"
        and tables[row[1] .. "\0" .. lower(row[2])]
      if not t or t.view then
        fail(
          kind,
          row,
          "%s of a table tables.json does not record: %s",
          kind == "constraints" and "a constraint" or "an index",
          tostring(row[2])
        )
      end
    end
  end
  -- The hidden column of a versioned table (sysversion.lua) is one of a table with SYSTEM_TIME.
  local PREFIX, MARK = sysversion.PREFIX, sysversion.MARK
  for _, row in ipairs(r.columns) do
    if type(row[4]) == "string" and lower(row[4]):sub(1, #PREFIX) == PREFIX then
      local system = false
      for _, per in ipairs(r.periods) do
        system = system
          or per[1] == row[1]
            and lower(tostring(per[2])) == lower(tostring(row[2]))
            and lower(tostring(per[3])) == "system_time"
      end
      if row[4] ~= MARK or not system or T.affinity(row[5]) ~= "BOOLEAN" then
        fail("columns", row, "the column name %s is reserved for internal use", row[4])
      end
    end
  end
  -- Periods: of a table recorded, two of its columns, a name none of them has.
  local periods = {}
  for _, row in ipairs(r.periods) do
    local key = type(row[1]) == "string"
      and type(row[2]) == "string"
      and row[1] .. "\0" .. lower(row[2])
    local t = key and tables[key]
    if not t or t.view then
      fail("periods", row, "a period of a table tables.json does not record: %s", tostring(row[2]))
      return
    elseif type(row[3]) ~= "string" then
      fail("periods", row, "a period of %s needs its name", row[2])
    end
    local has = {}
    for _, name in pairs(t.names) do
      has[lower(tostring(name))] = true
    end
    for _, k in ipairs({ 4, 5 }) do
      if type(row[k]) ~= "string" or not has[lower(row[k])] then
        fail("periods", row, "period %s has no column %s of its table", row[3], tostring(row[k]))
      end
    end
    local name = key .. "\0" .. lower(row[3])
    if has[lower(row[3])] or periods[name] then
      fail("periods", row, "the name of period %s is there twice", row[3])
    end
    periods[name] = true
  end
  -- What a key's period names.
  local function check_period(kind, row, table_name, name)
    if name ~= nil and name ~= NULL then
      if
        not periods[row[1] .. "\0" .. lower(tostring(table_name)) .. "\0" .. lower(tostring(name))]
      then
        fail(kind, row, "table %s has no period %s", tostring(table_name), tostring(name))
      end
    end
  end
  for _, row in ipairs(r.indexes) do
    check_period("indexes", row, row[2], row[15])
  end
  for _, row in ipairs(r.constraints) do
    check_period("constraints", row, row[2], row[15])
  end
  local index_names = {}
  for _, row in ipairs(r.indexes) do
    local name = row[4]
    if type(name) ~= "string" then
      fail("indexes", row, "an index needs its name")
    end
    local key = row[1] .. "\0" .. lower(name)
    if index_names[key] then
      fail("indexes", row, "index %s is recorded twice", name)
    elseif row[6] ~= "pk" and row[6] ~= "u" and row[6] ~= "c" then
      fail("indexes", row, "the origin of index %s is pk, u or c, not %s", name, tostring(row[6]))
    elseif row[9] ~= NULL and not pcall(parser.parse, "SELECT " .. tostring(row[9])) then
      fail("indexes", row, "the WHERE %s of index %s does not parse", tostring(row[9]), name)
    elseif row[8] ~= NULL and not tostring(row[8]):match("^[%a_][%w_]*$") then
      fail(
        "indexes",
        row,
        "the type of index %s is a name (hash, ordered, an extension's), not %s",
        name,
        tostring(row[8])
      )
    elseif not conflict_ok(row[10]) then
      fail("indexes", row, "the on_conflict of index %s is one of %s", name, ALGORITHMS)
    elseif row[10] ~= nil and row[10] ~= NULL and row[6] == "c" then
      fail("indexes", row, "index %s has an on_conflict: CREATE INDEX takes none", name)
    elseif (row[7] == true) ~= (row[9] ~= NULL) then
      fail("indexes", row, "index %s is partial when it has a where_sql, and only then", name)
    end
    index_names[key] = { table = lower(row[2]), columns = 0 }
  end
  for _, row in ipairs(r.index_columns) do
    local ix = type(row[3]) == "string" and index_names[row[1] .. "\0" .. lower(row[3])]
    local t = tables[row[1] .. "\0" .. lower(row[2])]
    if not ix or not t or ix.table ~= lower(row[2]) then
      fail(
        "index_columns",
        row,
        "a column of an index indexes.json does not record: %s",
        tostring(row[3])
      )
    elseif row[9] ~= NULL then
      if not pcall(parser.parse, "SELECT " .. tostring(row[9])) then
        fail("index_columns", row, "the expression %s does not parse", tostring(row[9]))
      end
    elseif type(row[5]) ~= "number" or row[5] < 0 or row[5] >= #t.cids then
      fail("index_columns", row, "index %s has no column %s of its table", row[3], tostring(row[5]))
    elseif type(row[6]) ~= "string" or lower(row[6]) ~= lower(tostring(t.names[row[5]])) then
      fail(
        "index_columns",
        row,
        "the name of column %d of index %s is %s, its column's: not %s",
        row[5],
        row[3],
        tostring(t.names[row[5]]),
        tostring(row[6])
      )
    end
    ---@cast ix -false
    ix.columns = ix.columns + 1
  end
  for key, ix in pairs(index_names) do
    if ix.columns == 0 then
      local msg = ("index %s has no columns in index_columns.json"):format((key:gsub("^.-%z", "")))
      if sql then
        E.raise(
          "ERROR",
          "flatql.index_columns: %s",
          (msg:gsub("index_columns%.json", "flatql.index_columns"))
        )
      end
      E.raise_at("CORRUPT", { file = self.sys.index_columns.file }, "%s", msg)
    end
  end
  for _, row in ipairs(r.settings) do
    local check = catalog.SETTINGS[row[1]]
    if not check then
      fail(
        "settings",
        row,
        "unknown setting %s (isolation_level, backup_keep, foreign_keys, user_version, "
          .. "application_id)",
        tostring(row[1])
      )
    elseif not check(row[2]) then
      fail("settings", row, "%s cannot be %s", row[1], tostring(row[2]))
    end
  end
  for _, row in ipairs(r.databases) do
    if type(row[1]) ~= "string" or row[1]:sub(1, 1) == "." or RESERVED[lower(row[1])] then
      fail("databases", row, "a database needs a name, not reserved nor starting with '.'")
    elseif row[2] ~= "create" then
      fail(
        "databases",
        row,
        "the origin of database %s is create, not %s",
        row[1],
        tostring(row[2])
      )
    elseif self.unit.kind == "file" then
      fail("databases", row, "a single file has no databases besides main: %s", row[1])
    end
  end
  local declared = {}
  for _, row in ipairs(r.extensions) do
    local name = row[1]
    if type(name) ~= "string" or not name:find("^[%w_%-]+$") then
      fail("extensions", row, "an extension needs a name (letters, digits, _ and -)")
    elseif type(row[2]) ~= "string" or row[2] == "" then
      fail("extensions", row, "extension %s needs its version", name)
    elseif declared[lower(name)] then
      fail("extensions", row, "extension %s is declared twice", name)
    end
    declared[lower(name)] = true
  end
  local ids = {}
  for _, row in ipairs(r.backups) do
    local id = row[1]
    if type(id) ~= "number" or id < 1 or id ~= math.floor(id) then
      fail("backups", row, "a backup needs an id, a positive integer")
    elseif ids[id] then
      fail("backups", row, "backup %d is recorded twice", id)
    elseif type(row[2]) ~= "string" or type(row[3]) ~= "string" or type(row[4]) ~= "string" then
      fail("backups", row, "backup %d needs its extname, from_version and to_version", id)
    elseif type(row[6]) ~= "string" or not pcall(require("flatql.backup").files, row[6]) then
      fail("backups", row, "the files of backup %d are not a JSON list of files", id)
    end
    ids[id] = true
  end
  require("flatql.med").check(r, fail)
  -- Sequences: a name, a seqid no other has, a definition CREATE SEQUENCE could make.
  local seqids = {}
  local SEQ_TYPES = { smallint = true, integer = true, bigint = true }
  for _, row in ipairs(r.sequences) do
    local function int(k)
      return type(row[k]) == "number" and row[k] == math.floor(row[k])
    end
    if
      type(row[1]) ~= "string"
      or type(row[2]) ~= "string"
      or type(row[3]) ~= "string"
      or type(row[13]) ~= "string"
    then
      fail("sequences", row, "a sequence needs its schema, name, seqid and seqvalue")
    elseif seqids[row[3]] or seqids[row[13]] then
      fail("sequences", row, "the seqid or seqvalue of %s is another sequence's", row[2])
    elseif not SEQ_TYPES[row[4]] then
      fail("sequences", row, "the seqtypid of %s is smallint, integer or bigint", row[2])
    elseif not (int(5) and int(6) and int(7) and int(8) and int(9)) or row[6] == 0 then
      fail("sequences", row, "the numbers of sequence %s are integers, its increment not 0", row[2])
    elseif not (row[8] < row[7] and row[5] >= row[8] and row[5] <= row[7] and row[9] > 0) then
      fail(
        "sequences",
        row,
        "sequence %s needs seqmin < seqmax, its start between, a cache > 0",
        row[2]
      )
    elseif type(row[10]) ~= "boolean" then
      fail("sequences", row, "the seqcycle of %s is true or false", row[2])
    elseif (type(row[11]) == "string") ~= (type(row[12]) == "string") then
      fail("sequences", row, "sequence %s is owned by a table's column, or by none", row[2])
    elseif type(row[14]) ~= "boolean" or (row[14] and type(row[11]) ~= "string") then
      fail("sequences", row, "the seqidentity of %s is true (owned by a column) or false", row[2])
    end
    seqids[row[3]], seqids[row[13]] = true, true
  end
  -- Domains: a name of their database's no other has, a base type; constraints of a
  -- domain there, a CHECK's text, at most one NOT NULL.
  local domains = {}
  for _, row in ipairs(r.domains) do
    if type(row[1]) ~= "string" or type(row[2]) ~= "string" or type(row[3]) ~= "string" then
      fail("domains", row, "a domain needs its schema, name and type")
    end
    local key = row[1] .. "\0" .. catalog.lower(row[2])
    if domains[key] then
      fail("domains", row, "domain %s is there twice", row[2])
    end
    domains[key] = {}
  end
  for _, row in ipairs(r.domain_constraints) do
    local dom = type(row[1]) == "string"
      and type(row[2]) == "string"
      and domains[row[1] .. "\0" .. catalog.lower(row[2])]
    if not dom or type(row[3]) ~= "string" then
      fail("domain_constraints", row, "a constraint needs its name and a domain of its schema")
    elseif row[4] == "n" then
      if dom.n then
        fail("domain_constraints", row, "domain %s has two NOT NULL constraints", row[2])
      end
      dom.n = true
    elseif row[4] ~= "c" or type(row[5]) ~= "string" then
      fail("domain_constraints", row, "constraint %s is of type n, or c with its sql", row[3])
    end
    if type(row[6]) ~= "boolean" then
      fail("domain_constraints", row, "the validated of %s is true or false", row[3])
    end
  end
  -- Distinct types: a name of their database's no other and no domain has, a source type; a
  -- structured type's attributes in its place.
  for _, row in ipairs(r.types) do
    if type(row[1]) ~= "string" or type(row[2]) ~= "string" then
      fail("types", row, "a type needs its schema and name")
    elseif type(row[3]) ~= "string" and not require("flatql.structured").attributes(row) then
      fail("types", row, "type %s needs its source, or its attributes as a JSON array", row[2])
    elseif not require("flatql.method").specs(row) then
      fail("types", row, "the methods of type %s are not as CREATE TYPE writes them", row[2])
    elseif require("flatql.ordering").form(row) == false then
      fail("types", row, "the ordering of type %s is not as CREATE ORDERING writes it", row[2])
    elseif not require("flatql.transform").groups(row) then
      fail(
        "types",
        row,
        "the transforms of type %s are not as CREATE TRANSFORM writes them",
        row[2]
      )
    elseif not require("flatql.reference").representation(row) then
      fail("types", row, "the reference of type %s is not as CREATE TYPE writes it", row[2])
    elseif type(row[9]) == "string" and not supertype(r.types, row) then
      fail("types", row, "type %s is under %s, which is no structured type", row[2], row[9])
    end
    local key = row[1] .. "\0" .. catalog.lower(row[2])
    if domains[key] then
      fail("types", row, "type %s is there twice", row[2])
    end
    domains[key] = {}
  end
  -- Collations: a name of their database's no other has, a source.
  local collations = {}
  for _, row in ipairs(r.collations) do
    if type(row[1]) ~= "string" or type(row[2]) ~= "string" or type(row[3]) ~= "string" then
      fail("collations", row, "a collation needs its schema, name and source")
    end
    local key = row[1] .. "\0" .. catalog.lower(row[2])
    if collations[key] then
      fail("collations", row, "collation %s is there twice", row[2])
    elseif row[4] ~= nil and row[4] ~= NULL and type(row[4]) ~= "boolean" then
      fail("collations", row, "the pad of %s is NULL, true or false", row[2])
    end
    collations[key] = true
  end
  -- Casts: two types no other has, a function's name or none.
  local casts = {}
  for _, row in ipairs(r.casts) do
    if type(row[1]) ~= "string" or type(row[2]) ~= "string" or type(row[3]) ~= "string" then
      fail("casts", row, "a cast needs its schema, source and target")
    end
    local key = row[1] .. "\0" .. catalog.lower(row[2]) .. "\0" .. catalog.lower(row[3])
    if casts[key] then
      fail("casts", row, "the cast from %s to %s is there twice", row[2], row[3])
    elseif row[4] ~= nil and row[4] ~= NULL and type(row[4]) ~= "string" then
      fail("casts", row, "the routine of the cast from %s to %s is a name", row[2], row[3])
    elseif row[5] ~= nil and row[5] ~= NULL and type(row[5]) ~= "boolean" then
      fail("casts", row, "the assignment of a cast is NULL, true or false")
    end
    casts[key] = true
  end
  -- XML schemas: a name of their database's no other has, a namespace, a text.
  local xmlschemas = {}
  for _, row in ipairs(r.xmlschemas) do
    for k = 1, 5 do
      if type(row[k]) ~= "string" and (k ~= 4 or row[k] ~= nil and row[k] ~= NULL) then
        fail("xmlschemas", row, "an XML schema needs its schema, name, namespace and text")
      end
    end
    local key = row[1] .. "\0" .. catalog.lower(row[2])
    if xmlschemas[key] then
      fail("xmlschemas", row, "XML schema %s is there twice", row[2])
    end
    xmlschemas[key] = true
  end
  -- Character sets: a name of their database's no other has, that of a built-in one.
  local sets = {}
  for _, row in ipairs(r.character_sets) do
    if type(row[1]) ~= "string" or type(row[2]) ~= "string" or type(row[3]) ~= "string" then
      fail("character_sets", row, "a character set needs its schema, name and source")
    end
    local key = row[1] .. "\0" .. catalog.lower(row[2])
    if sets[key] then
      fail("character_sets", row, "character set %s is there twice", row[2])
    elseif not require("flatql.charset").known(row[3]) then
      fail("character_sets", row, "the source of %s is a built-in character set", row[2])
    elseif row[4] ~= nil and row[4] ~= NULL and type(row[4]) ~= "string" then
      fail("character_sets", row, "the collation of %s is NULL or a name", row[2])
    end
    sets[key] = true
  end
  -- Transliterations: a name of their database's no other has, the rest what CREATE made.
  local translations = {}
  for _, row in ipairs(r.translations) do
    for k = 1, 5 do
      if type(row[k]) ~= "string" then
        local what = "a translation needs its schema, name, source, target and routine"
        fail("translations", row, what)
      end
    end
    local key = row[1] .. "\0" .. catalog.lower(row[2])
    if translations[key] then
      fail("translations", row, "translation %s is there twice", row[2])
    end
    translations[key] = true
  end
  -- Assertions: a name of their database's no other has, a condition's text.
  local assertions = {}
  for _, row in ipairs(r.assertions) do
    if type(row[1]) ~= "string" or type(row[2]) ~= "string" or type(row[3]) ~= "string" then
      fail("assertions", row, "an assertion needs its schema, name and sql")
    end
    local key = row[1] .. "\0" .. catalog.lower(row[2])
    if assertions[key] then
      fail("assertions", row, "assertion %s is there twice", row[2])
    elseif row[4] ~= nil and row[4] ~= NULL and type(row[4]) ~= "boolean" then
      fail("assertions", row, "the deferred of %s is NULL, true or false", row[2])
    end
    assertions[key] = true
  end
  -- Routines: a name and types no other routine of their database has, nor its specific name,
  -- a kind, a CREATE text, times.
  local routines = {}
  for _, row in ipairs(r.routines) do
    if type(row[1]) ~= "string" or type(row[2]) ~= "string" or type(row[9]) ~= "string" then
      fail("routines", row, "a routine needs its schema, name and sql")
    elseif row[3] ~= "function" and row[3] ~= "procedure" and row[3] ~= "method" then
      fail("routines", row, "routine %s is a function, a procedure or a method", row[2])
    elseif row[3] == "method" and not require("flatql.method").specified_by(r.types, row) then
      fail("routines", row, "method %s is specified by no type", row[2])
    elseif not (is_time(row[10]) and is_time(row[11])) then
      fail("routines", row, "the created and altered of %s are times, or NULL", row[2])
    end
    local key = { row[1], catalog.lower(row[2]) }
    if row[3] == "method" then
      key[3] = "\0" .. tostring(row[12]) -- (told apart by its specification)
    end
    for t in tostring(row[4]):gmatch('"type": "([^"]*)"') do
      key[#key + 1] = t:lower()
    end
    local keys = { table.concat(key, "\0") }
    if row[12] ~= nil and row[12] ~= NULL then
      if type(row[12]) ~= "string" then
        fail("routines", row, "the specific name of %s is a text", row[2])
      end
      keys[2] = "\0" .. row[1] .. "\0" .. catalog.lower(row[12])
    end
    for _, k in ipairs(keys) do
      if routines[k] then
        fail("routines", row, "routine %s is there twice", row[2])
      end
      routines[k] = true
    end
  end
  -- Comments: of an object that has a name (a table's own: objname NULL), of a table; a
  -- server's, a wrapper's without schema or table. One of an object there is not is kept
  -- (0.11.0 and earlier drop a table without its comments), and dropped when an object of
  -- its name is made.
  local OBJTYPES = {
    table = "own",
    view = "own",
    ["materialized view"] = "own",
    ["foreign table"] = "own",
    sequence = "own",
    domain = "own",
    column = "part",
    index = "part",
    trigger = "part",
    server = "med",
    ["foreign data wrapper"] = "med",
  }
  for _, row in ipairs(r.comments) do
    local how = OBJTYPES[row[3]]
    if not how then
      fail("comments", row, "the objtype of a comment is not %s", tostring(row[3]))
    elseif type(row[5]) ~= "string" or row[5] == "" then
      fail("comments", row, "a comment needs its description")
    elseif how == "med" then
      if row[1] ~= NULL or row[2] ~= NULL or type(row[4]) ~= "string" then
        fail("comments", row, "a comment of a %s has its objname only", row[3])
      end
    elseif type(row[1]) ~= "string" or type(row[2]) ~= "string" then
      fail("comments", row, "a comment of a %s needs its schema and tbl_name", row[3])
    elseif (how == "own") ~= (row[4] == NULL) or (how == "part" and type(row[4]) ~= "string") then
      fail(
        "comments",
        row,
        "a comment of a %s %s",
        row[3],
        how == "own" and "has no objname" or "needs its objname"
      )
    end
  end
  local ACTIONS = { ["set null"] = true, ["set default"] = true, cascade = true, restrict = true }
  for _, row in ipairs(r.constraints) do
    if row[4] == "f" then
      local t = tables[row[1] .. "\0" .. lower(row[2])]
      local cols = catalog.names_of(row[7])
      local have = {}
      for _, n in pairs(t.names) do
        have[lower(n)] = true
      end
      for _, n in ipairs(cols or {}) do
        if not have[lower(n)] then
          fail("constraints", row, "the FOREIGN KEY of %s names no column %s of it", row[2], n)
        end
      end
      local refs = row[9]
      local ref_cols = refs ~= nil and refs ~= NULL and catalog.names_of(refs)
      if not cols then
        fail("constraints", row, "the columns of a FOREIGN KEY of %s are no JSON list", row[2])
      elseif type(row[8]) ~= "string" then
        fail("constraints", row, "a FOREIGN KEY of %s needs its ref_table", row[2])
      elseif refs ~= nil and refs ~= NULL and (not ref_cols or #ref_cols ~= #cols) then
        fail("constraints", row, "the ref_columns of a FOREIGN KEY of %s do not fit", row[2])
      end
      for k = 10, 11 do
        local v = row[k]
        if v ~= nil and v ~= NULL and not ACTIONS[v] then
          fail("constraints", row, "%s is no FOREIGN KEY action", tostring(v))
        end
      end
      if row[12] ~= nil and row[12] ~= NULL and type(row[12]) ~= "boolean" then
        fail("constraints", row, "deferred of a FOREIGN KEY of %s is no boolean", row[2])
      end
    elseif row[4] ~= "c" then
      fail(
        "constraints",
        row,
        "the type of a constraint is c (CHECK) or f (FOREIGN KEY), not %s",
        tostring(row[4])
      )
    elseif row[5] == NULL or not pcall(parser.parse, "SELECT " .. tostring(row[5])) then
      fail("constraints", row, "the CHECK %s of %s does not parse", tostring(row[5]), row[2])
    end
    if row[14] ~= nil and row[14] ~= NULL and type(row[14]) ~= "boolean" then
      fail("constraints", row, "enforced of a constraint of %s is no boolean", row[2])
    end
    local t = tables[row[1] .. "\0" .. lower(row[2])]
    local cid = row[6]
    if cid ~= nil and cid ~= NULL and (type(cid) ~= "number" or cid < 0 or cid >= #t.cids) then
      if row[4] == "c" then
        fail(
          "constraints",
          row,
          "the CHECK %s has no column %s of its table",
          row[5],
          tostring(cid)
        )
      end
      fail("constraints", row, "a FOREIGN KEY of %s has no column %s", row[2], tostring(cid))
    end
  end
end

local LEVELS = {
  read_uncommitted = "read_committed", -- no dirty reads to allow (design 7.10.2)
  read_committed = "read_committed",
  repeatable_read = "repeatable_read",
  serializable = "serializable",
}

---An isolation level's name as flatql keeps it (design 7.10.3): "read_committed",
---"repeatable_read" (the default) or "serializable".
---@param name string?
---@return string
function M.isolation_level(name)
  if name == nil then
    return "repeatable_read"
  end
  local key = tostring(name):lower():gsub("[%s-]+", "_")
  local level = LEVELS[key]
  if not level then
    E.raise("MISUSE", "unknown isolation level %s", tostring(name))
  end
  return level
end

---The databases of a directory or a file (design 7.1, 7.2).
---@param realm table
---@param path string
---@param opts { fs: table, readonly: boolean?, format: string?, meta: string?,
---  busy_timeout: number?, isolation_level: string?, three_phase: boolean?,
---  extension_upgrade: string?, cache_size: number?, stream_size: number?,
---  work_mem: number? }
function M.open(realm, path, opts)
  local fs = opts.fs
  local self = base({ realm = realm })
  self.fs, self.readonly = fs, opts.readonly == true
  self.busy_timeout = tonumber(opts.busy_timeout) or 0
  self:set_cache_size(opts.cache_size or 0)
  self:set_stream_size(opts.stream_size)
  self:set_work_mem(opts.work_mem)
  self.three_phase = opts.three_phase == true
  self.extension_upgrade = opts.extension_upgrade -- "manual": no automatic upgrade
  -- The open option's level, over the unit's (.flatql/settings.json; Dbs:default_isolation).
  self.open_isolation = opts.isolation_level and M.isolation_level(opts.isolation_level)
  self.format = (opts.format or "json"):lower()
  if not self.realm:format(self.format) then
    E.raise("MISUSE", "unknown format %s", self.format)
  elseif container(self, self.format) then
    E.raise("MISUSE", "%s is no format of one table: its file is a database", self.format)
  end
  local what = fs.exists(path)
  local stem, ext = path:match("([^/\\]+)%.([^./\\]+)$")
  if what == "file" and ext and not self.realm:format(ext) then
    local dir = path:match("^(.*)[/\\][^/\\]+$") or "."
    -- Declared beside it, or by the directory database it is in.
    declared_in(self, opts.meta or join(dir, "." .. path:match("([^/\\]+)$") .. ".flatql"))
    declared_in(self, join(dir, ".flatql"))
  end
  if what == "directory" or (what == nil and not (ext and self.realm:format(ext))) then
    if what == nil and (self.readonly or ext) then
      E.raise("CANTOPEN", "unable to open %s: no such directory", path)
    end
    self.unit = { kind = "dir", root = path, meta = join(path, ".flatql"), exists = what ~= nil }
    if what ~= nil then
      settle(self)
    end
    self.unit.meta_exists = what ~= nil and fs.exists(self.unit.meta) == "directory"
    load_catalog(self)
    discover(self)
  elseif ext and self.realm:format(ext) then
    if what == nil and self.readonly then
      E.raise("CANTOPEN", "unable to open %s: no such file", path)
    end
    local dir = path:match("^(.*)[/\\][^/\\]+$") or "."
    local file = path:match("([^/\\]+)$")
    local metadir = opts.meta or join(dir, "." .. file .. ".flatql")
    self.unit = { kind = "file", root = dir, file = path, meta = metadir, exists = true }
    -- (the name of its one table; a workbook has as many as it has sheets)
    self.unit.table = not container(self, ext) and stem or nil
    settle(self)
    what = fs.exists(path)
    self.unit.meta_exists = fs.exists(metadir) == "directory"
    local files = {}
    if what == "file" then
      files[lower(stem)] = { name = stem, path = path, ext = lower(ext), file = file }
    end
    self.dirs.main = not self.unit.table and workbook.info("main", dir, path, ext)
      or {
        name = "main",
        path = dir,
        files = files,
        single = { name = stem, ext = lower(ext), path = path },
      }
  else
    E.raise(
      "CANTOPEN",
      "unable to open %s: not a directory nor a .json, .jsonc, .csv, .yaml, .yml, .xlsx or "
        .. ".xlsm file",
      path
    )
  end
  if self.unit.kind == "file" then
    load_catalog(self)
  end
  mount_recorded(self)
  if self.unit.kind == "dir" and fs.capabilities().listdir then
    commit.clean_supers(fs, self.unit) -- a super-journal no unit journal names any more
  end
  self.isolation = self:default_isolation()
  self.attach_opts = {
    fs = function()
      return fs
    end,
    format = opts.format,
    busy_timeout = opts.busy_timeout,
    three_phase = opts.three_phase,
    readonly = opts.readonly,
    -- An attached unit's upgrades are ALTER EXTENSION db.x UPDATE's.
    extension_upgrade = "manual",
  }
  return self
end

---The isolation level a transaction takes when nothing chose another for it: the open
---option's, else the unit's setting (flatql.settings), else repeatable_read.
---@return string
function Dbs:default_isolation()
  if self.open_isolation then
    return self.open_isolation
  end
  local v = self.catalog:setting("isolation_level")
  return M.isolation_level(v)
end

-- Names -------------------------------------------------------------------------------

---The name of a database as the session knows it, or nil. In directory mode without a
---listing, a subdirectory is mounted when first named (design 12.3).
---@param name string
---@return string?
function Dbs:database(name)
  local l = lower(name)
  for _, n in ipairs(self.names) do
    if n == l then
      return n
    end
  end
  -- A server's database (flatql_fdw): named only by its handler, while it runs.
  local a = self.by_attached[l]
  if a and a.hidden and (self.internal or 0) > 0 then
    return l
  end
  if self.unit.kind == "dir" and name:sub(1, 1) ~= "." and not RESERVED[l] then
    local path = join(self.unit.root, name)
    if self.fs.exists(path) == "directory" and not self.pending.rmdirs[path] then
      mount(self, name, path)
      return l
    end
    local book = not self.fs.capabilities().listdir and probe_book(self, name)
    if book then
      mount(self, name, self.unit.root, nil, book)
      return l
    end
  end
  -- The standard's INFORMATION_SCHEMA, unless a database has the name.
  return l == infoschema.NAME and l or nil
end

---Whether a database (its name as Dbs:database gives it) is built in and holds no tables
---of the user's: flatql, and information_schema unless a database has that name.
---@param schema string
---@return boolean
function Dbs:is_system(schema)
  if schema == infoschema.NAME then
    for _, n in ipairs(self.names) do
      if n == schema then
        return false
      end
    end
    return true
  end
  return schema == "flatql"
end

---Refuse to make something (what: a table, a sequence, ...) in a built-in database.
---@param schema string
---@param what string
function Dbs:holds(schema, what)
  if self:is_system(schema) then
    E.raise("ERROR", "cannot create a %s in the %s database", what, schema)
  elseif not self:database(schema) then
    E.raise("ERROR", 'schema "%s" does not exist', schema) -- SET SCHEMA's
  end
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
  self.current, self.unset = d, nil
  self.gen = (self.gen or 0) + 1
end

---SET SCHEMA: as USE, but a database that does not exist is the current one all the same
---(the standard's 19.6 checks its name only): what is not found in it does not exist.
---@param text string a name, or one with its catalog
function Dbs:set_schema(text)
  local d = self:database(text)
  if not d then
    local parts = require("flatql.sequence").names(text)
    local sc = parts[#parts]
    if #parts == 2 and lower(parts[1]) ~= "flatql" then
      E.raise("ERROR", 'cross-database references are not implemented: "%s"', parts[1])
    elseif #parts < 1 or #parts > 2 or sc:find("^%s*$") then
      E.raise("ERROR", 'invalid schema name: "%s"', text)
    end
    d = self:database(sc) or lower(sc)
  end
  self.current, self.unset = d, true
  self.gen = (self.gen or 0) + 1
end

---A number that changes whenever a plan made before may be wrong now: a store read again
---or dropped, a definition changed, USE, ATTACH (prepared statements plan again then);
---with databases attached, a string of every unit's.
---@return integer|string
function Dbs:generation()
  local g = (self.gen or 0) * 65536 + (self.catalog.gen or 0)
  if #self.attached == 0 then
    return g
  end
  local parts = { g }
  for i, a in ipairs(self.attached) do
    parts[i + 1] = a.dbs:generation()
  end
  return table.concat(parts, "/")
end

---The session's name of a database of a unit (the other way round from unit_of).
---@param d table a unit
---@param sc string its database's name there
---@return string
function Dbs:name_of(d, sc)
  for _, a in ipairs(d ~= self and self.attached or {}) do
    if a.dbs == d then
      return a.name
    end
  end
  return sc
end

---The unit a database is in, and its name there: an attached database is its unit's main.
---@param schema string a database's name as Dbs:database gives it
---@return table dbs, string schema
function Dbs:unit_of(schema)
  local a = self.by_attached[schema]
  if a then
    return a.dbs, "main"
  end
  return self, schema
end

-- The file of a table, if it has one on disk; a workbook's sheet of the name, a table or not.
local function file_of(self, sc, name, def)
  local info = self.dirs[sc]
  if not info then
    return nil
  elseif info.book then
    return workbook.sheet(workbook.entry(self, info, stamp), info, name)
  end
  if info.single then -- one table, its file or none yet
    if lower(name) == lower(info.single.name) then
      return info.files[lower(name)]
    end
    return nil
  end
  local f = info.files[lower(name)]
  if f then
    return f
  end
  local spellings = { name, lower(name) }
  if def then
    table.insert(spellings, 1, def.name)
  end
  f = probe(self, info, spellings)
  if f and self.pending.removes[f.path] ~= nil then
    return nil -- a dropped table's file, removed at the commit: not this table's
  end
  if f then
    info.files[lower(name)] = f
  end
  return f
end

---The names of a database's tables that are there as files or a workbook's sheets, declared or
---not, sorted.
---@param sc string its name in this unit
---@return string[]
function Dbs:file_tables(sc)
  local info, out = self.dirs[sc], {}
  if info and info.book then
    out = workbook.names(workbook.entry(self, info, stamp))
  end
  for _, f in pairs(info and info.files or {}) do
    out[#out + 1] = f.name
  end
  table.sort(out)
  return out
end

---Whether a schema has a table of that name (recorded or a file).
function Dbs:exists(schema, name)
  if schema == "flatql" then
    return catalog.system_def(name) ~= nil
  elseif self:is_system(schema) then
    return infoschema.def(name) ~= nil
  end
  local d, sc = self:unit_of(schema)
  if d ~= self then
    return d:exists(sc, name)
  end
  if self.catalog:def(schema, name) then
    return true
  end
  return schema ~= "temp" and file_of(self, schema, name) ~= nil
end

-- Stores ------------------------------------------------------------------------------

-- What compiles a table's own expressions: the session, for the functions they call, but
-- while one opens.
local function compiling(self)
  return self.session or { realm = self.realm }
end

-- A new store's rows go through the hash indexes; a file breaking a UNIQUE constraint is
-- CORRUPT, rows a statement made or kept (its: ALTER TABLE...) fail it with CONSTRAINT.
local function with_indexes(self, st, def, its)
  st.def = def
  local realm = self.realm
  local idx, reused = index.build(realm, def, st.idx, function(text, what)
    return require("flatql.planner").index_expr(compiling(self), def, text, what).f
  end)
  st.idx = idx
  local made = {}
  for _, ix in ipairs(idx) do
    if not reused[ix] then
      made[ix] = true
    end
  end
  st.check_order_of, st.track = nil, nil
  local ok, err = pcall(index.fill, st, made)
  if not ok and its then
    error(err, 0)
  elseif not ok then
    local msg = E.is(err) and (err --[[@as flatql.Error]]).message or tostring(err)
    E.raise_at("CORRUPT", { file = st.file }, "%s", msg)
  end
  return st
end

-- The definition of an undeclared table that its file's $schema gives (tableschema.lua).
local function describe(self, sc, f, tree, opts)
  local info = self.dirs[sc]
  local dir = f.path:sub(1, #f.path - #f.file - 1)
  local root, under = dir, {}
  if self.unit.kind == "dir" then
    root = self.unit.root
    if sc ~= "main" then
      under[1] = info.path:match("([^/\\]+)[/\\]?$")
    end
  end
  return require("flatql.tableschema").describe(tree, {
    schema = sc,
    name = f.name,
    format = f.ext,
    file = f.path,
    under = under,
    read = function(path)
      local at = join(root, path)
      local text = self.fs.read(at)
      opts.schema_file = { path = at, text = text }
      return text
    end,
    cat = self.catalog,
    realm = self.realm,
  })
end

-- What a streamed table's store has only once its table is loaded whole.
local WHOLE = {
  rows = true,
  idx = true,
  doc = true,
  recof = true,
  orig = true,
  lazy = true,
  around = true,
  history = true,
  ord = true,
}

local STREAMED = {}

-- Load a streamed table whole, into its store: what asks for its rows, but the queries that take
-- them from the stream (planner M.scanned, join.lua), works on it as on any other.
local function whole(st)
  local stream, handle, self = st.stream, st.handle, st.owner
  setmetatable(st, nil)
  st.stream, st.handle = nil, nil
  local ok, err = pcall(function()
    local text = stream:text()
    local new = storage.load_fast(text, st.fmt, st.load_opts)
    local def = st.def -- (an inferred one is the same: who planned with it keeps it)
    for k, v in pairs(new) do
      st[k] = v
    end
    st.source, st.def, st.idx = text, def, stream.shape
    index.fill(st)
  end)
  if not ok then
    for k in pairs(WHOLE) do
      st[k] = nil
    end
    st.source, st.stream, st.handle = nil, stream, handle
    setmetatable(st, STREAMED)
    error(err, 0)
  end
  self.gen = (self.gen or 0) + 1
end

function STREAMED.__index(st, key)
  if WHOLE[key] then
    whole(st)
    return st[key]
  elseif key == "source" then
    return st.stream:text() -- (what a REPEATABLE READ transaction expects at its commit)
  end
  return nil
end

-- A file open for a stream: get() gives it (closed at the transaction's end, opened again by the
-- next), stamp what it was at first, current() what it is now, while the path still names it: a
-- commit puts another in its place, and leaves this one as it is.
local function open_file(self, path, st)
  local fs, file = self.fs, nil
  local now = stamp(fs, path)
  return {
    stamp = now,
    current = function()
      local s = fs.stat(path)
      return s and s.inode == st.inode and stamp(fs, path) or now
    end,
    get = function()
      if not file then
        local f, err = fs.open(path)
        if not f then
          E.raise("IOERR", "%s", tostring(err))
        end
        file = f
        self.files[#self.files + 1] = function()
          file:close()
          file = nil
        end
        if stamp(fs, path) ~= now then
          E.raise("BUSY_SNAPSHOT", "%s was changed since it was read", path)
        end
      end
      return file
    end,
  }
end

-- A large file as a stream (storage/stream.lua): a store without rows; nil when it is loaded
-- whole. old: the store it had with another definition, whose open file it goes on with.
local function streamed(self, f, fmt, load_opts, old)
  local handle = old and old.handle
  if not handle then
    local limit, fs = self.stream_size, self.fs
    if limit == 0 or not fs.open or fs.windows or not fs.capabilities().stat then
      return nil
    end
    local st = fs.stat(f.path)
    if not st or st.size < limit or st.inode == nil then
      return nil
    end
    handle = open_file(self, f.path, st)
  end
  local stream = require("flatql.storage.stream")
  local s = stream.can(fmt)
    and stream.open({
      file = handle.get,
      stamp = handle.current,
      fmt = fmt,
      opts = load_opts,
      indexes = function(def)
        -- (its indexes made before are kept, as with_indexes does: a function one calls may be
        -- dropped already, the index next)
        local was = old and old.stream.shape
        return (
          index.build(self.realm, def, was, function(text, what)
            return require("flatql.planner").index_expr(compiling(self), def, text, what).f
          end)
        )
      end,
    })
  if not s then
    return nil
  end
  local store = {
    def = s.def,
    file = f.path,
    ext = f.ext,
    fmt = fmt,
    stamp = handle.stamp,
    load_opts = load_opts,
    owner = self,
    stream = s,
    handle = handle,
  }
  return setmetatable(store, STREAMED)
end

-- old: a streamed table's store with another definition (lookup).
local function load(self, sc, name, def, old)
  for _, col in ipairs(def and def.columns or {}) do
    if col.xtype and col.xtype.missing then
      E.raise(
        "ERROR",
        "column %s.%s is of the type %s, which extension %s provides: it is not enabled%s",
        def.name,
        col.name,
        tostring(col.type),
        col.xtype.missing,
        self.realm:unavailable_hint()
      )
    end
  end
  if def and def.foreign then
    -- A foreign table (SQL/MED): no file; its rows are its wrapper's, scanned for each
    -- statement (med.lua).
    return with_indexes(self, { def = def, rows = {}, foreign = true }, def)
  end
  if self.unit.kind == "memory" or sc == "temp" then
    if not def then
      return nil
    end
    return with_indexes(self, { def = def, rows = {} }, def)
  end
  local f = file_of(self, sc, name, def)
  local planner = require("flatql.planner")
  local function default(d, cid)
    return planner.default_value(compiling(self), d, cid)
  end
  if f then
    local options = {}
    if def and def.format_options then
      options = def.format_options
    end
    local load_opts = {
      book = f.entry and f.entry.book,
      sheet = f.sheet,
      file = f.path,
      name = def and def.name or f.name,
      def = def,
      options = options,
      default = default,
      fill = function(d, rows) -- generated columns (storage's fill)
        local gen = planner.generated(compiling(self), d)
        if gen then
          for _, row in ipairs(rows) do
            gen(row, true)
          end
        end
      end,
    }
    if not def then
      load_opts.describe = function(tree)
        return describe(self, sc, f, tree, load_opts)
      end
    end
    local fmt = assert(self.realm:format(f.ext))
    local large = not f.sheet and streamed(self, f, fmt, load_opts, old)
    if large then
      return large
    end
    local text, err
    if f.sheet then
      text = f.entry.source
    elseif old then
      text = old.stream:text()
    else
      text, err = self.fs.read(f.path)
    end
    if not text then
      E.raise("IOERR", "%s", tostring(err))
    end
    -- Values only, until a write needs the CST (Dbs:materialize).
    local st = storage.load_fast(text, fmt, load_opts)
    st.source, st.ext = text, f.ext
    if f.sheet then
      st.stamp, st.book = f.entry.stamp, f.entry
    else
      st.stamp = old and old.stamp or stamp(self.fs, f.path)
    end
    st.load_opts = load_opts
    st.owner = self
    return with_indexes(self, st, st.def)
  elseif def then
    local info = self.dirs[sc]
    local ext = (def.format or self.format):lower()
    local fmt = self.realm:format(ext)
    if not fmt then
      E.raise(
        "ERROR",
        "table %s is in the format %s, which no enabled extension provides%s",
        def.name,
        ext,
        self.realm:unavailable_hint()
      )
    end
    if info.book then
      return with_indexes(self, workbook.store(self, info, def, fmt, stamp), def)
    end
    local path = info.single and info.single.path or join(info.path, def.name .. "." .. ext)
    local st = storage.empty(fmt, def, {
      file = path,
      options = def.format_options,
      itself = require("flatql.tableschema").itself(path:match("([^/\\]+)$")),
    })
    st.ext, st.stamp, st.owner = ext, stamp(self.fs, path), self
    return with_indexes(self, st, def)
  end
  return nil
end

-- A table that needs an extension this unit could not enable as it is (pending an upgrade,
-- unavailable) fails, saying which and why (design 16.6); the others work.
local function needs(self, def, st)
  local states = self.ext_state
  if not states or next(states) == nil then
    return -- the common case, on every lookup: nothing declared
  end
  local bad = false
  for n, s in pairs(states) do
    bad = bad or (s.state ~= "enabled" and n ~= self.upgrading)
  end
  if not bad then
    return
  end
  for _, o in ipairs(require("flatql.declare").owners_of(self.realm, def, st and st.ext)) do
    local s = states[o]
    if s and s.state ~= "enabled" and o ~= self.upgrading then
      E.raise("ERROR", "table %s needs extension %s: %s", def.name, o, s.reason)
    end
  end
end

-- The cache (design 14.6) ----------------------------------------------------------------
--
-- What a store holds, estimated from its file's bytes: the text itself, the values (rows),
-- and, once a write needed it, the CST. The multipliers are measured (doc/performance-and-
-- limits.md: 10k-row files, the largest of Lua 5.1, 5.4 and LuaJIT, rounded up); a format
-- not listed takes the default. A sheet's are of its part's text, not of the workbook's bytes.
local VALUES = { json = 5, jsonc = 5, csv = 12, yaml = 7, yml = 7, xlsx = 4, xlsm = 4 }
local CST = { json = 55, jsonc = 55, csv = 135, yaml = 75, yml = 75, xlsx = 24, xlsm = 24 }
local VALUES_DEFAULT, CST_DEFAULT = 12, 100
M.CACHE_MULTIPLIERS = { values = VALUES, cst = CST }

-- A store's estimated bytes.
local function cache_bytes(st)
  if st.stream then
    return 0 -- (its rows are not kept)
  end
  local n = st.source and #st.source or 0
  if n == 0 then
    return 0
  end
  if st.book then -- (its text is the sheet's part, and is not kept)
    n = workbook.sheet_bytes(st)
  end
  local fmt = st.fmt and st.fmt.name or st.ext or ""
  local m = (st.book and 0 or 1) + (VALUES[fmt] or VALUES_DEFAULT)
  if st.doc and not st.lazy then
    m = m + (CST[fmt] or CST_DEFAULT)
  end
  return n * m
end
M.cache_bytes = cache_bytes

---Set the unit's cache size (design 14.6): KiB, a negative number its absolute value (as
---SQLite's), 0 no limit. Raises on what is not a number.
---@param kib any
function Dbs:set_cache_size(kib)
  local n = tonumber(kib)
  if not n or n ~= n or n == math.huge or n == -math.huge then
    E.raise("ERROR", "cache_size takes a number of KiB (0: no limit)")
  end
  ---@cast n number
  n = math.floor(math.abs(n))
  self.cache_kib = n
  self.cache_limit = n > 0 and n * 1024 or nil
  self.cache_tick = self.cache_tick or 0
end

-- What the rows a statement keeps may take in memory before they go to temporary files: 16 MB, with
-- which queries of a million rows stay under 100 MB of process (doc/performance-and-limits.md).
M.WORK_MEM = 16 * 1024

---Set the memory for the rows a statement keeps (design 14.8): KiB, a negative number its absolute
---value (as cache_size), 0 no limit, nil the default. Raises on what is not a number.
---@param kib any
function Dbs:set_work_mem(kib)
  local n = kib == nil and M.WORK_MEM or tonumber(kib)
  if not n or n ~= n or n == math.huge or n == -math.huge then
    E.raise("ERROR", "work_mem takes a number of KiB (0: no limit)")
  end
  ---@cast n number
  n = math.floor(math.abs(n))
  self.work_mem_kib = n
  self.work_mem = n * 1024
end

-- The size of a file from which it is read as a stream: 8 MB.
M.STREAM_SIZE = 8 * 1024 * 1024

---Set the size in bytes from which a table's file is read as a stream (design 14.7): 0 never, nil
---the default. Raises on what is no such number. What this transaction read stays as it is.
---@param bytes any
function Dbs:set_stream_size(bytes)
  local n = bytes == nil and M.STREAM_SIZE or tonumber(bytes)
  if not n or not (n >= 0 and n < math.huge) then
    E.raise("ERROR", "stream_size takes a number of bytes, 0 or more (0: no file is streamed)")
  end
  ---@cast n number
  self.stream_size = math.floor(n)
  for key, st in pairs(self.stores) do
    if st.stream and not self.reads[st] then
      self.stores[key] = nil
      self.gen = (self.gen or 0) + 1
    end
  end
end

-- Whether the cache may let a store go: read from a file, not written and not read by this
-- transaction (its snapshot), not a new or altered one.
local function evictable(self, st)
  return st.file ~= nil
    and not st.stream
    and st.source ~= nil
    and not st.new
    and not st.altered
    and not self.dirty[st]
    and not self.reads[st]
end

---Keep the unit's tables within its cache size: the least recently used first lose their
---CST (made again from the text at their next write), then their rows (read again from
---the file when next used). What this transaction read or wrote stays.
function Dbs:shrink()
  local limit = self.cache_limit
  if not limit then
    return
  end
  local total, cands = 0, {}
  for key, st in pairs(self.stores) do
    total = total + cache_bytes(st)
    if evictable(self, st) then
      cands[#cands + 1] = { key = key, st = st }
    end
  end
  if total <= limit then
    return
  end
  table.sort(cands, function(a, b)
    return (a.st.used or 0) < (b.st.used or 0)
  end)
  for _, c in ipairs(cands) do
    if total <= limit then
      return
    end
    local st = c.st
    if st.doc and not st.lazy and st.load_opts and st.fmt and st.fmt.level == "cst" then
      local before = cache_bytes(st)
      st.doc, st.recof, st.orig, st.lazy = nil, nil, nil, true -- Dbs:materialize makes it again
      self.gen = (self.gen or 0) + 1
      self.evicted_cst = (self.evicted_cst or 0) + 1
      total = total - (before - cache_bytes(st))
    end
  end
  for _, c in ipairs(cands) do
    if total <= limit then
      return
    end
    if self.stores[c.key] == c.st then
      self.stores[c.key] = nil
      self.gen = (self.gen or 0) + 1
      self.evicted = (self.evicted or 0) + 1
      total = total - cache_bytes(c.st)
    end
  end
end

---The unit's cache: { kib (its size, 0: none), bytes (estimated, of the tables held),
---tables, evicted, evicted_cst }.
---@return table
function Dbs:cache_stats()
  local bytes, n = 0, 0
  for _, st in pairs(self.stores) do
    bytes, n = bytes + cache_bytes(st), n + 1
  end
  return {
    kib = self.cache_kib or 0,
    bytes = bytes,
    tables = n,
    evicted = self.evicted or 0,
    evicted_cst = self.evicted_cst or 0,
  }
end

-- A table of one of this unit's databases: its definition and store (none for a view),
-- and whether there is one.
local function lookup(self, sc, name)
  local def = self.catalog:def(sc, name)
  self.touched = true -- read in this transaction (DETACH: database is locked)
  if def and def.view then
    return def, nil, true -- the planner plans its query
  end
  local key = sc .. "\0" .. lower(name)
  local st = self.stores[key]
  if st and not def and not st.file then
    self.stores[key] = nil -- a table without a file whose CREATE was undone
    self.gen = (self.gen or 0) + 1
    st = nil
  end
  if st and st.new and def and st.def ~= def and not self.dirty[st] then
    -- Nothing was written to it: made anew, for a CREATE TABLE after one that was undone may
    -- have another WITH.
    self.stores[key], st = nil, nil
    self.gen = (self.gen or 0) + 1
  end
  if st and st.stream and def and st.def ~= def then
    st = load(self, sc, name, def, st)
    self.stores[key] = st
    self.gen = (self.gen or 0) + 1
  elseif st and def and st.def ~= def then
    with_indexes(self, st, def) -- the definition was derived again after a DDL
    self.gen = (self.gen or 0) + 1
  elseif not st then
    -- Before its file is read: the code may not read it until it is upgraded.
    local f = self.ext_state and next(self.ext_state) and file_of(self, sc, name, def)
    if f then
      needs(self, def or { name = f.name, columns = {} }, { ext = f.ext })
    elseif def then
      needs(self, def)
    end
    st = load(self, sc, name, def)
    self.stores[key] = st
    if st and self.cache_limit then
      self.reads[st] = st.file and true or nil -- not the one to let go
      self:shrink()
    end
  end
  if st then
    st.key = key -- its key, which a commit records its AUTOINCREMENT id under
    st.owner = self -- (a :memory: unit's too: its sequences are here, not in main)
    needs(self, st.def, st)
    local tick = (self.cache_tick or 0) + 1
    self.cache_tick, st.used = tick, tick
    if st.file then
      self.reads[st] = true
    end
    return st.def, st, true
  end
  return nil, nil, false
end

---Write a file as it is with the transaction's commit (a backup, a restored file): text,
---and what must be there until then (nil: anything); returns the undo.
---@param path string
---@param text string
---@param expect string|false|nil
---@return fun() undo
function Dbs:write_file(path, text, expect)
  local files = self.pending.files
  local old = files[path]
  files[path] = { text = text, expect = expect }
  self.touched = true
  return function()
    files[path] = old
  end
end

---Remove a file with the transaction's commit (an old backup); returns the undo.
---@param path string
---@return fun() undo
function Dbs:remove_file(path)
  local text = self.fs.exists(path) == "file" and self.fs.read(path) or nil
  if not text then
    return function() end
  end
  self.pending.removes[path] = text
  self.touched = true
  return function()
    self.pending.removes[path] = nil
  end
end

---Put a store in place of a table's (an upgrade that rewrites a file whole); returns the
---undo.
---@param sc string
---@param name string
---@param st table
---@return fun() undo
function Dbs:replace_store(sc, name, st)
  local d, inner = self:unit_of(sc)
  if d ~= self then
    d.touched = true
    return d:replace_store(inner, name, st) -- an attached database's: its unit's store
  end
  local key = sc .. "\0" .. lower(name)
  local old = self.stores[key]
  with_indexes(self, st, st.def, true)
  st.owner, st.key = self, key
  self.stores[key] = st
  self.gen = (self.gen or 0) + 1
  -- The new store carries the old one's changes: only it is written.
  local was_dirty = old and self.dirty[old]
  if old then
    self.dirty[old] = nil
  end
  self:touch(st)
  return function()
    self.dirty[st] = nil
    if old then
      self.dirty[old] = was_dirty
    end
    self.stores[key] = old
    self.gen = (self.gen or 0) + 1
  end
end

---A sheet for a table CREATE TABLE makes in a workbook's database; its undo, nil elsewhere.
---@param schema string
---@param name string
---@return (fun())? undo
function Dbs:new_sheet(schema, name)
  local d, sc = self:unit_of(schema)
  if d ~= self then
    return d:new_sheet(sc, name)
  end
  local info = self.dirs[sc]
  return info and info.book and workbook.add(workbook.entry(self, info, stamp), name) or nil
end

---A database as a workbook's bytes, for a copy (workbook.copy).
---@param sc string
---@param file string
---@param ext string
---@param tables table[]
---@return string
function Dbs:workbook_copy(sc, file, ext, tables)
  return workbook.copy(self, self.dirs and self.dirs[sc], file, ext, tables, stamp)
end

---The format a table copied into a database has there: a workbook's is its own, and no other
---place has a workbook's.
---@param sc string
---@param ext string?
---@return string? ext, boolean other than the one given
function Dbs:format_there(sc, ext)
  local info = self.dirs and self.dirs[sc]
  if info and info.book then
    return info.book.ext, ext ~= info.book.ext
  elseif ext and container(self, ext) then
    return nil, true
  end
  return ext, false
end

---Whether a file of a table (Dbs:data_file) is a sheet with nothing in it.
---@param file table?
---@return boolean
function M.blank_sheet(file)
  return file ~= nil and file.sheet ~= nil and workbook.blank(file.entry, { sheet = file.sheet })
end

---The file a table of that name would have in a schema (ALTER TABLE ... RENAME TO), nil
---in memory and temp; raises when a file is there already.
---@param schema string
---@param name string
---@param ext string
---@return string?
function Dbs:new_path(schema, name, ext)
  local d, sc = self:unit_of(schema)
  if d ~= self then
    return d:new_path(sc, name, ext)
  end
  if self.unit.kind == "memory" or sc == "temp" then
    return nil
  elseif self.dirs[sc].book then
    workbook.check_name(workbook.entry(self, self.dirs[sc], stamp), name)
    return self.dirs[sc].book.path
  end
  local path = join(self.dirs[sc].path, name .. "." .. ext)
  if self.fs.exists(path) and self.pending.removes[path] == nil then
    E.raise("ERROR", "the file %s already exists", path)
  end
  return path
end

---A table's rows under its new name (ALTER TABLE ... RENAME TO): st, made for the new
---name (its file written at the commit); the old file is removed then. Returns the undo.
---@param schema string
---@param old string
---@param new string
---@param st table
---@return fun() undo
function Dbs:rename_store(schema, old, new, st)
  local d, sc = self:unit_of(schema)
  if d ~= self then
    d.touched = true
    return d:rename_store(sc, old, new, st)
  end
  local okey, nkey = sc .. "\0" .. lower(old), sc .. "\0" .. lower(new)
  local ost = self.stores[okey]
  local info = self.dirs[sc]
  local f = info and info.files[lower(old)]
  local entry = info and info.book and workbook.entry(self, info, stamp)
  local unname = entry and workbook.rename(entry, old, new)
  local opath = not entry and ost and ost.file and not ost.new and ost.file
  local was_dirty = ost and self.dirty[ost]
  self.stores[okey] = nil
  if ost then
    self.dirty[ost] = nil -- its changes go to the new file
  end
  if f then
    info.files[lower(old)] = nil
  end
  if opath then
    self.pending.removes[opath] = ost.source or false
  end
  with_indexes(self, st, st.def, true)
  st.owner, st.key = self, nkey
  self.stores[nkey] = st
  self.gen = (self.gen or 0) + 1
  if entry or opath or was_dirty then -- (a table with no file yet gets one when it is written)
    self:touch(st)
  end
  local unop = st.def.autoincrement and self:autoinc_op({ "rename", okey, nkey })
  return function()
    if unop then
      unop()
    end
    if unname then
      unname()
    end
    self.dirty[st] = nil
    self.stores[nkey] = nil
    self.stores[okey] = ost
    if ost then
      self.dirty[ost] = was_dirty
    end
    if f then
      info.files[lower(old)] = f
    end
    if opath then
      self.pending.removes[opath] = nil
    end
    self.gen = (self.gen or 0) + 1
  end
end

---The table a name means: its schema, definition and store (none for a view). With no
---schema: temp, then the current database.
---@param schema string?
---@param name string
---@return string schema, table def, table? store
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
      local computed = meta.def(name)
      if computed then
        local rows = meta.rows(self, computed.name)
        return sc, computed, { def = computed, rows = rows, idx = {}, readonly = true }
      end
      local def = catalog.system_def(name)
      if def then
        -- A write to it runs on a copy of its rows (syswrite.lua).
        local scratch = self.scratch and self.scratch[def.name]
        if scratch then
          return sc, def, scratch
        end
        return sc, def, { def = def, rows = self.catalog.rows[def.name], idx = {}, readonly = true }
      end
    elseif self:is_system(sc) then
      local def = infoschema.def(name)
      if def then
        local rows = infoschema.rows(self, def.name)
        return sc, def, { def = def, rows = rows, idx = {}, readonly = true }
      end
    else
      local d, inner = self:unit_of(sc)
      local def, st, found = lookup(d, inner, name)
      if found then
        ---@cast def -nil
        return sc, def, st
      end
    end
  end
  local hint = self.realm:unavailable_hint() -- a table of an extension's format, maybe
  if schema then
    E.raise("ERROR", "no such table: %s.%s%s", schema, name, hint)
  end
  ---@diagnostic disable-next-line: missing-return (E.raise does not return)
  E.raise("ERROR", "no such table: %s%s", name, hint)
end

---A table's file (for CREATE TABLE adopting it, design 7.5): { name, path, ext } or nil.
function Dbs:data_file(schema, name)
  local d, sc = self:unit_of(schema)
  if d ~= self then
    return d:data_file(sc, name)
  end
  if self.unit.kind == "memory" or schema == "temp" then
    return nil
  end
  return file_of(self, schema, name)
end

---A store about to be written: read with its CST first when it was read for values only
---(design 14.3), its indexes rebuilt over the new rows.
function Dbs:materialize(st)
  if st.lazy then
    self.gen = (self.gen or 0) + 1
    local o = {}
    for k, v in pairs(st.load_opts) do
      o[k] = v
    end
    o.def = st.def
    storage.materialize(st, st.source, o)
    M.reindex(st)
  end
end

---Forget a table's rows (DROP TABLE): its file goes at the commit; returns the undo.
function Dbs:drop_store(schema, name)
  local d, sc = self:unit_of(schema)
  if d ~= self then
    d.touched = true
    return d:drop_store(sc, name)
  end
  local key = schema .. "\0" .. lower(name)
  local st = self.stores[key]
  local info = self.dirs[schema]
  local unlist = info and info.book and workbook.remove(workbook.entry(self, info, stamp), name)
  local f = info and info.files[lower(name)]
  if not f and not unlist and not (st and st.file) then
    f = file_of(self, schema, name) -- its store let go by the cache (or never read)
  end
  local path = not unlist and (st and st.file and not st.new and st.file or f and f.path)
  local def = st and st.def or self.catalog:def(schema, name)
  local unop = def and def.autoincrement and self:autoinc_op({ "remove", key })
  self.stores[key] = nil
  self.gen = (self.gen or 0) + 1
  if f then
    info.files[lower(name)] = nil
  end
  if path then
    -- What the commit expects to find there (design 7.10.4).
    local text = st and st.source
    if text == nil then
      text = self.fs.exists(path) == "file" and self.fs.read(path) or false
    end
    self.pending.removes[path] = text
  end
  return function()
    if unop then
      unop()
    end
    if unlist then
      unlist()
    end
    self.stores[key] = st
    self.gen = (self.gen or 0) + 1
    if f then
      info.files[lower(name)] = f
    end
    if path then
      self.pending.removes[path] = nil
    end
  end
end

---An op on the AUTOINCREMENT entries for the commit ({ "remove", key } | { "rename",
---key, new }: sequence.autoinc_merge); returns its undo.
---@param op table
---@return fun() undo
function Dbs:autoinc_op(op)
  self.autoinc_ops = self.autoinc_ops or {}
  local ops = self.autoinc_ops
  ops[#ops + 1] = op
  return function()
    for k = #ops, 1, -1 do
      if ops[k] == op then
        table.remove(ops, k)
        break
      end
    end
  end
end

---TRUNCATE ... RESTART IDENTITY: the table's largest id forgotten at the commit; returns
---the undo.
function Dbs:autoinc_reset(schema, name)
  local d, sc = self:unit_of(schema)
  return d:autoinc_op({ "remove", sc .. "\0" .. lower(name) })
end

---The largest id the values file records for a store of this unit (0: none, in memory).
---@param key string
---@return integer
function Dbs:autoinc_mark(key)
  if self.unit.kind == "memory" or key:match("^temp%z") then
    return 0
  end
  local seq = require("flatql.sequence")
  local path = seq.values_path(self)
  local text = self.fs.exists(path) == "file" and self.fs.read(path) or false
  return seq.autoinc_mark(text, path, key)
end

---Forget a foreign table's store (DROP FOREIGN TABLE: it has no file); returns the undo.
---@param schema string
---@param name string
---@return fun() undo
function Dbs:forget_store(schema, name)
  local d, sc = self:unit_of(schema)
  if d ~= self then
    return d:forget_store(sc, name)
  end
  local key = schema .. "\0" .. lower(name)
  local st = self.stores[key]
  self.stores[key] = nil
  self.gen = (self.gen or 0) + 1
  return function()
    self.stores[key] = st
    self.gen = (self.gen or 0) + 1
  end
end

---Forget the loaded rows of a table (they are read again, under a new definition); returns
---the undo.
function Dbs:drop_cached(schema, name)
  local d, sc = self:unit_of(schema)
  if d ~= self then
    return d:drop_cached(sc, name)
  end
  local key = schema .. "\0" .. lower(name)
  local st = self.stores[key]
  self.stores[key] = nil
  self.gen = (self.gen or 0) + 1
  return function()
    self.stores[key] = st
    self.gen = (self.gen or 0) + 1
  end
end

---A store of a file changed: it is written at the commit.
function Dbs:touch(st)
  self.changes = (self.changes or 0) + 1 -- what a sensitive cursor checks (cursor.lua)
  st.writes = (st.writes or 0) + 1 -- what a join's cached hash checks (join.lua)
  if st.file then
    local d = st.owner or self
    d.dirty[st] = true
    d.touched = true
  end
  self:wrote(st)
end

---A store the statement being run wrote, or whose rows it must check: assertion.lua's.
function Dbs:wrote(st)
  local d = st.owner or self
  local written = d.written
  if not written then
    written = {}
    d.written = written
  end
  written[st] = true
end

---Whether writes to a schema are refused (a read-only handle; temp always takes them).
function Dbs:readonly_schema(schema)
  local d, sc = self:unit_of(schema)
  if d ~= self then
    return d:readonly_schema(sc)
  end
  return self.readonly and schema ~= "temp"
end

local function dir_of(path)
  return path:match("^(.*)[/\\][^/\\]+$") or "."
end

-- Databases: CREATE / DROP DATABASE, ATTACH / DETACH (design 7.4) ----------------------

local function remove_name(self, key)
  for i, n in ipairs(self.names) do
    if n == key then
      table.remove(self.names, i)
      return i
    end
  end
end

local function single_file(self, what)
  if self.unit.kind == "file" then
    E.raise(
      "ERROR",
      "%s needs a directory: %s is a single file (ATTACH another database instead)",
      what,
      self.unit.file
    )
  end
end

---CREATE DATABASE (design 7.4): the database exists now, its directory is made at the
---commit; recorded in flatql.databases. A subdirectory already there and not recorded is
---recorded. Returns the undo, or nil when if_not_exists found it.
---@param name string
---@param if_not_exists boolean?
---@param sql_path any?
---@param set string? its default character set
---@return fun()?
function Dbs:create_database(name, if_not_exists, sql_path, set, using)
  single_file(self, "CREATE DATABASE")
  local key = lower(name)
  if name:sub(1, 1) == "." then
    E.raise("ERROR", "a database name may not start with '.': %s", name)
  elseif RESERVED[key] then
    E.raise("ERROR", "%s is a reserved database name", name)
  end
  local existing = self:database(name)
  local info = existing and self.dirs[existing]
  local adopt = info and info.origin == "subdir" -- a directory nobody recorded
  if existing and not adopt then
    if if_not_exists then
      return nil
    end
    E.raise("ERROR", "database %s already exists", name)
  end
  if using then
    using = using:lower()
    if not (self.realm:format(using) and container(self, using)) then
      E.raise("ERROR", "CREATE DATABASE ... USING wants xlsx or xlsm, not %s", using)
    elseif self.unit.kind == "memory" then
      E.raise("ERROR", "a database in memory has no workbook")
    elseif info and adopt and (info.book and info.book.ext) ~= using then
      E.raise("ERROR", "database %s is there already, and is no .%s file", name, using)
    end
  end
  local undo_catalog = self.catalog:add_database(name, sql_path, set)
  if self.unit.kind == "memory" then
    self.names[#self.names + 1] = key
    return function()
      remove_name(self, key)
      undo_catalog()
    end
  end
  if adopt then
    info.origin = "create"
    return function()
      info.origin = "subdir"
      undo_catalog()
    end
  end
  if using then
    local path = join(self.unit.root, name .. "." .. using)
    local removed = self.pending.removes[path]
    if self.fs.exists(path) and removed == nil then
      undo_catalog()
      E.raise("ERROR", "the file %s already exists", path)
    end
    local made = workbook.info(name, self.unit.root, path, using, "create")
    self.pending.removes[path] = nil
    self.books[path] = workbook.made(path, using, removed)
    self.dirs[key] = made
    self.names[#self.names + 1] = key
    self.gen = (self.gen or 0) + 1
    return function()
      self.dirs[key], self.books[path] = nil, nil
      remove_name(self, key)
      self.pending.removes[path] = removed
      self.gen = (self.gen or 0) + 1
      undo_catalog()
    end
  end
  local path = join(self.unit.root, name)
  local dropped = self.pending.rmdirs[path]
  if dropped then
    self.pending.rmdirs[path] = nil -- dropped and made again: the directory stays
  elseif self.fs.exists(path) ~= "directory" then
    if not self.fs.capabilities().mkdir then
      E.raise(
        "ERROR",
        "cannot create the directory %s with the %s backend: create it, or pass opts.mkdir",
        path,
        self.fs.name
      )
    end
    self.pending.mkdirs[path] = true
  end
  self.dirs[key] = { name = name, path = path, files = {}, origin = "create" }
  self.names[#self.names + 1] = key
  self.gen = (self.gen or 0) + 1
  return function()
    self.dirs[key] = nil
    remove_name(self, key)
    self.pending.mkdirs[path] = nil
    self.pending.rmdirs[path] = dropped
    self.gen = (self.gen or 0) + 1
    undo_catalog()
  end
end

-- What a directory holds that is not a table's file (DROP DATABASE refuses to remove it):
-- subdirectories and other files; flatql's own hidden files do not count.
local function strangers(self, path)
  local out = {}
  if not self.fs.capabilities().listdir then
    return out -- cannot tell (stdlib): what is left keeps the directory, set aside
  end
  local names = self.fs.listdir(path) or {}
  table.sort(names)
  for _, n in ipairs(names) do
    if n:sub(1, 1) ~= "." then
      local ext = n:match("%.([^.]+)$")
      if
        self.fs.exists(join(path, n)) == "directory"
        or not (ext and self.realm:format(ext))
        or container(self, ext) -- (a database of its own, were it a level up)
      then
        out[#out + 1] = n
      end
    end
  end
  return out
end
M.strangers = strangers

---What a database holds, as PostgreSQL names it ("table t", "view v", ...): its tables
---(declared or files), views, materialized views, sequences, domains, collations, XML schemas
---and assertions.
---DROP SCHEMA's dependents.
---@param name string
---@return string[]
function Dbs:database_objects(name)
  local key = self:database(name)
  local out, seen = {}, {}
  if not key then
    return out
  end
  local KIND = { table = "table", view = "view", matview = "materialized view" }
  for _, row in ipairs(self.catalog.rows.tables) do
    if row[1] == key and KIND[row[3]] then
      seen[lower(row[2])] = true
      out[#out + 1] = ("%s %s.%s"):format(KIND[row[3]], key, row[2])
    end
  end
  local info = self.dirs[key]
  if info then
    for _, f in ipairs(self:file_tables(key)) do
      if not seen[lower(f)] then
        out[#out + 1] = ("table %s.%s"):format(key, f)
      end
    end
  end
  for _, row in ipairs(self.catalog.rows.sequences) do
    if row[1] == key then
      out[#out + 1] = ("sequence %s.%s"):format(key, tostring(row[2]))
    end
  end
  for _, t in ipairs({ "domains", "types" }) do
    for _, row in ipairs(self.catalog.rows[t]) do
      if row[1] == key then
        out[#out + 1] = ("type %s.%s"):format(key, tostring(row[2]))
      end
    end
  end
  for _, row in ipairs(self.catalog.rows.collations) do
    if row[1] == key then
      out[#out + 1] = ("collation %s.%s"):format(key, tostring(row[2]))
    end
  end
  for _, row in ipairs(self.catalog.rows.xmlschemas) do
    if row[1] == key then
      out[#out + 1] = ("XML schema %s.%s"):format(key, tostring(row[2]))
    end
  end
  for _, row in ipairs(self.catalog.rows.character_sets) do
    if row[1] == key then
      out[#out + 1] = ("character set %s.%s"):format(key, tostring(row[2]))
    end
  end
  for _, row in ipairs(self.catalog.rows.translations) do
    if row[1] == key then
      out[#out + 1] = ("translation %s.%s"):format(key, tostring(row[2]))
    end
  end
  for _, row in ipairs(self.catalog.rows.assertions) do
    if row[1] == key then
      out[#out + 1] = ("assertion %s.%s"):format(key, tostring(row[2]))
    end
  end
  for _, row in ipairs(self.catalog.rows.routines) do
    if row[1] == key then
      out[#out + 1] = ("%s %s.%s"):format(row[3], key, tostring(row[2]))
    end
  end
  return out
end

---DROP DATABASE (design 7.4): its tables and records go now, its files and directory at
---the commit. Refused for main, temp, flatql, an attached database, and a directory
---holding files that are not tables'. Returns the undo, or nil when if_exists found none.
---@param name string
---@param if_exists boolean?
---@return fun()?
function Dbs:drop_database(name, if_exists)
  single_file(self, "DROP DATABASE")
  local found = self:database(name)
  if not found then
    if if_exists then
      return nil
    end
    E.raise("ERROR", "no such database: %s", name)
  end
  local key = tostring(found)
  if RESERVED[key] or self:is_system(key) then
    E.raise("ERROR", "cannot drop database %s", name)
  elseif self.by_attached[key] then
    E.raise("ERROR", "cannot drop database %s: it is attached (DETACH it)", name)
  end
  local info = self.dirs[key]
  local entry = info and info.book and workbook.entry(self, info, stamp)
  local text = entry and (entry.source or false)
  if entry then
    local odd = workbook.strangers(entry)
    if #odd > 0 then
      E.raise(
        "ERROR",
        "cannot drop database %s: its workbook has the sheet%s %s, which %s no table",
        name,
        #odd == 1 and "" or "s",
        table.concat(odd, ", "),
        #odd == 1 and "is" or "are"
      )
    end
  elseif info then
    local odd = strangers(self, info.path)
    if #odd > 0 then
      E.raise(
        "ERROR",
        "cannot drop database %s: its directory holds %s, which %s not a table's file",
        name,
        table.concat(odd, ", "),
        #odd == 1 and "is" or "are"
      )
    end
  end
  local undos = {}
  local seen = {}
  local function drop(t)
    if not seen[lower(t)] then
      seen[lower(t)] = true
      undos[#undos + 1] = self:drop_store(key, t)
    end
  end
  for _, t in ipairs(self.catalog:tables(key)) do
    drop(t)
  end
  if info then
    for _, t in ipairs(self:file_tables(key)) do
      drop(t)
    end
  end
  undos[#undos + 1] = self.catalog:remove_database(key)
  local at = remove_name(self, key)
  local current = self.current
  if current == key then
    self.current = "main"
  end
  local made
  if entry then
    self.dirs[key], self.books[info.book.path] = nil, nil
    if text then
      self.pending.removes[info.book.path] = text
    end
  elseif info then
    self.dirs[key] = nil
    made = self.pending.mkdirs[info.path]
    if made then
      self.pending.mkdirs[info.path] = nil -- made in this transaction: nothing to remove
    else
      self.pending.rmdirs[info.path] = {
        aside = join(self.unit.root, "." .. info.name .. ".flatql-dropped"),
      }
    end
  end
  self.gen = (self.gen or 0) + 1
  return function()
    if entry then
      self.dirs[key], self.books[info.book.path] = info, entry
      self.pending.removes[info.book.path] = nil
    elseif info then
      self.dirs[key] = info
      self.pending.rmdirs[info.path] = nil
      self.pending.mkdirs[info.path] = made
    end
    table.insert(self.names, at or #self.names + 1, key)
    self.current = current
    self.gen = (self.gen or 0) + 1
    for i = #undos, 1, -1 do
      undos[i]()
    end
  end
end

---ATTACH path AS name (attach.c): another unit, a directory or a file that exists, or
---:memory:; its main becomes the database name until DETACH. Not undone by a rollback
---(as SQLite). The transaction running goes on in it too. hidden: a foreign server's
---database (flatql_fdw), named ".fdw:...": not listed, not named by SQL (Dbs:database),
---never detached; committed with the others all the same.
---@param path string
---@param name string
---@param hidden boolean?
function Dbs:attach(path, name, hidden)
  local key = lower(name)
  if hidden then
    if self.by_attached[key] then
      return
    end
  elseif name:sub(1, 1) == "." or RESERVED[key] or self:database(name) then
    E.raise("ERROR", "database %s is already in use", name)
  else
    local n = 0
    for _, e in ipairs(self.attached) do
      n = n + (e.hidden and 0 or 1)
    end
    if n >= MAX_ATTACHED then
      E.raise("ERROR", "too many attached databases - max %d", MAX_ATTACHED)
    end
  end
  local o = self.attach_opts or {}
  local child
  if path == ":memory:" then
    child = M.new(self.realm, o)
  else
    local fs = o.fs and o.fs()
    if not fs then
      E.raise("ERROR", "unable to open database: %s (no file system backend)", path)
    end
    local what = fs.exists(path)
    if not what then
      E.raise("CANTOPEN", "unable to open database: %s", path)
    end
    -- One database, one unit in a session: two would each commit over the other's files.
    local function where(dbs)
      local u = dbs.unit
      local p = u.kind == "dir" and u.root or u.kind == "file" and u.file or nil
      return p and (fs.abspath(p) or p):gsub("[/\\]+$", "")
    end
    local want = (fs.abspath(path) or path):gsub("[/\\]+$", "")
    if where(self) == want then
      E.raise("ERROR", "database %s is already open in this session: it is main", path)
    end
    for _, e in ipairs(self.attached) do
      if where(e.dbs) == want then
        E.raise(
          "ERROR",
          "database %s is already open in this session: %s",
          path,
          e.hidden and "a foreign server's (flatql_fdw)" or ("as " .. e.name)
        )
      end
    end
    local ok, res = pcall(M.open, self.realm, path, {
      fs = fs,
      readonly = o.readonly,
      format = o.format,
      busy_timeout = self.busy_timeout,
      three_phase = o.three_phase,
      cache_size = self.cache_kib,
      stream_size = self.stream_size,
    })
    if not ok then
      if E.is(res) and res.code == "CANTOPEN" then
        E.raise("CANTOPEN", "unable to open database: %s", path)
      end
      error(res, 0)
    end
    child = res
  end
  child.attached_as, child.session = name, self.session
  local entry = { name = name, key = key, path = path, dbs = child, hidden = hidden or nil }
  self.attached[#self.attached + 1] = entry
  self.by_attached[key] = entry
  if not hidden then
    self.names[#self.names + 1] = key
  end
  self.gen = (self.gen or 0) + 1
  -- In the transaction running now (the ATTACH statement's own at least).
  child:begin(self.isolation)
end

---DETACH name (attach.c:325): not main, temp, flatql nor a subdirectory; not a database
---this transaction read or wrote (database x is locked).
---@param name string
---@param in_transaction boolean
function Dbs:detach(name, in_transaction)
  local key = lower(name)
  local a = self.by_attached[key]
  if not a or a.hidden then -- a server's (flatql_fdw): no such database
    -- SQLite: main cannot be detached, temp is no attached database. A subdirectory and
    -- flatql cannot be either.
    if key ~= "temp" and self:database(name) then
      E.raise("ERROR", "cannot detach database %s", name)
    end
    E.raise("ERROR", "no such database: %s", name)
  end
  if in_transaction and a.dbs.touched then
    E.raise("ERROR", "database %s is locked", name)
  end
  a.dbs:finish()
  for i, e in ipairs(self.attached) do
    if e == a then
      table.remove(self.attached, i)
      break
    end
  end
  self.by_attached[key] = nil
  remove_name(self, key)
  if self.current == key then
    self.current = "main"
  end
  self.gen = (self.gen or 0) + 1
end

---The attached databases: { name, key, path, dbs } in ATTACH order.
function Dbs:attachments()
  return self.attached
end

-- Transactions -------------------------------------------------------------------------

---A transaction starts (each statement outside one): finish or wait for another process's
---commit, and forget what changed on disk since it was read (design 7.10.7).
-- Locks (design 7.10.5) ------------------------------------------------------------------

local RANK = { shared = 1, reserved = 2, exclusive = 3 }

-- Whether this unit's transactions lock: on disk, with a backend that can, and for a
-- read-only handle only when the lock file is there (it makes none).
local function lockable(self)
  if self.unit.kind == "memory" or not self.fs.capabilities().lock then
    return false
  end
  return not self.readonly or self.fs.exists(commit.paths(self.unit).lock) == "file"
end

-- Take a lock level on the unit (and keep it to the transaction's end), waiting up to
-- busy_timeout; BUSY when it is not had. A SHARED holder asking for RESERVED does not
-- wait: the one holding RESERVED waits for our SHARED to go (SQLite returns SQLITE_BUSY
-- there too).
function take(self, level)
  if self.held and RANK[self.held] >= RANK[level] then
    return
  end
  local path = commit.paths(self.unit).lock
  local timeout = self.busy_timeout
  if level == "reserved" and self.held == "shared" then
    timeout = 0
  end
  local got = commit.wait(self.fs, timeout, function()
    local ok, err, kind = self.fs.lock(path, level)
    if ok then
      return true
    elseif kind == "busy" then
      return false
    end
    E.raise("IOERR", "%s", tostring(err))
    return false
  end)
  if not got then
    E.raise("BUSY", "database is locked")
  end
  self.held = level
end

-- A workbook changed since it was read: it is read again, and all its tables with it, unless
-- this transaction wrote one.
local function renew_books(self)
  for path, entry in pairs(self.books) do
    local mine, keys = false, {}
    for key, st in pairs(self.stores) do
      if st.book == entry then
        mine = mine or self.dirty[st] ~= nil
        keys[#keys + 1] = key
      end
    end
    if not (mine or entry.view or entry.noted) and not fresh(self, entry) then
      self.books[path] = nil
      for _, key in ipairs(keys) do
        self.stores[key] = nil
      end
      self.gen = (self.gen or 0) + 1
    end
  end
end

-- The tables read before this transaction are still what their files hold; else they are
-- read again.
local function validate(self)
  if self.stale or settle(self) then
    self:invalidate()
    return
  end
  for _, t in ipairs(catalog.SYSTEM_NAMES) do
    if not fresh(self, self.sys[t]) then
      self:invalidate()
      return
    end
  end
  renew_books(self)
  for key, st in pairs(self.stores) do
    if st.file and not st.book and not fresh(self, st) then
      self.stores[key] = nil
      self.gen = (self.gen or 0) + 1
    end
  end
end

---A transaction starts, at an isolation level (the default one when nil) and in a mode:
---deferred (nil), immediate (RESERVED now) or exclusive (EXCLUSIVE now). SERIALIZABLE
---takes SHARED before its first statement reads (Dbs:access).
---@param level string?
---@param mode string?
function Dbs:begin(level, mode)
  self.reads = {}
  self.touched = nil
  self.isolation = level or self:default_isolation()
  for _, a in ipairs(self.attached) do
    a.dbs:begin(self.isolation, mode) -- every unit at the session's level
  end
  if self.unit.kind == "memory" then
    return
  end
  if self.isolation == "serializable" and lockable(self) then
    self.need_access = true -- validated once SHARED is held
  else
    validate(self)
  end
  if mode == "immediate" or mode == "exclusive" then
    if self.need_access then
      self:access(false)
    end
    if lockable(self) then
      take(self, mode == "immediate" and "reserved" or "exclusive")
    end
  end
end

---A statement is about to read (write: and write): SERIALIZABLE takes SHARED before the
---transaction's first read, RESERVED before its first write (design 7.10.3).
---@param write boolean
function Dbs:access(write)
  for _, a in ipairs(self.attached) do
    a.dbs:access(write)
  end
  if self.need_access then
    self.need_access = nil
    take(self, "shared")
    validate(self)
  end
  if write and self.isolation == "serializable" and self.unit.kind ~= "memory" then
    if not self.fs.capabilities().lock then
      E.raise(
        "ERROR",
        "the isolation level is serializable, which takes locks the %s backend cannot: "
          .. "write at read_committed or repeatable_read",
        self.fs.name
      )
    end
    if lockable(self) then
      take(self, "reserved")
    end
  end
end

---The transaction ended (committed or rolled back): its locks go.
function Dbs:finish()
  for _, a in ipairs(self.attached) do
    a.dbs:finish()
  end
  self.need_access, self.touched = nil, nil
  while self.files[1] do
    table.remove(self.files)()
  end
  -- Committed, or rolled back (the undo put the rows back; what was to be written is not).
  self.dirty, self.catalog.changed = {}, false
  self.pending = { removes = {}, mkdirs = {}, rmdirs = {}, files = {} }
  if self.held then
    self.held = nil
    self.fs.unlock(commit.paths(self.unit).lock)
  end
  if self.cache_limit then
    self.reads = {} -- no snapshot to keep now
    self:shrink()
  end
end

---A statement starts inside a transaction: READ COMMITTED reads what is committed now,
---except the tables this transaction changed.
function Dbs:statement()
  for _, a in ipairs(self.attached) do
    a.dbs:statement()
  end
  if self.unit.kind == "memory" or self.isolation ~= "read_committed" then
    return
  end
  local pending = next(self.dirty) ~= nil
    or self.catalog.changed
    or next(self.pending.removes)
    or next(self.pending.mkdirs)
    or next(self.pending.rmdirs)
  if not pending then
    -- Begin again, this unit only (the attached ones did above).
    local attached = self.attached
    self.attached = {}
    local ok, err = pcall(self.begin, self, self.isolation)
    self.attached = attached
    if not ok then
      error(err, 0)
    end
    return
  end
  renew_books(self)
  for key, st in pairs(self.stores) do
    if st.file and not st.book and not self.dirty[st] and not fresh(self, st) then
      self.stores[key] = nil
      self.gen = (self.gen or 0) + 1
    end
  end
end

-- The comments of a table and its columns, as tableschema.of_def takes them.
local function comments_of(self, sc, def)
  local out, lname = { columns = {} }, lower(def.name)
  for _, row in ipairs(self.catalog.rows.comments) do
    if row[1] == sc and type(row[2]) == "string" and lower(row[2]) == lname then
      if row[3] == "column" then
        out.columns[lower(tostring(row[4]))] = tostring(row[5])
      elseif row[3] == "table" or row[3] == "materialized view" then
        out.table = tostring(row[5])
      end
    end
  end
  return out
end

---Make a store's $schema say what its table is, in a file of the name given, as storage.describe
---does; nothing for a file that is only records.
---@param sc string
---@param def table
---@param st table
---@param file string
---@return boolean changed, string? text, table? notes a sheet's, of a workbook that is a copy
function Dbs:describe(sc, def, st, file)
  local tree = storage.schema(st)
  if not tree then
    return false
  end
  local comments = comments_of(self, sc, def)
  if tree.notes then
    local notes, any = require("flatql.noteschema").changes(tree, def, comments, self.catalog)
    if any and st.book then
      workbook.note(st.book, st.load_opts.sheet, notes)
    end
    return false, nil, any and notes or nil
  end
  local tableschema = require("flatql.tableschema")
  return storage.describe(st, tableschema.members(tree, def, comments, self.catalog, file))
end

-- The system tables whose rows are of a table, its name the second column; and those a column's
-- type may be of.
local OF_TABLE = { "tables", "columns", "indexes", "index_columns", "constraints", "comments" }
OF_TABLE[#OF_TABLE + 1] = "periods"
local OF_TYPE = { "domains", "domain_constraints", "types", "character_sets", "collations" }

-- The files with a $schema that must say anew what their tables are: those of the tables whose
-- structure or comments the transaction changed, and new ones. Each gets its schema (the
-- records are not touched); one read for its values only is written from its text: { [store] =
-- text }. A file that cannot be read now keeps its own (PRAGMA integrity_check tells).
local function describe_files(self)
  local todo, texts = {}, {}
  local function add(sc, name)
    local def = sc ~= "temp" and self.catalog:def(sc, name)
    if not def or def.view or def.foreign then
      return
    end
    local f = file_of(self, sc, name, def)
    local st = self.stores[sc .. "\0" .. lower(name)]
    local fmt = f and self.realm:format(f.ext)
    if not st and fmt and fmt.describe then
      local ok, _, found = pcall(lookup, self, sc, name)
      st = ok and found or nil
    end
    if st and storage.schema(st) then
      todo[st] = { sc = sc, def = def }
    end
  end
  if self.catalog.changed then
    for _, t in ipairs(OF_TABLE) do
      for _, row in ipairs(storage.changes(self.sys[t])) do
        if type(row[2]) == "string" then
          add(row[1], row[2])
        end
      end
    end
    local types = false
    for _, t in ipairs(OF_TYPE) do
      types = types or storage.changes(self.sys[t])[1] ~= nil
    end
    for _, row in ipairs(types and self.catalog.rows.tables or {}) do
      local def = row[3] ~= "trigger" and self.catalog:def(row[1], row[2])
      for _, c in ipairs(def and def.columns or {}) do
        if c.domain or c.coll_row then
          add(row[1], row[2])
          break
        end
      end
    end
  end
  for st in pairs(self.dirty) do
    if st.new and st.key and self.stores[st.key] == st and storage.schema(st) then
      todo[st] = { sc = st.key:match("^[^%z]*"), def = st.def }
    end
  end
  for st, of in pairs(todo) do
    if st.file and (self.dirty[st] or not st.new) then
      local changed, text = self:describe(of.sc, of.def, st, st.file:match("([^/\\]+)$"))
      if text then
        texts[st] = text
      elseif changed then
        st.altered, self.dirty[st] = true, true
      end
    end
  end
  return texts
end

---Why a table's file has a schema that does not say what the table is, or nil (PRAGMA
---integrity_check).
---@param sc string
---@param def table
---@param st table
---@return string?
function Dbs:schema_difference(sc, def, st)
  local tree = def and not def.described and storage.schema(st)
  if not tree then
    return nil
  end
  local schema = require(tree.notes and "flatql.noteschema" or "flatql.tableschema")
  return schema.difference(tree, def, comments_of(self, sc, def), self.catalog)
end

-- What a unit's commit writes (commit.commit's plan), or nil when nothing: the changed
-- table files and system tables, dropped tables' files and databases' directories, new
-- databases' directories; and what must still be on disk (REPEATABLE READ: all the
-- transaction read; READ COMMITTED and SERIALIZABLE: what it writes).
local function plan_of(self)
  -- A new table's sheet is made though it has no row yet.
  for _, info in pairs(self.dirs) do
    local entry = info.book and self.books[info.book.path]
    for _, slot in ipairs(entry and entry.view or {}) do
      if slot.sheet.new and not slot.blank then
        local _, _, st = self:find(info.name, slot.name)
        self:touch(st)
      end
    end
  end
  local described = {}
  if not (self.unit.kind == "memory" or self.readonly) then
    described = describe_files(self)
  end
  local reads = self.reads
  self.reads = {}
  local pending = self.pending
  self.pending = { removes = {}, mkdirs = {}, rmdirs = {}, files = {} }
  local ops = self.autoinc_ops
  self.autoinc_ops = nil
  if self.unit.kind == "memory" or self.readonly then
    -- Nothing to write: memory, or temp (all a read-only handle can change).
    self.dirty, self.catalog.changed = {}, false
    return nil
  end
  local writes, expect = {}, {}
  -- AUTOINCREMENT's largest ids, in the values file (sequence.autoinc_merge).
  -- st.seq_disk: the largest the file has (fold_seq, committed), not written again.
  local marks, raised = {}, {}
  for st in pairs(self.dirty) do
    local v = st.seq
    if
      st.def.autoincrement
      and v
      and v > (st.seq_disk or 0)
      and st.key
      and self.stores[st.key] == st
    then
      marks[st.key], raised[st] = v, v
    end
  end
  if next(marks) or (ops and #ops > 0) then
    local seq = require("flatql.sequence")
    local path = seq.values_path(self)
    writes[#writes + 1] = { path = path, merge = seq.autoinc_merge(path, ops or {}, marks) }
  end
  if self.catalog.changed then
    for _, t in ipairs(catalog.SYSTEM_NAMES) do
      local st = self.sys[t]
      if storage.sync(st, catalog.persisted) then
        writes[#writes + 1] = { st = st, path = st.file }
      end
    end
  end
  local books = {}
  for st in pairs(self.dirty) do
    if storage.sync(st) then
      if st.book then
        books[st.book] = books[st.book] or {}
        table.insert(books[st.book], st)
      else
        writes[#writes + 1] = { st = st, path = st.file }
      end
    end
  end
  for _, entry in pairs(self.books) do
    if entry.noted or entry.view then
      books[entry] = books[entry] or {}
    end
  end
  for entry, changed in pairs(books) do -- one file, whatever its tables that changed
    writes[#writes + 1] = { path = entry.file, book = entry, text = workbook.text(entry, changed) }
    expect[entry.file] = entry.source or false
  end
  for st, text in pairs(described) do
    writes[#writes + 1] = { st = st, path = st.file, text = text }
  end
  for path, f in pairs(pending.files) do
    writes[#writes + 1] = { path = path, text = f.text }
    expect[path] = f.expect
  end
  table.sort(writes, function(a, b)
    return a.path < b.path
  end)
  local removes = {}
  for path, text in pairs(pending.removes) do
    removes[#removes + 1] = path
    expect[path] = text
  end
  table.sort(removes)
  local rmdirs = {}
  for path, d in pairs(pending.rmdirs) do
    rmdirs[#rmdirs + 1] = { path = path, aside = d.aside }
  end
  table.sort(rmdirs, function(a, b)
    return a.path < b.path
  end)
  self.dirty, self.catalog.changed = {}, false
  local mkdirs, seen = {}, {}
  for path in pairs(pending.mkdirs) do
    seen[path] = true
    mkdirs[#mkdirs + 1] = path
  end
  if #writes == 0 and #removes == 0 and #rmdirs == 0 and #mkdirs == 0 then
    return nil
  end
  for _, w in ipairs(writes) do
    if w.st then
      w.text = w.text or storage.text(w.st)
    end
    if w.st and expect[w.path] == nil then -- a dropped table's file a new one replaces: as dropped
      expect[w.path] = w.st.source or false
    end
    -- Its directory, and theirs that are missing too (a backup in .flatql/backup/sub/).
    local d = dir_of(w.path)
    while d ~= "." and d ~= "" and not seen[d] and self.fs.exists(d) ~= "directory" do
      seen[d] = true
      mkdirs[#mkdirs + 1] = d
      local up = dir_of(d)
      if up == d then
        break
      end
      d = up
    end
  end
  table.sort(mkdirs, function(a, b)
    return #a < #b or (#a == #b and a < b)
  end)
  if self.isolation == "repeatable_read" then
    for st in pairs(reads) do
      if expect[st.file] == nil then
        expect[st.file] = st.source or false
      end
    end
    for _, t in ipairs(catalog.SYSTEM_NAMES) do
      local st = self.sys[t]
      if expect[st.file] == nil then
        expect[st.file] = st.source or false
      end
    end
  end
  return {
    writes = writes,
    removes = removes,
    expect = expect,
    mkdirs = mkdirs,
    rmdirs = rmdirs,
    raised = raised,
  }
end

-- After the commit: the stores now stand for their files, CSTs and all (design 14.3).
local function committed(self, plan)
  for st, v in pairs(plan.raised or {}) do
    st.seq_disk = v
  end
  for _, w in ipairs(plan.writes) do
    if w.st then
      w.st.new, w.st.altered, w.st.source = nil, nil, w.text
      w.st.stamp = stamp(self.fs, w.path)
    elseif w.book then
      if workbook.committed(w.book, w.text, stamp(self.fs, w.path), self.stores) then
        self.gen = (self.gen or 0) + 1
      end
    end
  end
  self.unit.exists = true
  self.unit.meta_exists = self.unit.meta_exists or self.fs.exists(self.unit.meta) == "directory"
end

---Write what the transaction changed (design 7.8, commit.lua), in every unit it changed:
---one unit commits alone, two or more through a super-journal (commit.commit_all). Raises
---IOERR, BUSY, BUSY_SNAPSHOT.
function Dbs:commit()
  local units = {}
  local function add(d)
    local plan = plan_of(d)
    if plan then
      units[#units + 1] = { dbs = d, unit = d.unit, plan = plan }
    end
  end
  add(self)
  for _, a in ipairs(self.attached) do
    add(a.dbs)
  end
  if #units == 0 then
    return
  end
  local opts = { busy_timeout = self.busy_timeout, three_phase = self.three_phase }
  if #units == 1 then
    local u = units[1]
    commit.commit(u.dbs.fs, u.unit, u.plan, {
      busy_timeout = self.busy_timeout,
      three_phase = u.dbs.three_phase,
    })
  else
    commit.commit_all(units[1].dbs.fs, units, opts)
  end
  for _, u in ipairs(units) do
    committed(u.dbs, u.plan)
  end
end

---List the directories again: the formats the enabled extensions provide changed which
---files are tables.
function Dbs:rescan()
  for _, a in ipairs(self.attached) do
    a.dbs:rescan()
  end
  -- A table read in a format no longer enabled is gone (and one now readable is found).
  for key, st in pairs(self.stores) do
    if st.ext and not self.realm:format(st.ext) then
      self.stores[key] = nil
    end
  end
  self.gen = (self.gen or 0) + 1
  if self.unit.kind ~= "dir" then
    return
  end
  discover(self)
  mount_recorded(self)
  name_attached(self)
  if not self.unset and not self:database(self.current) then
    self.current = "main"
  end
  self.gen = (self.gen or 0) + 1
end

---After a failed commit, or when the files changed under the session: read them again
---(finishing or waiting for another process's commit first). On a failure the session
---stays stale and the next transaction tries again.
function Dbs:invalidate()
  for _, a in ipairs(self.attached) do
    a.dbs:invalidate()
  end
  if self.unit.kind == "memory" then
    return
  end
  self.stale = true
  for key, st in pairs(self.stores) do
    if st.file then
      self.stores[key] = nil
      self.gen = (self.gen or 0) + 1
    end
  end
  self.dirty, self.reads, self.books = {}, {}, {}
  self.pending = { removes = {}, mkdirs = {}, rmdirs = {}, files = {} }
  settle(self)
  self.unit.meta_exists = self.fs.exists(self.unit.meta) == "directory"
  load_catalog(self)
  if self.unit.kind == "dir" then
    discover(self) -- databases made or dropped by another process
  end
  mount_recorded(self)
  name_attached(self)
  if not self.unset and not self:database(self.current) then
    self.current = "main"
  end
  self.gen = (self.gen or 0) + 1
  self.stale = false
end

-- Indexes (index.lua) ----------------------------------------------------------------

M.key = index.key
M.add_keys = index.add
M.remove_keys = index.remove
M.reindex = index.reindex

-- Rows deleted, not yet out of the list ---------------------------------------------------

-- A DELETE that its foreign keys' actions make go one row at a time takes each row out of
-- the indexes at once but out of st.rows later, all in one pass (table.remove would move
-- every row after it, for each row: k rows of n cost k * n). Until then the row is in
-- st.dead, and the store in session.pending (the statement's: executor.delete_rows). What
-- could read a store's rows first settles it (a trigger firing, an UPDATE of an action):
-- fkey.children skips the dead rows.

---Mark a row of a store deleted (its keys already gone); the store waits in pending.
---@param pending table
---@param st table
---@param row table
function M.mark_dead(pending, st, row)
  local dead = st.dead
  if not dead then
    dead = {}
    st.dead = dead
    pending[st] = true
  end
  dead[row] = true
end

---Take a store's dead rows out of its list, in place (the list is the same table: a
---statement that holds it sees it as table.remove would leave it), the journal putting
---them back.
---@param session table
---@param st table
function M.settle(session, st)
  local dead = st.dead
  if not dead then
    return
  end
  st.dead = nil
  local rows = st.rows
  local n, old, j = #rows, {}, 0
  for i = 1, n do
    local r = rows[i]
    old[i] = r
    if not dead[r] then
      j = j + 1
      rows[j] = r
    end
  end
  for i = n, j + 1, -1 do
    rows[i] = nil
  end
  session.journal:push(function()
    for i = 1, n do
      rows[i] = old[i]
    end
  end)
end

---Settle every store of a statement's pending.
---@param session table
---@param pending table?
function M.settle_all(session, pending)
  if not pending then
    return
  end
  for st in pairs(pending) do
    M.settle(session, st)
    pending[st] = nil
  end
end

---Forget a failed statement's dead rows: they are still in the lists (the journal puts
---their keys back).
---@param pending table
function M.forget_dead(pending)
  for st in pairs(pending) do
    st.dead = nil
    pending[st] = nil
  end
end

return M
