-- VACUUM (design 8.8; SQLite's vacuum.c rebuilds the database file): the data files of a
-- database, or of one table (flatql's), written anew in their formats' canonical layout,
-- comments kept (storage.vacuumed); the commit writes them as it writes any change. VACUUM
-- INTO writes such a copy of a database elsewhere: its tables' files and the rows of its
-- metadata, as a database of its own.
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local planner = require("flatql.planner")
local storage = require("flatql.storage")

local NULL = T.NULL
local lower = catalog.lower

local M = {}

-- The tables of a database: the ones recorded, then the files no row records.
local function names_of(dbs, schema)
  local u, inner = dbs:unit_of(schema)
  local seen, names = {}, {}
  local function add(n)
    if not seen[lower(n)] then
      seen[lower(n)] = true
      names[#names + 1] = n
    end
  end
  for _, n in ipairs(u.catalog:tables(inner)) do
    add(n)
  end
  for _, n in ipairs(u:file_tables(inner)) do
    add(n)
  end
  return names
end

-- A store that stands for a file on disk (not one a first write will create).
local function on_disk(st)
  return st and st.file and not st.new and st.fmt ~= nil
end

local function vacuum_table(session, schema, name)
  local dbs = session.dbs
  local _, def, st = dbs:find(schema, name)
  if def.view or not on_disk(st) then
    return
  end
  ---@cast st -nil
  dbs:materialize(st)
  local nst = storage.vacuumed(st)
  if nst then
    session.journal:push(dbs:replace_store(schema, def.name, nst))
  end
end

-- The system tables' files (all, or one): their stores are the catalog's, changed in
-- place.
local function vacuum_system(session, only)
  local dbs = session.dbs
  for _, t in ipairs(catalog.SYSTEM_NAMES) do
    local st = dbs.sys[t]
    if (not only or t == only) and on_disk(st) and st.source then
      local nst = storage.vacuumed(st, catalog.persisted)
      if nst then
        local doc, recof, orig, altered = st.doc, st.recof, st.orig, st.altered
        st.doc, st.recof, st.orig, st.altered = nst.doc, nst.recof, nst.orig, true
        session.journal:push(function()
          st.doc, st.recof, st.orig, st.altered = doc, recof, orig, altered
        end)
      end
    end
  end
  dbs.catalog.changed = true -- the commit writes the system tables' files
end

-- The text a table's file has after VACUUM, and its file's name: its file's, else (a
-- table of :memory:) its name and its format's extension; as: the copy's name, when it is
-- another. A $schema names the copy.
local function canonical(dbs, sc, def, st, as)
  if on_disk(st) then
    dbs:materialize(st)
    local nst = storage.vacuumed(st) or st
    local name = st.file:match("([^/\\]+)$")
    if nst == st and st.source then
      return st.source, name -- a format without the vacuum hook: as it is
    end
    if nst ~= st and dbs.catalog:def(sc, def.name) then
      dbs:describe(sc, def, nst, as or name)
    end
    if nst.fmt.level == "cst" then
      return nst.fmt.serialize(nst.doc), name
    end
    return storage.text(nst), name
  end
  local u = dbs
  local ext = lower(def.format or (st and st.ext) or u.format or "json")
  local fmt = dbs.realm:format(ext)
  if not fmt then
    E.raise(
      "ERROR",
      "table %s is in the format %s, which no enabled extension provides",
      def.name,
      ext
    )
  end
  local file = as or def.name .. "." .. ext
  local itself = require("flatql.tableschema").itself(file)
  local e = storage.empty(fmt, def, { options = def.format_options, itself = itself })
  e.rows, e.history = st and st.rows or {}, st and st.history
  storage.sync(e)
  dbs:describe(sc, def, e, file)
  return storage.text(e), file
end

-- Where a row has a collation's name.
local COLLATION_AT = { columns = 9, domains = 4, index_columns = 8 }

-- A collation's name in the copy, where every one is main's: another database's is copied too
-- (borrowed, by its name), unless the database has its own of that name.
local function copied_collation(d, sc, name, borrowed)
  local row = d.catalog:collation_row(sc, name)
  if not row then
    return name
  end
  local key = catalog.lower(tostring(row[2]))
  if row[1] ~= sc then
    local own = d.catalog:collation_row(sc, key)
    if own and own ~= row or borrowed[key] and borrowed[key] ~= row then
      E.raise("ERROR", "the copy would have two collations named %s", row[2])
    end
    borrowed[key] = row
  end
  return tostring(row[2])
end

-- The rows of the system tables for a copy of one database: its own, as main's; the
-- unit's settings and extensions.
local function metadata_rows(d, sc)
  local out, borrowed = {}, {}
  local per_table = { tables = true, columns = true, indexes = true, index_columns = true }
  per_table.constraints, per_table.periods = true, true
  per_table.comments = true -- a server's (no schema) stays: servers are not copied
  per_table.sequences = true
  per_table.domains, per_table.domain_constraints = true, true
  per_table.routines, per_table.assertions, per_table.types = true, true, true
  per_table.collations, per_table.casts, per_table.xmlschemas = true, true, true
  per_table.character_sets, per_table.translations = true, true
  for _, t in ipairs(catalog.SYSTEM_NAMES) do
    local rows = {}
    for _, row in ipairs(d.catalog.rows[t]) do
      if per_table[t] then
        if row[1] == sc then
          local r = {}
          for i, v in ipairs(row) do
            r[i] = v
          end
          for i = #row + 1, #catalog.SYSTEM[t] do
            r[i] = NULL
          end
          r[1] = "main"
          local at = COLLATION_AT[t]
          if at and type(r[at]) == "string" then
            r[at] = copied_collation(d, sc, r[at], borrowed)
          end
          rows[#rows + 1] = r
        end
      elseif t == "settings" or t == "extensions" then
        rows[#rows + 1] = row
      end
    end
    out[t] = rows
  end
  for _, row in pairs(borrowed) do
    out.collations[#out.collations + 1] = { "main", row[2], row[3], row[4], NULL }
  end
  return out
end

local function into(session, s, param)
  local dbs = session.dbs
  if s.schema then
    E.raise("ERROR", "VACUUM INTO copies a database: %s.%s is a table", s.schema, s.name)
  end
  local schema = s.name and dbs:need_database(s.name) or "main"
  if schema == "temp" or dbs:is_system(schema) then
    E.raise("ERROR", "VACUUM INTO copies a database of files: not %s", schema)
  end
  local v = planner.value(s.into, planner.context(session, nil, param))
  if T.typeof(v) ~= "text" then
    E.raise("ERROR", "non-text filename")
  end
  ---@cast v string
  local d, sc = dbs:unit_of(schema)
  -- :memory:'s fs: the one ATTACH would open a unit with.
  local fs = d.fs or (dbs.attach_opts and dbs.attach_opts.fs and dbs.attach_opts.fs())
  if not fs then
    E.raise("ERROR", "unable to write %s (no file system backend)", v)
  end
  if fs.exists(v) then
    E.raise("ERROR", "output file already exists")
  end
  local info = d.dirs and d.dirs[sc]
  local source = info and info.book
  local ext = lower(v:match("%.([%w]+)$") or "")
  local fmt = ext ~= "" and dbs.realm:format(ext) or nil
  local sheets = fmt ~= nil and fmt.container == true -- the copy is a workbook
  if source and source.ext ~= ext then
    E.raise("ERROR", "VACUUM INTO copies a workbook to a .%s file, not to %s", source.ext, v)
  end
  local single = sheets or d.unit.table and sc == "main"
  local writes, root = {}, nil
  local dir, base = v:match("^(.*)[/\\]([^/\\]+)$")
  -- Its metadata: a file's in the sidecar .<file>.flatql/ beside it, a directory's in it.
  local meta = (dir or ".") .. "/." .. (base or v) .. ".flatql"
  if not single then
    root, meta = v, v .. "/.flatql"
  end
  local tables = {}
  for _, n in ipairs(names_of(dbs, schema)) do
    local _, def, st = dbs:find(schema, n)
    if sheets and not def.view and not def.foreign then
      tables[#tables + 1] = { sc = sc, def = def, st = st }
    elseif not def.view and not sheets then
      local text, name = canonical(d, sc, def, st, not root and (base or v) or nil)
      writes[#writes + 1] = { path = root and (root .. "/" .. name) or v, text = text }
    end
  end
  if sheets then
    local text = d:workbook_copy(sc, base or v, ext, tables)
    writes[1] = { path = v, text = text }
  end
  local jsonfmt = assert(dbs.realm:format("json"))
  local metas = {}
  for t, rows in pairs(metadata_rows(d, sc)) do
    for _, r in ipairs(sheets and not source and t == "tables" and rows or {}) do
      if r[4] ~= NULL then
        r[4], r[5] = ext, NULL -- (another format's options are not this one's)
      end
    end
    if #rows > 0 then
      local e = storage.empty(jsonfmt, assert(catalog.system_def(t)), {})
      e.rows = rows
      storage.sync(e)
      metas[#metas + 1] = { path = meta .. "/" .. t .. ".json", text = storage.text(e) }
    end
  end
  -- The values of its sequences (sequence.lua): the copy goes on from them.
  local seq = require("flatql.sequence")
  local ids, vals = {}, {}
  for _, row in ipairs(d.catalog.rows.sequences) do
    if row[1] == sc then
      local cur = seq.current({ d = d, sc = sc, row = row, schema = schema })
      if cur then
        local id = tostring(row[seq.C.seqvalue])
        ids[#ids + 1], vals[id] = id, cur
      end
    end
  end
  if #ids > 0 then
    metas[#metas + 1] = { path = meta .. "/sequence_values.json", text = seq.encode(ids, vals) }
  end
  table.sort(metas, function(a, b)
    return a.path < b.path
  end)
  local function must(ok, err)
    if not ok then
      E.raise("IOERR", "%s", tostring(err))
    end
  end
  if root then
    must(fs.mkdir(root))
  end
  if #metas > 0 then
    must(fs.mkdir(meta))
  end
  for _, w in ipairs(writes) do
    must(fs.write(w.path, w.text))
  end
  for _, w in ipairs(metas) do
    must(fs.write(w.path, w.text))
  end
  return 0
end

---Run a VACUUM statement: { name?, schema?, into? }; returns 0.
---@param session table
---@param s table
---@param param fun(e: table): any
---@return integer
function M.run(session, s, param)
  if s.into then
    return into(session, s, param)
  end
  local dbs = session.dbs
  local schema, tname
  if s.schema then
    schema, tname = dbs:need_database(s.schema), s.name
  elseif s.name then
    schema = dbs:database(s.name)
    if not schema then
      local ok, sc, def = pcall(dbs.find, dbs, nil, s.name)
      if not ok then
        E.raise("ERROR", "unknown database %s", s.name) -- SQLite's, a table being flatql's
      end
      schema, tname = sc, def.name
    end
  else
    schema = "main"
  end
  if dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  if schema ~= "flatql" and dbs:is_system(schema) then
    E.raise("ERROR", "the views of %s are computed: they have no files", schema)
  elseif schema == "flatql" then
    local only = tname and lower(tname)
    if only and not catalog.system_def(only) then
      E.raise("ERROR", "table flatql.%s is computed: it has no file", tname)
    end
    vacuum_system(session, only)
  elseif tname then
    vacuum_table(session, schema, tname)
  else
    for _, n in ipairs(names_of(dbs, schema)) do
      vacuum_table(session, schema, n)
    end
  end
  return 0
end

return M
