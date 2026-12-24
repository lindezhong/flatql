-- flatql_fdw's handler: postgres_fdw without the network. A server is another flatql
-- database (its option path: a directory or a file; none: the database itself), opened in
-- the session as a database of its own that SQL does not name (Dbs:attach hidden) and
-- committed with the others, atomically: no transaction hooks, the journal undoes its
-- changes as any database's. A foreign table is a table (or view) of it: schema_name
-- (default the foreign table's database's name), table_name (default its name), and a
-- column's column_name (default its name), postgres_fdw's options.
--
-- A row is the remote table's row itself (postgres_fdw's ctid): a scan gives a copy keyed
-- by the local columns' names, remembered with the row it is of; an UPDATE or DELETE of it
-- is a statement on the remote table that changes that row only (s.only), so that its
-- constraints, indexes, triggers and foreign keys act there, as a remote PostgreSQL's do.
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")

local lower, quote = catalog.lower, catalog.quote_name
local NULL = T.NULL

local remote_of = setmetatable({}, { __mode = "k" }) -- a row given -> the remote row

-- f(...) with the servers' databases named (Dbs:database): the handler's own statements.
local function internal(dbs, f, ...)
  dbs.internal = (dbs.internal or 0) + 1
  local ok, a, b, c = pcall(f, ...)
  dbs.internal = dbs.internal - 1
  if not ok then
    error(a, 0)
  end
  return a, b, c
end

local function fs_of(dbs)
  local o = dbs.attach_opts
  return dbs.fs or (o and o.fs and o.fs())
end

local function normal(fs, path)
  local p = fs.abspath(path) or path
  return (p:gsub("[/\\]+$", ""))
end

-- Where a unit is opened: its directory, or its file.
local function root_of(dbs)
  local u = dbs.unit
  if u.kind == "dir" then
    return u.root
  elseif u.kind == "file" then
    return u.file
  end
  return nil
end

-- The database of the server: a function from a remote database's name to the session's
-- name for it. The database itself (no path), or one already open in the session, is used
-- as it is: two handles of one database in a session would write over each other.
local function server_db(ctx)
  local session = ctx._session
  local top, d = session.dbs, ctx._unit
  local function of(unit)
    if unit == top then
      return function(name)
        local sc = top:database(name)
        if not sc or sc == "flatql" then
          E.raise("ERROR", 'schema "%s" is not present on foreign server "%s"', name, ctx.server)
        end
        return sc
      end
    end
    local key
    for _, a in ipairs(top.attached) do
      if a.dbs == unit then
        key = a.key
      end
    end
    return function(name)
      if lower(name) ~= "main" then
        E.raise("ERROR", 'schema "%s" is not present on foreign server "%s"', name, ctx.server)
      end
      return key
    end
  end
  local path = ctx.options.server.path
  if not path then
    return of(d)
  end
  local fs = fs_of(top)
  if not fs then
    E.raise("CANTOPEN", 'could not connect to server "%s": no file system backend', ctx.server)
  end
  local absolute = path:match("^[/\\]") or path:match("^%a:[/\\]")
  local base = d.unit.kind ~= "memory" and d.unit.root or nil
  local want = normal(fs, (absolute or not base) and path or (base .. "/" .. path))
  local units = { top }
  for _, a in ipairs(top.attached) do
    units[#units + 1] = a.dbs
  end
  for _, u in ipairs(units) do
    local r = root_of(u)
    if r then
      r = normal(fs, r)
      if r == want then
        return of(u)
      elseif r:sub(1, #want + 1) == want .. "/" or want:sub(1, #r + 1) == r .. "/" then
        E.raise(
          "ERROR",
          'could not connect to server "%s": %s is within a database this session has open, '
            .. "or holds one (name that database's own path)",
          ctx.server,
          path
        )
      end
    end
  end
  -- Lower case, as Dbs:attach keys names: the path in hex, so that paths that differ in
  -- case only (two directories where names have case) are two keys.
  local key = ".fdw:"
    .. lower(ctx.server)
    .. ":"
    .. want:gsub(".", function(c)
      return ("%02x"):format(c:byte())
    end)
  if not top.by_attached[key] then
    local ok, err = pcall(top.attach, top, want, key, true)
    if not ok then
      E.raise(
        "CANTOPEN",
        'could not connect to server "%s": %s',
        ctx.server,
        E.is(err) and err.message or tostring(err)
      )
    end
  end
  return of(top.by_attached[key].dbs)
end

-- schema_name's default: the foreign table's database's name, as that database's own
-- server sees it (postgres_fdw: the foreign table's schema's): an attached database's own
-- name for itself is main.
local function default_schema(ctx)
  if not ctx.options.server.path and ctx._unit ~= ctx._session.dbs then
    return "main"
  end
  return ctx.schema
end

-- The remote table of a foreign table: the session's name for its database, its
-- definition and store, and for each local column the remote column's place (none for a
-- column generated here).
local function remote(ctx)
  local session = ctx._session
  local top = session.dbs
  local map = server_db(ctx)
  local o = ctx.options.table
  local rschema = o.schema_name or default_schema(ctx)
  local rname = o.table_name or ctx.table
  local sc = map(rschema)
  local ok, _, def, st = pcall(internal, top, top.find, top, sc, rname)
  if not ok or not def then
    E.raise(
      "ERROR",
      'relation "%s.%s" does not exist on foreign server "%s"',
      rschema,
      rname,
      ctx.server
    )
  elseif def == ctx._def then
    E.raise("ERROR", 'foreign table "%s" refers to itself', ctx.table)
  end
  local columns = def.columns
  if def.view then
    columns = internal(top, function()
      local planner = require("flatql.planner")
      return planner.view_def(session, sc, def).columns
    end)
  end
  local by_name = {}
  for i, c in ipairs(columns) do
    by_name[lower(c.name)] = i
  end
  local cols, names = {}, {}
  for i, c in ipairs(ctx.columns) do
    if not ctx._def.columns[i].generated then
      local n = c.options.column_name or c.name
      local k = by_name[lower(n)]
      if not k then
        E.raise(
          "ERROR",
          'column "%s" of relation "%s.%s" does not exist on foreign server "%s"',
          n,
          rschema,
          rname,
          ctx.server
        )
      end
      cols[i], names[i] = k, columns[k].name
    end
  end
  return {
    schema = sc,
    label = rschema .. "." .. rname,
    name = def.name,
    def = def,
    st = not def.view and not def.foreign and st or nil,
    cols = cols,
    names = names,
  }
end

-- The copy of a remote row the handler gives: by the local columns' names.
local function copy(ctx, r, row)
  local x = {}
  for i, k in pairs(r.cols) do
    x[ctx.names[i]] = row[k]
  end
  remote_of[x] = row
  return x
end

local function target(r)
  return quote(r.schema) .. "." .. quote(r.name)
end

-- A statement on the remote table, a level deeper (executor.nested); extra: s.only,
-- s.capture.
local function run(ctx, sql, values, extra)
  local top = ctx._session.dbs
  local st = require("flatql.parser").parse(sql)[1]
  for k, v in pairs(extra or {}) do
    st[k] = v
  end
  local function param(e)
    local v = values[e.index]
    if v == nil then
      return NULL
    end
    return v
  end
  return internal(top, require("flatql.executor").nested, ctx._session, st, param)
end

-- The row a statement of the handler wrote last, as the remote table has it now (its
-- triggers may have changed it since).
local function written(ctx, r, capture)
  local row = capture[#capture]
  if not row then
    return nil
  end
  row = require("flatql.trigger").current(ctx._session, row)
  return row and copy(ctx, r, row) or nil
end

local function the_row(ctx, r, old, op)
  local row = remote_of[old]
  if not row then
    E.raise(
      "ERROR",
      'cannot %s foreign table "%s": %s on server "%s" is not a table',
      op,
      ctx.table,
      r.label,
      ctx.server
    )
  end
  return row
end

local function boolean(name, value)
  return require("flatql.med").boolean(name, value)
end

local IMPORT = {
  import_collate = true,
  import_default = false,
  import_generated = true,
  import_not_null = true,
}

return {
  scan = function(ctx)
    local r = remote(ctx)
    local out = {}
    if r.st then
      for n, row in ipairs(r.st.rows) do
        out[n] = copy(ctx, r, row)
      end
      return out
    end
    -- A view or a foreign table there: its rows by a query (not to be written).
    local list, at = {}, {}
    for i, k in pairs(r.cols) do
      at[#at + 1] = i
      list[#list + 1] = quote(r.names[i])
      local _ = k
    end
    if #list == 0 then
      list[1] = "NULL"
    end
    local rows = run(ctx, "SELECT " .. table.concat(list, ", ") .. " FROM " .. target(r), {})
    for n, row in ipairs(rows) do
      local x = {}
      for j, i in ipairs(at) do
        x[ctx.names[i]] = row[j]
      end
      out[n] = x
    end
    return out
  end,

  insert = function(ctx, values)
    local r = remote(ctx)
    local names, marks, vals = {}, {}, {}
    for i in pairs(r.cols) do
      names[#names + 1] = quote(r.names[i])
      vals[#vals + 1] = values[i]
      marks[#marks + 1] = "?"
    end
    local sql = "INSERT INTO " .. target(r)
    if #names == 0 then
      sql = sql .. " DEFAULT VALUES"
    else
      sql = sql
        .. " ("
        .. table.concat(names, ", ")
        .. ") VALUES ("
        .. table.concat(marks, ", ")
        .. ")"
    end
    local capture = {}
    run(ctx, sql, vals, { capture = capture })
    return written(ctx, r, capture)
  end,

  update = function(ctx, old, values)
    local r = remote(ctx)
    local row = the_row(ctx, r, old, "update")
    -- The columns whose values change (postgres_fdw sets the statement's); all when none
    -- do, so that the remote UPDATE still runs (its triggers fire).
    local sets, vals = {}, {}
    local function add(i)
      sets[#sets + 1] = quote(r.names[i]) .. " = ?"
      vals[#vals + 1] = values[i]
    end
    for i, k in pairs(r.cols) do
      if values[i] ~= row[k] then
        add(i)
      end
    end
    if #sets == 0 then
      for i in pairs(r.cols) do
        add(i)
      end
    end
    if #sets == 0 then
      return nil
    end
    local capture = {}
    run(
      ctx,
      "UPDATE " .. target(r) .. " SET " .. table.concat(sets, ", "),
      vals,
      { only = { row }, capture = capture }
    )
    return written(ctx, r, capture)
  end,

  delete = function(ctx, old)
    local r = remote(ctx)
    local row = the_row(ctx, r, old, "delete from")
    run(ctx, "DELETE FROM " .. target(r), {}, { only = { row } })
  end,

  -- postgres_fdw's updatable: the table's, else the server's, else true.
  updatable = function(ctx)
    local v = ctx.options.table.updatable or ctx.options.server.updatable
    return v == nil or boolean("updatable", v)
  end,

  explain = function(ctx)
    local o = ctx.options.table
    return ("Remote Table: %s.%s"):format(
      o.schema_name or default_schema(ctx),
      o.table_name or ctx.table
    )
  end,

  -- postgres_fdw's postgresImportForeignSchema: a CREATE FOREIGN TABLE of each table and
  -- view of the remote database, its columns with column_name, their types, NOT NULL,
  -- COLLATE, generated expressions and (import_default) defaults; no keys, no CHECKs.
  import = function(ctx, stmt)
    local session = ctx._session
    local top = session.dbs
    local flags = {}
    for k, v in pairs(IMPORT) do
      flags[k] = v
    end
    for name, value in pairs(stmt.options) do
      if IMPORT[name] == nil then
        E.raise("ERROR", 'invalid option "%s"', name)
      end
      flags[name] = boolean(name, value)
    end
    local sc = server_db(ctx)(stmt.remote_schema)
    local u, inner = top:unit_of(sc)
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
    local info = u.dirs and u.dirs[inner]
    for _, f in pairs(info and info.files or {}) do
      add(f.name)
    end
    table.sort(names, function(a, b)
      return lower(a) < lower(b)
    end)
    local out = {}
    for _, n in ipairs(names) do
      local _, def = internal(top, top.find, top, sc, n)
      local columns = def.columns
      if def.view then
        columns = internal(top, function()
          return require("flatql.planner").view_def(session, sc, def).columns
        end)
      end
      local cols = {}
      for i, c in ipairs(columns) do
        local g = flags.import_generated and c.generated or nil
        cols[#cols + 1] = not c.hidden
            and {
              name = c.name,
              type = c.type,
              -- As declared: not the rowid's (an INTEGER PRIMARY KEY's, never NULL there).
              notnull = flags.import_not_null and c.notnull and def.rowid ~= i or nil,
              default_sql = flags.import_default and not c.generated and c.default_sql or nil,
              collation = flags.import_collate and c.collation or nil,
              generated = g and { sql = g.sql, stored = g.stored } or nil,
              fdw_options = { { "column_name", c.name } },
            }
          or nil
      end
      out[#out + 1] = catalog.create_sql({
        name = def.name,
        columns = cols,
        foreign = {
          server = ctx.server,
          options = { { "schema_name", stmt.remote_schema }, { "table_name", def.name } },
        },
      })
    end
    return out
  end,
}
