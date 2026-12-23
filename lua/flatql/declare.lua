-- CREATE EXTENSION, DROP EXTENSION, and the declarations a table or view makes of the
-- extensions it uses (design 16.4, 2b X3). A unit records its extensions in
-- flatql.extensions (.flatql/extensions.json), enabled whenever it is opened
-- (databases.lua); this module changes that record inside the statement's transaction,
-- the realm following it, and a ROLLBACK undoing both.
local M = {}

local E = require("flatql.error")
local parser = require("flatql.parser")
local extension = require("flatql.extension")
local xtype = require("flatql.xtype")

---Tell the handle's user something (a notice): opts.on_event, else db:events().
---@param session table
---@param kind string
---@param fmt string
function M.notify(session, kind, fmt, ...)
  local ev = { kind = kind, message = fmt:format(...) }
  if kind == "warning" and session.diagnostics then
    require("flatql.diagnostics").warned(session, ev.message)
  end
  if session.on_event then
    session.on_event(ev)
  elseif session.events_queue then
    local q = session.events_queue
    q[#q + 1] = ev
  end
end

---Give the notices the realm keeps (those of opening a database: an ATTACH's too).
---@param session table
function M.flush(session)
  local q = session.dbs.realm.notices
  if #q == 0 then
    return
  end
  session.dbs.realm.notices = {}
  for _, ev in ipairs(q) do
    M.notify(session, ev.kind, "%s", ev.message)
  end
end

-- The functions and collations an expression (or a whole statement) names.
local function refs(node, out, seen)
  if type(node) ~= "table" or seen[node] then
    return out
  end
  seen[node] = true
  if node.kind == "call" and type(node.name) == "string" then
    out.functions[node.name:lower()] = true
  elseif node.kind == "collate" and type(node.collation) == "string" then
    out.collations[node.collation:lower()] = true
  elseif node.kind == "cast" and type(node.type) == "string" then
    local t = xtype.parse(node.type)
    if t then
      out.types[t] = true
    end
  end
  for _, v in pairs(node) do
    if type(v) == "table" and getmetatable(v) == nil then
      refs(v, out, seen)
    end
  end
  return out
end

local function new_refs()
  return { functions = {}, collations = {}, formats = {}, types = {}, index_types = {} }
end

-- What a CREATE TABLE names: its format, collations, and the functions of its DEFAULTs and
-- CHECKs.
local function table_refs(s, format)
  local out = new_refs()
  if format then
    out.formats[format:lower()] = true
  end
  for _, c in ipairs(s.columns) do
    if c.collate then
      out.collations[c.collate:lower()] = true
    end
    local t = c.type and xtype.parse(c.type)
    if t then
      out.types[t] = true
    end
  end
  for _, u in ipairs(s.primary_key and { s.primary_key } or {}) do
    for _, k in ipairs(u.columns) do
      if k.collate then
        out.collations[k.collate:lower()] = true
      end
    end
  end
  for _, u in ipairs(s.unique or {}) do
    for _, k in ipairs(u.columns) do
      if k.collate then
        out.collations[k.collate:lower()] = true
      end
    end
  end
  local seen = {}
  for _, c in ipairs(s.columns) do
    refs(c.default, out, seen)
  end
  for _, c in ipairs(s.checks or {}) do
    refs(c.expr, out, seen)
  end
  return out
end

-- The extensions that provide what refs names.
local function owners(realm, r)
  local out, set = {}, {}
  local function add(name)
    if name and not set[name] then
      set[name] = true
      out[#out + 1] = name
    end
  end
  for n in pairs(r.functions) do
    add(realm:owner("functions", n))
    add(realm:owner("aggregates", n))
  end
  for n in pairs(r.collations) do
    add(realm:owner("collations", n))
  end
  for n in pairs(r.formats) do
    add(realm:owner("formats", n))
  end
  for n in pairs(r.types) do
    add(realm:owner("types", n))
  end
  for n in pairs(r.index_types) do
    add(realm:owner("index_types", n))
  end
  table.sort(out)
  return out
end

local function provides_formats(pkg)
  for _, p in ipairs(pkg.provides) do
    if p.kind == "formats" then
      return true
    end
  end
  return false
end

-- Declare an extension in a unit (d: the unit's Dbs), its requires first: declared too
-- with opts.cascade, else they must be already. opts: { version, cascade, by }.
local function declare(session, d, name, opts)
  local realm = d.realm
  local was = realm.packages[name]
  local pkg = was or extension.find(realm:fs(), realm.extension_path, name)
  if not pkg then
    realm:enable(name, "declared") -- raises: not in the search path
  end
  ---@cast pkg -nil
  if not d.catalog:extension(name) then
    -- A data type for a column declared before it: its values were read as another type.
    for _, p in ipairs(pkg.provides) do
      if p.kind == "types" then
        for _, row in ipairs(d.catalog.rows.columns) do
          if type(row[5]) == "string" and xtype.parse(row[5]) == p.name then
            E.raise(
              "ERROR",
              "cannot create extension %s: column %s.%s is of the type %s, declared before "
                .. "it (drop or change the column first)",
              name,
              row[2],
              row[4],
              row[5]
            )
          end
        end
      end
    end
  end
  for _, req in ipairs(pkg.requires) do
    req = req:lower()
    if not d.catalog:extension(req) then
      if not opts.cascade then
        E.raise("ERROR", 'required extension "%s" is not installed', req)
      end
      declare(session, d, req, opts)
      M.notify(session, "notice", 'installing required extension "%s"', req)
    end
  end
  local before = was and { scope = was.scope, extversion = was.extversion }
  local unavailable = realm.unavailable[name]
  pkg = realm:enable(name, "declared")
  if opts.version and opts.version ~= pkg.version and name == opts.target then
    if not before then
      realm:disable(name)
    else
      pkg.scope = before.scope
    end
    E.raise(
      "ERROR",
      'extension "%s" has no version "%s" (its code in %s is version %s)',
      name,
      opts.version,
      pkg.dir,
      pkg.version
    )
  end
  pkg.extversion = pkg.version
  realm.unavailable[name] = nil
  local undo = d.catalog:add_extension(name, pkg.version)
  local formats = provides_formats(pkg)
  if formats and not before then
    session.dbs:rescan()
  end
  session.journal:push(function()
    undo()
    if before then
      pkg.scope, pkg.extversion = before.scope, before.extversion
    else
      realm:disable(name)
      if formats then
        session.dbs:rescan()
      end
    end
    realm.unavailable[name] = unavailable
  end)
end

-- The unit a statement of extensions acts on: the current database's.
local function unit(session)
  local dbs = session.dbs
  if dbs.readonly or dbs:readonly_schema(dbs.current) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  return (dbs:unit_of(dbs.current))
end

---CREATE EXTENSION [IF NOT EXISTS] name [VERSION v] [CASCADE].
function M.create(session, s)
  local d = unit(session)
  local name = s.name:lower()
  if d.catalog:extension(name) then
    if s.if_not_exists then
      M.notify(session, "notice", 'extension "%s" already exists, skipping', name)
      return 0
    end
    E.raise("ERROR", 'extension "%s" already exists', name)
  end
  declare(session, d, name, { version = s.version, cascade = s.cascade, target = name })
  return 0
end

-- What a table's or view's definition names (its format: ext, for a table without one
-- recorded): formats, collations, functions of DEFAULTs, CHECKs and its query.
local function def_refs(def, ext)
  local r = new_refs()
  if def.view then
    local ok, st = pcall(parser.parse, def.sql)
    if ok then
      refs(st, r, {})
    end
    return r
  end
  local format = def.format or ext
  if format then
    r.formats[format:lower()] = true
  end
  for _, c in ipairs(def.columns) do
    if c.collation and c.collation ~= "type:char" then
      r.collations[(c.collation:lower():gsub("^pad:", ""))] = true
    end
    local t = c.type and xtype.parse(c.type)
    if t then
      r.types[t] = true
    end
    if c.default_sql then
      local ok, st = pcall(parser.parse, "SELECT " .. c.default_sql)
      if ok then
        refs(st, r, {})
      end
    end
  end
  for _, ix in ipairs(def.indexes or {}) do
    for _, coll in pairs(ix.colls) do
      if type(coll) == "string" and not coll:find("^type:") then -- type:semver: the column's type
        r.collations[(coll:lower():gsub("^pad:", ""))] = true
      end
    end
    if ix.type then
      r.index_types[ix.type:lower()] = true
    end
  end
  for _, c in ipairs(def.checks or {}) do
    local ok, st = pcall(parser.parse, "SELECT " .. c.sql)
    if ok then
      refs(st, r, {})
    end
  end
  return r
end

---The extensions a table's or view's definition uses (ext: a table's file extension).
---@param realm table
---@param def table
---@param ext string?
---@return string[]
function M.owners_of(realm, def, ext)
  if def.uses == nil or def.uses_gen ~= realm.generation then
    def.uses, def.uses_gen = owners(realm, def_refs(def, ext)), realm.generation
  end
  return def.uses
end

-- What a unit has that uses an extension: "table t", "view v" (each of its tables and views
-- read again: their formats, collations, DEFAULTs, CHECKs, queries).
local function dependents(d, name)
  local realm, out = d.realm, {}
  for _, row in ipairs(d.catalog.rows.tables) do
    local schema, tname = row[1], row[2]
    if schema ~= "temp" and type(tname) == "string" and row[3] ~= "trigger" then
      local def = d.catalog:def(schema, tname)
      local r = def and def_refs(def) or new_refs()
      for _, o in ipairs(owners(realm, r)) do
        if o == name then
          out[#out + 1] = (def and def.view and "view " or "table ")
            .. (schema == "main" and "" or (schema .. "."))
            .. tname
        end
      end
    end
  end
  for _, row in ipairs(d.catalog.rows.collations) do
    local r = new_refs()
    r.collations[tostring(row[3]):lower()] = true
    if owners(realm, r)[1] == name then
      out[#out + 1] = "collation " .. (row[1] == "main" and "" or (row[1] .. ".")) .. row[2]
    end
  end
  return out
end

---ALTER EXTENSION [db.]name UPDATE [TO v] (design 16.4, 16.7); s.auto: the automatic
---upgrade at open (no downgrade step).
function M.alter(session, s)
  local dbs = session.dbs
  local schema = s.schema and dbs:need_database(s.schema) or dbs.current
  if dbs.readonly or dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  local d = dbs:unit_of(schema)
  return require("flatql.upgrade").run(session, d, s.name, s.version, not s.auto)
end

---DROP EXTENSION [IF EXISTS] name [RESTRICT]: refused while another declared extension
---requires it or a table or view uses it (PostgreSQL's RESTRICT).
function M.drop(session, s)
  local d = unit(session)
  local realm = d.realm
  local name = s.name:lower()
  local version = d.catalog:extension(name)
  if not version then
    if s.if_exists then
      M.notify(session, "notice", 'extension "%s" does not exist, skipping', name)
      return 0
    end
    E.raise("ERROR", 'extension "%s" does not exist', name)
  end
  for _, e in ipairs(d.catalog:extensions()) do
    local pkg = realm.packages[e.name]
    for _, req in ipairs(pkg and pkg.requires or {}) do
      if req:lower() == name then
        E.raise("ERROR", "cannot drop extension %s because extension %s requires it", name, e.name)
      end
    end
  end
  local deps = dependents(d, name)
  if #deps > 0 then
    E.raise(
      "ERROR",
      "cannot drop extension %s because %s %s on it",
      name,
      table.concat(deps, ", "),
      #deps == 1 and "depends" or "depend"
    )
  end
  local pkg = realm.packages[name]
  local unavailable = realm.unavailable[name]
  local undo = d.catalog:remove_extension(name)
  realm:disable(name)
  realm.unavailable[name] = nil
  local formats = pkg and provides_formats(pkg)
  if formats then
    session.dbs:rescan()
  end
  session.journal:push(function()
    undo()
    realm.unavailable[name] = unavailable
    if pkg then
      realm.packages[name] = nil
      realm:enable(name, pkg.scope).extversion = pkg.extversion
      if formats then
        session.dbs:rescan()
      end
    end
  end)
  return 0
end

-- Declare in d each extension of a session's (LOAD) that a definition names.
local function adopt(session, d, r, what)
  local realm = d.realm
  for _, name in ipairs(owners(realm, r)) do
    if not d.catalog:extension(name) then
      declare(session, d, name, { cascade = true })
      M.notify(
        session,
        "notice",
        "extension %s is now declared in this database (by %s): it loads whenever the "
          .. "database is opened",
        name,
        what
      )
    end
  end
end

---After a CREATE TABLE: the extensions it uses are the unit's.
function M.table_created(session, d, sc, s, format)
  if sc == "temp" then
    return
  end
  adopt(session, d, table_refs(s, format), "CREATE TABLE " .. s.name)
end

---After a CREATE COLLATION: that of its source.
function M.collation_created(session, d, sc, source, name)
  if sc == "temp" then
    return
  end
  local r = new_refs()
  r.collations[source] = true
  adopt(session, d, r, "CREATE COLLATION " .. name)
end

---After a CREATE VIEW: likewise, for the functions and collations its query names.
function M.view_created(session, d, sc, s)
  if sc == "temp" then
    return
  end
  adopt(session, d, refs(s.select, new_refs(), {}), "CREATE VIEW " .. s.name)
end

return M
