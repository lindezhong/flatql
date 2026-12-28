-- The command line (ARCHITECTURE.md#cli, design 6): sqlite3's, on flatql databases.
--   flatql [OPTIONS] [PATH] [SQL | .COMMAND]...
-- With SQL or dot commands after the path it runs them and exits; else it reads stdin: a
-- REPL with prompts on a terminal, statements one after another otherwise. A statement
-- ends where sqlite3_complete says (complete.lua). Output goes through an output mode
-- (cli/modes/<name>.lua, found in the realm: design 16.12).
local M = {}

local flatql = require("flatql")
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local dbcopy = require("flatql.dbcopy")
local executor = require("flatql.executor")
local parser = require("flatql.parser")
local realm = require("flatql.realm")
local storage = require("flatql.storage")
local complete = require("flatql.complete").complete

local NULL = T.NULL

local USAGE = [[
Usage: flatql [OPTIONS] [PATH] [SQL | .COMMAND]...
PATH is a directory, a .json/.jsonc/.csv/.yaml/.yml/.xlsx/.xlsm file or :memory: (the
default).
OPTIONS:
   -bail                stop at the first error
   -batch               no prompts, even on a terminal
   -cmd COMMAND         run COMMAND (SQL or a dot command) before reading stdin
   -csv, -json, -line, -list, -table, -yaml   the output mode (default list)
   -check-ext DIR       check the extension package DIR (for its author), then exit
   -ext-dir DIR         look for extensions in DIR (more than once: in that order)
   -format FORMAT       the format of new tables (default json)
   -header, -noheader   column names on or off (list and csv modes)
   -help                show this message
   -interactive         prompts, even when stdin is not a terminal
   -meta DIR            one file's metadata directory (default .FILE.flatql/ beside it)
   -nullvalue TEXT      text for NULL values (default "")
   -readonly            open the database read-only
   -separator SEP       the list mode's separator (default |)
   -version             show flatql's version
]]

local HELP = [[
.changes on|off          show the rows each line of SQL changed
.databases               the databases, their files, the current one
.eqp on|off              show each statement's EXPLAIN QUERY PLAN before its result
.exit ?CODE?             exit (with CODE)
.headers on|off          column names on or off (list and csv modes)
.help                    this message
.import FILE TABLE       the rows of a .json/.csv/.yaml FILE into TABLE (made if new)
.load NAME               load the extension NAME for this session (LOAD NAME)
.mode ?MODE?             the output mode: csv, json, line, list, table, yaml
.nullvalue TEXT          text for NULL values
.open ?--readonly? PATH  close this database and open PATH
.output ?FILE?           send output to FILE, or back to the screen
.print TEXT...           print TEXT
.quit                    exit
.read FILE               run the SQL and commands of FILE
.restore ID ?DB?         restore the backup ID of an upgrade (flatql.backups)
.save PATH               copy the main database's tables to a directory database PATH
.schema ?PATTERN?        the CREATE TABLE statements (of tables LIKE PATTERN)
.separator SEP           the list mode's separator
.show                    the current settings
.tables ?PATTERN?        the tables (LIKE PATTERN)
.timeout MS              wait up to MS milliseconds for another process's commit
.timer on|off            show each statement's CPU time
.use NAME                make NAME the current database (as USE)
]]

-- Output -------------------------------------------------------------------------------

local function write(S, ...)
  S.out:write(...)
end

local function report(S, err, line)
  local msg = E.is(err) and (err --[[@as flatql.Error]]).message or tostring(err)
  if line and not S.interactive then
    S.env.stderr:write(("Error: near line %d: %s\n"):format(line, msg))
  else
    S.env.stderr:write("Error: " .. msg .. "\n")
  end
  S.failed = true
end

local function text_of(S)
  return function(v)
    if v == NULL then
      return S.nullvalue
    end
    return T.totext(v)
  end
end

-- The realm modes and formats are found in: the open database's (with its extensions).
local function realm_of(S)
  return S.db and S.db.dbs.realm or S.realm
end

-- more: what gives the rows one at a time, when they are no list (spill.lua).
local function show(S, names, rows, more)
  local mode = assert(realm_of(S):mode(S.mode))
  local opts = {
    names = names,
    separator = S.separator,
    nullvalue = S.nullvalue,
    text = text_of(S),
    state = {},
  }
  if mode.header and (S.headers or mode.always_header) then
    write(S, mode.header(names, opts))
  end
  if more then
    for row in more do
      write(S, mode.row(row, opts))
    end
  else
    for _, row in ipairs(rows) do
      write(S, mode.row(row, opts))
    end
  end
  if mode.footer then
    write(S, mode.footer(opts))
  end
end

local function no_params()
  return NULL
end

-- An EXPLAIN QUERY PLAN result as SQLite's shell draws it, in every mode (qrf.c
-- qrfEqpRender): QUERY PLAN, then each line under its parent; nothing without lines.
local function draw_plan(S, rows)
  if #rows == 0 then
    return
  end
  local out = { "QUERY PLAN\n" }
  local function level(parent, prefix)
    local kids = {}
    for _, r in ipairs(rows) do
      if r[2] == parent then
        kids[#kids + 1] = r
      end
    end
    for i, r in ipairs(kids) do
      local more = i < #kids
      out[#out + 1] = prefix .. (more and "|--" or "`--") .. r[4] .. "\n"
      level(r[1], prefix .. (more and "|  " or "   "))
    end
  end
  level(0, "")
  write(S, table.concat(out))
end

-- SQL ----------------------------------------------------------------------------------

local function need_db(S)
  if not S.db then
    E.raise("MISUSE", "no database is open: .open PATH")
  end
  return S.db
end

-- Run the statements of sql (from input line `line`, for errors); false on an error.
local function run_sql(S, sql, line)
  local ok, err = E.pcall(function()
    local db = need_db(S)
    for _, s in ipairs(parser.parse(sql)) do
      if S.eqp and s.kind ~= "explain" then
        draw_plan(S, executor.run(db, { kind = "explain", stmt = s }, no_params).rows)
      end
      local t0 = os.clock()
      local res = executor.program(db, s, no_params, nil, nil, s.kind == "select")
      if s.kind == "explain" then
        draw_plan(S, res.rows)
      elseif res.names then
        show(S, res.names, res.rows, res.more)
      end
      if S.timer then
        write(S, ("Run Time: cpu %.6f\n"):format(os.clock() - t0))
      end
    end
    if S.changes then
      -- shell.c shell_exec: once for the line's statements, when none failed.
      write(S, ("changes: %d   total_changes: %d\n"):format(db:changes(), db:total_changes()))
    end
  end)
  if not ok then
    local l = line
    if l and E.is(err) and err.line and err.file == "<sql>" then
      l = l + err.line - 1
    end
    report(S, err, l)
    return false
  end
  return true
end

-- The rows of a query as lists of values (for the dot commands).
local function query(S, sql, params)
  local db = need_db(S)
  local s = parser.parse(sql)[1]
  local res = executor.run(db, s, function(e)
    local v = params and params[e.index]
    if v == nil then
      return NULL
    end
    return v
  end)
  return res.rows
end

-- Dot commands -------------------------------------------------------------------------

-- The arguments of a dot command: words, or text in '' or "".
local function split(line)
  local args, i, n = {}, 1, #line
  while i <= n do
    local c = line:sub(i, i)
    if c:find("%s") then
      i = i + 1
    elseif c == "'" or c == '"' then
      local e = line:find(c, i + 1, true) or (n + 1)
      args[#args + 1] = line:sub(i + 1, e - 1)
      i = e + 1
    else
      local e = (line:find("%s", i) or (n + 1)) - 1
      args[#args + 1] = line:sub(i, e)
      i = e + 1
    end
  end
  return args
end

local function on_off(v)
  if v == "on" or v == "yes" or v == "1" or v == "true" then
    return true
  elseif v == "off" or v == "no" or v == "0" or v == "false" then
    return false
  end
  E.raise("MISUSE", "expected on or off, not %s", tostring(v))
end

local function file_name(path)
  return path and path:match("([^/\\]+)$") or ""
end

-- Names in columns, filled column by column (as sqlite3's .tables).
local function columns(S, names)
  if #names == 0 then
    return
  end
  local U8 = require("flatql.utf8util")
  local w = 0
  for _, n in ipairs(names) do
    w = math.max(w, U8.width(n))
  end
  local ncol = math.max(1, math.floor(80 / (w + 2)))
  local nrow = math.ceil(#names / ncol)
  for r = 1, nrow do
    local line = {}
    for c = 0, ncol - 1 do
      local n = names[c * nrow + r]
      if n then
        line[#line + 1] = n .. string.rep(" ", w - U8.width(n))
      end
    end
    write(S, (table.concat(line, "  "):gsub("%s+$", "")), "\n")
  end
end

-- The tables of table_list as { schema, name, type_source }, LIKE pattern when given
-- (in any case, as names are).
local function tables(S, pattern)
  local rows = query(
    S,
    "SELECT schema, name, type_source FROM flatql.table_list"
      .. " WHERE (schema <> 'flatql' OR ?1 = 'flatql') AND (?2 IS NULL OR lower(name) LIKE lower(?2))",
    { need_db(S):current(), pattern or NULL }
  )
  return rows
end

-- A definition to write as CREATE TABLE: def in schema, stored as format; an inferred
-- column gets its inferred type (ANY: none).
local function declaration(def, schema, name, format)
  local copy = {}
  for k, v in pairs(def) do
    copy[k] = v
  end
  copy.schema, copy.name, copy.format = schema, name or def.name, format
  copy.columns = {}
  for i, c in ipairs(def.columns) do
    local col = {}
    for k, v in pairs(c) do
      col[k] = v
    end
    if not col.type and c.affinity ~= "ANY" then
      col.type = c.affinity
    end
    copy.columns[i] = col
  end
  return copy
end

local DOT = {}

function DOT.help(S)
  write(S, HELP)
end

function DOT.quit(S)
  S.quit = true
end

function DOT.exit(S, args)
  S.quit = true
  S.exit = tonumber(args[1]) or 0
end

function DOT.tables(S, args)
  local current = need_db(S):current()
  local names = {}
  for _, r in ipairs(tables(S, args[1])) do
    names[#names + 1] = r[1] == current and r[2] or (r[1] .. "." .. r[2])
  end
  columns(S, names)
end

function DOT.schema(S, args)
  local db = need_db(S)
  for _, r in ipairs(tables(S, args[1])) do
    local schema, name = r[1], r[2]
    if schema ~= "flatql" then
      local u, inner = db.dbs:unit_of(db.dbs:database(schema) or schema)
      local def = u.catalog:def(inner, name)
      if def then
        write(S, catalog.create_sql(def), ";\n")
        for _, sql in ipairs(catalog.index_sqls(def)) do
          write(S, sql, ";\n")
        end
        for _, sql in ipairs(u.catalog:trigger_sqls(inner, name, schema)) do
          write(S, sql, ";\n")
        end
      else
        local _, d, st = db.dbs:find(schema, name)
        local copy = declaration(d, schema, nil, st.fmt and st.fmt.name)
        local from = d.described and "-- by the $schema of " or "-- inferred from "
        write(S, from, file_name(st.file), "\n", catalog.create_sql(copy), ";\n")
      end
    end
  end
  -- TEMP triggers on the tables of other databases.
  for _, sql in ipairs(db.dbs.catalog:trigger_sqls("temp", nil, "temp", args[1])) do
    write(S, sql, ";\n")
  end
end

function DOT.databases(S)
  local db = need_db(S)
  for _, r in ipairs(query(S, "SELECT name, file, kind, is_current FROM flatql.database_list")) do
    local name, file, kind, current = r[1], r[2], r[3], r[4]
    local ro = name == "flatql" or (db.dbs.readonly and kind ~= "temp")
    write(
      S,
      ("%s: %s %s%s\n"):format(
        name,
        file == "" and '""' or file,
        ro and "r/o" or "r/w",
        current and " (current)" or ""
      )
    )
  end
end

function DOT.use(S, args)
  local ok, err = need_db(S):use(args[1] or "")
  if not ok then
    error(err, 0)
  end
end

local function open(S, path, readonly)
  local opts = {}
  for k, v in pairs(S.open_opts) do
    opts[k] = v
  end
  if readonly ~= nil then
    opts.readonly = readonly
  end
  opts.on_event = function(ev)
    S.env.stderr:write(ev.kind, ": ", ev.message, "\n")
  end
  local db, err = flatql.open(path, opts)
  if not db then
    local e = assert(err)
    E.raise(e.code, 'unable to open database "%s": %s', path, e.message)
  end
  ---@cast db flatql.Database
  db.dbs.busy_timeout = S.busy_timeout
  return db
end

function DOT.open(S, args)
  local readonly, path = nil, nil
  for _, a in ipairs(args) do
    if a == "--readonly" or a == "-readonly" then
      readonly = true
    elseif a:sub(1, 1) == "-" then
      E.raise("MISUSE", "unknown option %s of .open", a)
    else
      path = a
    end
  end
  local db = open(S, path or ":memory:", readonly)
  if S.db then
    S.db:close()
  end
  S.db, S.path = db, path or ":memory:"
end

function DOT.mode(S, args)
  if not args[1] then
    write(S, "current output mode: ", S.mode, "\n")
    return
  end
  local m = args[1]:lower()
  if not realm_of(S):mode(m) then
    E.raise("MISUSE", "unknown mode %s: %s", args[1], table.concat(realm_of(S):mode_names(), ", "))
  end
  S.mode = m
end

function DOT.load(S, args)
  if not args[1] then
    E.raise("MISUSE", "usage: .load NAME")
  end
  need_db(S).dbs.realm:enable(args[1], "session")
end

function DOT.restore(S, args)
  if not args[1] then
    E.raise("MISUSE", "usage: .restore ID ?DB?")
  end
  local ok, err = need_db(S):restore_backup(tonumber(args[1]) or args[1], args[2])
  if not ok then
    error(err, 0)
  end
end

function DOT.headers(S, args)
  S.headers = on_off(args[1])
end

function DOT.separator(S, args)
  S.separator = args[1] or "|"
end

function DOT.nullvalue(S, args)
  S.nullvalue = args[1] or ""
end

function DOT.timer(S, args)
  S.timer = on_off(args[1])
end

function DOT.changes(S, args)
  S.changes = on_off(args[1])
end

function DOT.eqp(S, args)
  S.eqp = on_off(args[1])
end

function DOT.timeout(S, args)
  local ms = tonumber(args[1])
  if not ms or ms < 0 then
    E.raise("MISUSE", "usage: .timeout MS")
  end
  S.busy_timeout = ms
  if S.db then
    S.db.dbs.busy_timeout = ms
  end
end

function DOT.print(S, args)
  write(S, table.concat(args, " "), "\n")
end

function DOT.show(S)
  local function line(k, v)
    write(S, ("%12s: %s\n"):format(k, v))
  end
  line("database", S.path)
  line("eqp", S.eqp and "on" or "off")
  line("headers", S.headers and "on" or "off")
  line("mode", S.mode)
  line("nullvalue", '"' .. S.nullvalue .. '"')
  line("output", S.output_name or "stdout")
  line("separator", '"' .. S.separator .. '"')
  line("timeout", tostring(S.busy_timeout))
  line("timer", S.timer and "on" or "off")
end

function DOT.output(S, args)
  if S.out ~= S.env.stdout then
    S.out:close()
  end
  S.out, S.output_name = S.env.stdout, nil
  if args[1] and args[1] ~= "stdout" then
    local f, err = io.open(args[1], "wb")
    if not f then
      E.raise("IOERR", "%s", tostring(err))
    end
    S.out, S.output_name = f, args[1]
  end
end

local process

function DOT.read(S, args)
  if not args[1] then
    E.raise("MISUSE", "usage: .read FILE")
  end
  local text, err = S.fs.read(args[1])
  if not text then
    E.raise("IOERR", "%s", tostring(err))
  end
  local lines = {}
  for l in (text:gsub("\r\n", "\n") .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = l
  end
  local i = 0
  local interactive = S.interactive
  S.interactive = false
  process(S, function()
    i = i + 1
    return lines[i]
  end)
  S.interactive = interactive
end

-- A table's rows read from a file (its format by extension, its types as its $schema says, or
-- inferred).
local function load_file(S, path)
  local r = realm_of(S) -- the formats of the database's extensions
  local ext = path:match("%.([^./\\]+)$")
  local fmt = ext and r:format(ext)
  if not fmt then
    E.raise(
      "MISUSE",
      "cannot import %s: not a file of a format (%s)",
      path,
      table.concat(r:format_extensions(), ", ")
    )
  end
  local text, err = S.fs.read(path)
  if not text then
    E.raise("IOERR", "%s", tostring(err))
  end
  return storage.load(text, assert(fmt), {
    file = path,
    name = file_name(path):gsub("%.[^.]*$", ""),
    describe = function(tree) -- what its $schema says of its columns
      return require("flatql.tableschema").describe(tree, {
        schema = "main",
        name = file_name(path):gsub("%.[^.]*$", ""),
        file = path,
        under = {},
        read = function(other)
          return S.fs.read(path:sub(1, #path - #file_name(path)) .. other)
        end,
        cat = need_db(S).dbs.catalog,
        realm = r,
      })
    end,
  })
end

-- The rows of a table of the definition def into another (its generated columns make their own).
local function insert_all(db, schema, name, def, rows)
  local qcols, marks, cids = {}, {}, {}
  for cid, c in ipairs(def.columns) do
    if not c.generated then
      cids[#cids + 1] = cid
      qcols[#cids], marks[#cids] = catalog.quote_name(c.name), "?"
    end
  end
  local s = parser.parse(
    ("INSERT INTO %s%s (%s) VALUES (%s)"):format(
      schema and (catalog.quote_name(schema) .. ".") or "",
      catalog.quote_name(name),
      table.concat(qcols, ", "),
      table.concat(marks, ", ")
    )
  )[1]
  for _, row in ipairs(rows) do
    executor.run(db, s, function(e)
      local v = row[cids[e.index]]
      if v == nil then
        return NULL
      end
      return v
    end)
  end
end

function DOT.import(S, args)
  local path, name = args[1], args[2]
  if not (path and name) then
    E.raise("MISUSE", "usage: .import FILE TABLE")
  end
  local db = need_db(S)
  local st = load_file(S, path)
  local schema, tname = name:match("^([^.]+)%.(.+)$")
  tname = tname or name
  db:transaction(function()
    local exists = pcall(db.dbs.find, db.dbs, schema, tname)
    if not exists then
      local def = declaration(st.def, schema or db:current(), tname, nil)
      assert(db:exec(catalog.create_sql(def)))
    end
    insert_all(db, schema, tname, st.def, st.rows)
  end)
end

-- A table of .save that has no declaration (inferred from its file): one of its columns as they
-- are read, in its format, and its rows.
local function save_table(target, def, st)
  local _, sc = target.dbs:unit_of(target:current())
  local format, other = target.dbs:format_there(sc, st.fmt and st.fmt.name)
  if other and format then
    format = nil -- (a workbook's tables have its own)
  end
  assert(target:exec(catalog.create_sql(declaration(def, "main", nil, format))))
  insert_all(target, nil, def.name, def, st.rows)
end

function DOT.save(S, args)
  local path = args[1]
  if not path then
    E.raise("MISUSE", "usage: .save PATH")
  end
  local db = need_db(S)
  local opts = {}
  for k, v in pairs(S.open_opts) do
    opts[k] = v
  end
  opts.readonly = nil
  local target, err = flatql.open(path, opts)
  if not target then
    error(err, 0)
  end
  -- main, then each other database (a subdirectory, or CREATE DATABASE's) as one of the
  -- target's (design 7.3); not temp, flatql nor the attached ones.
  local dbnames = { "main" }
  for _, r in
    ipairs(query(S, "SELECT name FROM flatql.database_list WHERE origin IN ('subdir', 'create')"))
  do
    dbnames[#dbnames + 1] = r[1]
  end
  target:transaction(function()
    dbcopy.unit(db, target)
    for _, name in ipairs(dbnames) do
      local key = db.dbs:database(name)
      if name ~= "main" then
        local q = catalog.quote_name(name)
        local info = db.dbs.dirs and db.dbs.dirs[key]
        local using = info and info.book and " USING " .. info.book.ext or ""
        assert(target:exec("CREATE DATABASE IF NOT EXISTS " .. q .. using .. "; USE " .. q))
      end
      local list = query(S, "SELECT name FROM flatql.table_list WHERE schema = ?", { name })
      for _, r in ipairs(list) do
        local _, def, st = db.dbs:find(key, r[1])
        if st and not db.dbs.catalog:def(key, r[1]) then
          save_table(target, def, st)
        end
      end
      dbcopy.database(db, target, name, function(foreign)
        S.env.stderr:write("note: foreign table ", foreign, " not saved\n")
      end)
      assert(target:exec("USE main"))
    end
  end)
  target:close()
end

local NAMES = {}
for k in pairs(DOT) do
  NAMES[#NAMES + 1] = k
end
table.sort(NAMES)

local function dot(S, line)
  local args = split(line:gsub("^%s*%.", ""))
  local cmd = table.remove(args, 1) or ""
  local f = DOT[cmd:lower()]
  if not f and cmd ~= "" then
    local found
    for _, n in ipairs(NAMES) do
      if n:sub(1, #cmd) == cmd:lower() then
        if found then
          found = nil
          break
        end
        found = n
      end
    end
    f = found and DOT[found]
  end
  if not f then
    report(
      S,
      E.new(
        "ERROR",
        ('unknown command or invalid arguments: "%s". Enter ".help" for help'):format(cmd)
      )
    )
    return false
  end
  local ok, err = E.pcall(f, S, args)
  if not ok then
    report(S, err)
    return false
  end
  return true
end

-- Input --------------------------------------------------------------------------------

local function prompt(S, more)
  if not S.interactive then
    return
  end
  local p
  if more then
    p = "   ...> "
  else
    local cur = S.db and S.db:current() or "main"
    p = cur == "main" and "flatql> " or ("flatql(" .. cur .. ")> ")
  end
  S.env.stdout:write(p)
  S.env.stdout:flush()
end

---Read lines from nextline() until it returns nil (or .quit): dot commands, and SQL run
---when a statement is complete.
---@param S table
---@param nextline fun(): string?
process = function(S, nextline)
  local buf, start, lineno = nil, nil, 0
  while not S.quit do
    prompt(S, buf ~= nil)
    local line = nextline()
    if not line then
      break
    end
    line = line:gsub("\r$", "")
    lineno = lineno + 1
    local ok = true
    if not buf and line:find("^%s*%.") then
      ok = dot(S, line)
    elseif buf or line:find("%S") then
      buf = buf and (buf .. "\n" .. line) or line
      start = start or lineno
      if complete(buf) then
        ok = run_sql(S, buf, start)
        buf, start = nil, nil
      end
    end
    if not ok and S.bail and not S.interactive then
      S.quit = true
    end
  end
  if buf and buf:find("%S") and not S.quit then
    run_sql(S, buf, start)
  end
end

-- Arguments ----------------------------------------------------------------------------

local FLAGS = {
  bail = function(S)
    S.bail = true
  end,
  batch = function(S)
    S.force_interactive = false
  end,
  interactive = function(S)
    S.force_interactive = true
  end,
  header = function(S)
    S.headers = true
  end,
  noheader = function(S)
    S.headers = false
  end,
  readonly = function(S)
    S.open_opts.readonly = true
  end,
}
for _, m in ipairs({ "csv", "json", "line", "list", "table", "yaml" }) do
  FLAGS[m] = function(S)
    S.mode = m
  end
end

local VALUED = {
  cmd = function(S, v)
    S.cmds[#S.cmds + 1] = v
  end,
  format = function(S, v)
    S.open_opts.format = v
  end,
  meta = function(S, v)
    S.open_opts.meta = v
  end,
  nullvalue = function(S, v)
    S.nullvalue = v
  end,
  separator = function(S, v)
    S.separator = v
  end,
  fs = function(S, v) -- the fs backend (for tests): ffi, lfs, stdlib
    S.open_opts.fs = v
  end,
  ["ext-dir"] = function(S, v)
    local p = S.open_opts.extension_path or {}
    p[#p + 1] = v
    S.open_opts.extension_path = p
  end,
}

---Run the command line with its arguments; returns the exit status. env replaces the
---standard streams (for tests): { stdin, stdout, stderr, interactive? }.
---@param args string[]
---@param env table?
---@return integer
function M.main(args, env)
  env = env or { stdin = io.stdin, stdout = io.stdout, stderr = io.stderr }
  local S = {
    env = env,
    out = env.stdout,
    realm = realm.new(),
    mode = "list",
    headers = false,
    separator = "|",
    nullvalue = "",
    busy_timeout = 0,
    open_opts = {},
    cmds = {},
  }
  local positional = {}
  local i = 1
  local options = true
  while i <= #args do
    local a = args[i]
    if options and a == "--" then
      options = false
    elseif options and a:sub(1, 1) == "-" and #a > 1 then
      local o = a:gsub("^%-%-?", "")
      if o == "help" then
        env.stdout:write(USAGE)
        return 0
      elseif o == "version" then
        env.stdout:write(flatql._VERSION, "\n")
        return 0
      elseif o == "check-ext" then
        if args[i + 1] == nil then
          env.stderr:write(("flatql: missing argument to %s\n"):format(a))
          return 1
        end
        local passed, lines = require("flatql.extension").check(
          args[i + 1],
          S.open_opts.fs and require("flatql.fs").open({ fs = S.open_opts.fs })
        )
        for _, line in ipairs(lines) do
          (passed and env.stdout or env.stderr):write(line, "\n")
        end
        return passed and 0 or 1
      elseif FLAGS[o] then
        FLAGS[o](S)
      elseif VALUED[o] then
        if args[i + 1] == nil then
          env.stderr:write(("flatql: missing argument to %s\n"):format(a))
          return 1
        end
        VALUED[o](S, args[i + 1])
        i = i + 1
      else
        env.stderr:write(
          ("flatql: unknown option: %s\nUse -help for a list of options.\n"):format(a)
        )
        return 1
      end
    else
      positional[#positional + 1] = a
    end
    i = i + 1
  end
  S.path = table.remove(positional, 1) or ":memory:"
  local ok, fs = pcall(require("flatql.fs").open, { fs = S.open_opts.fs })
  if not ok then
    env.stderr:write("Error: ", E.is(fs) and fs.message or tostring(fs), "\n")
    return 1
  end
  S.fs = fs
  local opened, err = E.pcall(open, S, S.path)
  if not opened then
    env.stderr:write("Error: ", err.message, "\n")
    return 1
  end
  S.db = err
  for _, c in ipairs(S.cmds) do
    S.interactive = false
    if c:find("^%s*%.") then
      dot(S, c)
    else
      run_sql(S, c)
    end
  end
  if #positional > 0 then
    -- Commands after the path: run them and exit, the first error ending it.
    for _, c in ipairs(positional) do
      local good
      if c:find("^%s*%.") then
        good = dot(S, c)
      else
        good = run_sql(S, c)
      end
      if not good or S.quit then
        break
      end
    end
  else
    local interactive = S.force_interactive
    if interactive == nil then
      interactive = env.interactive
    end
    if interactive == nil then
      local tty = fs.isatty("stdin")
      interactive = tty == true -- a backend that cannot tell (no ffi): -interactive
    end
    S.interactive = interactive
    if interactive then
      env.stdout:write(('flatql %s\nEnter ".help" for usage hints.\n'):format(flatql._VERSION))
      if S.path == ":memory:" then
        env.stdout:write(
          "Connected to a transient in-memory database.\n"
            .. 'Use ".open PATH" to reopen on a persistent database.\n'
        )
      end
    end
    process(S, function()
      return env.stdin:read("*l")
    end)
    if interactive and not S.quit then
      env.stdout:write("\n")
    end
  end
  if S.out ~= env.stdout then
    S.out:close()
  end
  if S.exit then
    return S.exit
  end
  return S.failed and 1 or 0
end

return M
