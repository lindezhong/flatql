-- One upgrade of an extension's data (design 16.7): ALTER EXTENSION [db.]x UPDATE [TO 'v'],
-- and the automatic upgrade when a database is opened (the same statement, run by
-- flatql.open). It runs inside the statement's transaction (EXCLUSIVE when it is one of
-- its own), so it commits as any write does, or changes nothing:
--
--   ① the path from the data's version to the code's (versions.lua; an automatic upgrade
--     takes no downgrade step)
--   ② the tables it affects: those in a format the extension provides
--   ③ each one's text as it is on disk
--   ④ its rows, read by the code (or the first step's decode_old when the format's text
--     changed), through every step's row hook in turn (nil deletes the row)
--   ⑤ checked as any write is (types, NOT NULL, CHECK, UNIQUE): the first that fails
--     fails the upgrade, naming the table and row
--   ⑥ written back: changed values in place (cst), the file whole when decode_old read
--     it; flatql.extensions' extversion set to the code's
--   ⑦ the files as they were backed up (backup.lua), by the same commit
--   ⑧ committed with the statement
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local storage = require("flatql.storage")
local databases = require("flatql.databases")
local versions = require("flatql.versions")
local declare = require("flatql.declare")

local NULL = T.NULL

-- The tables of a unit (d) in one of the formats (exts: file extension -> true): declared
-- ones and files: { sc, name }.
local function affected(d, exts)
  local out, seen = {}, {}
  local function add(sc, name)
    local key = sc .. "\0" .. name:lower()
    if not seen[key] then
      seen[key] = true
      out[#out + 1] = { sc = sc, name = name }
    end
  end
  for _, row in ipairs(d.catalog.rows.tables) do
    local sc, name = row[1], row[2]
    local data = row[3] == "table" or row[3] == "matview" -- one with a data file
    if sc ~= "temp" and data and type(row[4]) == "string" and exts[row[4]:lower()] then
      add(sc, name)
    end
  end
  local scs = {}
  for sc in pairs(d.dirs or {}) do
    scs[#scs + 1] = sc
  end
  table.sort(scs)
  for _, sc in ipairs(scs) do
    local names = {}
    for _, f in pairs(d.dirs[sc].files or {}) do
      if exts[f.ext] then
        names[#names + 1] = f.name
      end
    end
    table.sort(names)
    for _, n in ipairs(names) do
      add(sc, n)
    end
  end
  return out
end

-- A step's hook called on a row (by name), its error a flatql.Error.
local function run_hook(fn, row, ctx, what)
  local ok, r = pcall(fn, row, ctx)
  if not ok then
    if E.is(r) then
      error(r, 0)
    end
    E.raise("ERROR", "%s: %s", what, (tostring(r):gsub("^[^:\n]*:%d+: ", "")))
  end
  return r
end

-- A row through the path's row hooks: the new row (a list by column), or nil (deleted).
local function migrate(path, def, row, ctx)
  local named = {}
  for cid, c in ipairs(def.columns) do
    named[c.name] = row[cid]
  end
  for _, e in ipairs(path) do
    local step = e.step
    if step and step.d.row then
      ctx.require = step.require
      local r = run_hook(step.d.row, named, ctx, "upgrade " .. step.name .. ": row")
      if r == nil then
        return nil
      end
      named = r
    end
  end
  local out = {}
  for k in pairs(named) do
    if not def.by_name[tostring(k):lower()] then
      E.raise("ERROR", "the row has a column %s the table does not", tostring(k))
    end
  end
  for cid, c in ipairs(def.columns) do
    local v = named[c.name]
    if v == nil then
      v = NULL
    end
    out[cid] = v
  end
  return out
end

-- Rows that changed replaced, deleted ones removed, as UPDATE and DELETE do (executor).
local function update_store(session, d, def, st, path, ctx)
  local executor = require("flatql.executor")
  d:materialize(st)
  local old, kept = st.rows, {}
  local removed = {}
  for pos, row in ipairs(old) do
    ctx.row = pos
    local new = migrate(path, def, row, ctx)
    if new == nil then
      removed[#removed + 1] = row
    else
      for cid = 1, #def.columns do
        new[cid] = executor.store_value(def, cid, new[cid], session)
      end
      executor.check_row(session, def, new)
      kept[#kept + 1] = { old = row, new = new }
    end
  end
  for _, row in ipairs(old) do
    databases.remove_keys(st, row)
  end
  local rows = {}
  for i, k in ipairs(kept) do
    ctx.row = i
    databases.add_keys(st, k.new) -- UNIQUE: raises on a duplicate
    storage.replaced(st, k.old, k.new)
    rows[i] = k.new
  end
  local saved_max = st.maxid
  st.rows, st.maxid = rows, nil
  d:touch(st)
  session.journal:push(function()
    for _, row in ipairs(rows) do
      databases.remove_keys(st, row)
    end
    st.rows, st.maxid = old, saved_max
    for _, row in ipairs(old) do
      databases.add_keys(st, row)
    end
  end)
  return #removed
end

-- The file read by the old decoder and written whole by the new code.
local function rewrite_store(session, d, sc, name, decode_old, path, ctx)
  local executor = require("flatql.executor")
  local fmt = assert(d.realm:format(ctx.ext))
  local declared = d.catalog:def(sc, name)
  local text, err = d.fs.read(ctx.file)
  if not text then
    E.raise("IOERR", "%s", tostring(err))
  end
  -- The old text as a format that only reads, with the step's decoder.
  local old_fmt = setmetatable({
    level = "readonly",
    decode = function(t, c)
      c.require = decode_old.require
      return run_hook(
        decode_old.d.decode_old,
        t,
        c,
        "upgrade " .. decode_old.name .. ": decode_old"
      )
    end,
  }, { __index = fmt })
  local old = storage.load(text, old_fmt, {
    file = ctx.file,
    name = name,
    def = declared,
    options = declared and declared.format_options,
  })
  local def = old.def
  ctx.columns = storage.column_names(def)
  local st = storage.empty(fmt, def, { file = ctx.file, options = def.format_options })
  st.source, st.ext = text, ctx.ext -- the commit expects the old text there
  for pos, row in ipairs(old.rows) do
    ctx.row = pos
    local new = migrate(path, def, row, ctx)
    if new ~= nil then
      for cid = 1, #def.columns do
        new[cid] = executor.store_value(def, cid, new[cid], session)
      end
      executor.check_row(session, def, new)
      st.rows[#st.rows + 1] = new
    end
  end
  session.journal:push(d:replace_store(sc, name, st)) -- indexes: UNIQUE checked here
  return text
end

-- An error of the upgrade, saying where.
local function located(err, ctx)
  if not E.is(err) then
    err = { code = "ERROR", message = tostring(err) }
  end
  local where = ctx.table
      and (" table %s%s"):format(ctx.table, ctx.row and (", row " .. ctx.row) or "")
    or ""
  local e = E.new(
    err.code,
    ("upgrading extension %s from %s to %s:%s: %s"):format(
      ctx.extension,
      ctx.from,
      ctx.to,
      where,
      err.message
    )
  )
  error(e, 0)
end

---Upgrade an extension's data in a unit to the code's version.
---@param session table
---@param d table the unit's Dbs
---@param name string
---@param target string? TO 'v'
---@param manual boolean ALTER EXTENSION (downgrade steps allowed, with a notice)
---@return integer tables the number of tables rewritten
function M.run(session, d, name, target, manual)
  name = name:lower()
  local realm = d.realm
  local from = d.catalog:extension(name)
  if not from then
    E.raise("ERROR", 'extension "%s" does not exist', name)
  end
  local pkg = realm.packages[name] or realm:enable(name, "declared")
  local to = pkg.version
  if target and target ~= to then
    E.raise(
      "ERROR",
      'extension "%s" has no version "%s" (its code in %s is version %s)',
      name,
      target,
      pkg.dir,
      to
    )
  elseif from == to then
    E.raise("ERROR", 'version "%s" of extension "%s" is already installed', to, name)
  end
  local up, any = versions.paths(realm, pkg, from)
  local path = up or (manual and any) or nil
  if not path then
    E.raise(
      "ERROR",
      'extension "%s" has no update path from version "%s" to version "%s"%s',
      name,
      from,
      to,
      any and " without a downgrade (ALTER EXTENSION ... UPDATE takes one)" or ""
    )
  end
  ---@cast path -nil
  if versions.has_downgrade(path) then
    declare.notify(
      session,
      "warning",
      "extension %s: the update path %s goes through a downgrade",
      name,
      versions.show(from, path)
    )
  end
  local exts, decode_old = {}, nil
  for _, p in ipairs(pkg.provides) do
    if p.kind == "formats" then
      exts[p.name] = true
    end
  end
  for _, e in ipairs(path) do
    if e.step and e.step.d.decode_old and not decode_old then
      decode_old = e.step
    end
  end
  local ctx = { extension = name, from = from, to = to, types = T }
  local tables, originals = {}, {}
  d.upgrading = name
  local ok, err = pcall(function()
    for _, t in ipairs(affected(d, exts)) do
      ctx.table, ctx.row, ctx.schema = t.name, nil, t.sc
      if decode_old then
        -- The new code may not read the old text: the step's decoder does.
        local f = d:data_file(t.sc, t.name)
        if f then
          ctx.file, ctx.ext = f.path, f.ext
          local text = rewrite_store(session, d, t.sc, t.name, decode_old, path, ctx)
          tables[#tables + 1] = t.name
          originals[#originals + 1] = { path = f.path, text = text }
        end
      else
        local _, def, st = d:find(t.sc, t.name)
        ctx.columns, ctx.ext, ctx.file = storage.column_names(def), st and st.ext, st and st.file
        if st and st.file and d.fs.exists(st.file) == "file" then
          local text = st.source or d.fs.read(st.file)
          update_store(session, d, def, st, path, ctx)
          tables[#tables + 1] = t.name
          originals[#originals + 1] = { path = st.file, text = text }
        end
      end
    end
  end)
  d.upgrading = nil
  if not ok then
    located(err, ctx)
  end
  ctx.table = nil
  local id = require("flatql.backup").take(session, d, name, from, to, originals)
  session.journal:push(d.catalog:set_extension(name, to))
  local state, extversion = d.ext_state[name], pkg.extversion
  d.ext_state[name] = { state = "enabled", version = to, code = to }
  pkg.extversion = to
  session.journal:push(function()
    d.ext_state[name], pkg.extversion = state, extversion
  end)
  declare.notify(
    session,
    "notice",
    "extension %s upgraded from %s to %s (%s%s)",
    name,
    from,
    to,
    #tables > 0 and ("tables: " .. table.concat(tables, ", ")) or "no table to rewrite",
    id and ("; backup " .. id) or ""
  )
  return #tables
end

return M
