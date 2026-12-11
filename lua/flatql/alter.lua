-- ALTER TABLE (alter.c, SQLite 3.54; design 7.5): the catalog's rows, the SQL that names
-- the table (views, CHECKs, index expressions and WHEREs) and the data file change in one
-- statement, undone together by the journal.
--
-- A rename edits SQL text as SQLite's renameColumnFunc / renameTableFunc do: each text is
-- planned while the planner reports, through session.renaming, the names it resolves to
-- the table (or column); those tokens are replaced in the text, from the end. Then every
-- text is planned again: one that fails fails the statement ("error in view v after
-- rename: ...").
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local parser = require("flatql.parser")
local planner = require("flatql.planner")
local storage = require("flatql.storage")

local NULL = T.NULL
local lower = catalog.lower

local M = {}

local function null_param()
  return NULL
end

local function message(err)
  if E.is(err) then
    return err.message
  end
  return tostring(err)
end

local function copy(row)
  local r = {}
  for i = 1, #row do
    r[i] = row[i]
  end
  return r
end

-- The SQL texts a change to a table may break, or rename in: the views of its database and
-- temp's, its CHECKs, the expressions and WHEREs of its indexes. Each { kind, name, schema,
-- t (system table), row, col, text }.
local function texts_of(session, d, sc, tname)
  local out = {}
  local lt = lower(tname)
  local function views(cat, want)
    for _, row in ipairs(cat.rows.tables) do
      if row[3] == "view" and want[row[1]] then
        out[#out + 1] = {
          kind = "view",
          name = row[2],
          schema = row[1],
          t = "tables",
          row = row,
          col = 6,
          text = tostring(row[6]),
        }
      end
    end
  end
  if d == session.dbs then
    views(d.catalog, { [sc] = true, temp = true })
  else
    views(d.catalog, { [sc] = true })
    views(session.dbs.catalog, { temp = true })
  end
  local function mine(row)
    return row[1] == sc and lower(row[2]) == lt
  end
  for _, row in ipairs(d.catalog.rows.constraints) do
    if mine(row) and row[4] == "c" then
      out[#out + 1] =
        { kind = "check", name = tname, t = "constraints", row = row, col = 5, text = row[5] }
    end
  end
  for _, row in ipairs(d.catalog.rows.indexes) do
    if mine(row) and row[9] ~= NULL then
      out[#out + 1] =
        { kind = "where", name = row[4], t = "indexes", row = row, col = 9, text = row[9] }
    end
  end
  for _, row in ipairs(d.catalog.rows.index_columns) do
    if mine(row) and row[9] ~= NULL then
      out[#out + 1] =
        { kind = "expr", name = row[3], t = "index_columns", row = row, col = 9, text = row[9] }
    end
  end
  return out
end

-- Every table of a tree (its tokens among them).
local function owned(node, set)
  set[node] = true
  for _, v in pairs(node) do
    if type(v) == "table" and getmetatable(v) == nil and not set[v] then
      owned(v, set)
    end
  end
  return set
end

-- A text's tree, where its tokens are in the text (an offset) and a view's column names.
local function parse_text(x)
  if x.kind == "view" then
    local sel, names = planner.view_query({ sql = x.text }, x.schema)
    return sel, 0, names
  end
  return parser.parse("SELECT " .. x.text)[1].columns[1].expr, #"SELECT "
end

-- Plan a text's tree as a statement would use it, over def (the table's definition now).
local function plan_tree(session, x, def, tree, names)
  if x.kind == "view" then
    local ctes, busy = session.ctes, session.views_busy
    session.ctes, session.views_busy = nil, { [x.schema .. "\0" .. lower(x.name)] = true }
    local ok, plan = pcall(planner.select, session, tree, null_param, nil)
    session.ctes, session.views_busy = ctes, busy
    if not ok then
      error(plan, 0)
    end
    if names and #names ~= #plan.names then
      E.raise("ERROR", "expected %d columns for '%s' but got %d", #names, x.name, #plan.names)
    end
  elseif x.kind == "check" then
    planner.checks(session, def, { { expr = tree, sql = x.text } })
  else
    planner.index_expr(session, def, tree, x.kind)
  end
end

local function plan_text(session, x, def)
  local tree, _, names = parse_text(x)
  plan_tree(session, x, def, tree, names)
end

local WHAT = { view = "view", check = "table", where = "index", expr = "index" }

-- Plan every text again, after the change: the first that fails fails the statement.
local function check_texts(session, d, sc, def, after)
  for _, x in ipairs(texts_of(session, d, sc, def.name)) do
    local ok, err = pcall(plan_text, session, x, def)
    if not ok then
      E.raise("ERROR", "error in %s %s after %s: %s", WHAT[x.kind], x.name, after, message(err))
    end
  end
end

-- A name's token written anew: in double quotes when it was quoted, or must be.
local function name_text(tok, new)
  if tok.quoted then
    return '"' .. new:gsub('"', '""') .. '"'
  end
  return catalog.quote_name(new)
end

-- The texts that change, as { [row] = { [col] = text } }: each planned with hooks that
-- note the tokens to replace (hooks: column(e, scope, cid), table(f, def), star(c, scope),
-- each returning the token, or nil). A text that does not plan now fails the statement as
-- SQLite's renameTestSchema does ("error in view v: ...").
local function renamed_texts(session, d, sc, def, new, hooks)
  local changes = {}
  for _, x in ipairs(texts_of(session, d, sc, def.name)) do
    local toks, seen = {}, {}
    local tree, offset, names = parse_text(x)
    local mine = owned(tree, {})
    local function note(tok)
      if tok and mine[tok] and not seen[tok] then
        seen[tok] = true
        toks[#toks + 1] = tok
      end
    end
    session.renaming = {
      column = function(e, scope, cid)
        note(hooks.column and hooks.column(e, scope, cid))
      end,
      table = function(f, _, tdef)
        note(hooks.table and hooks.table(f, tdef))
      end,
      star = function(c, scope)
        note(hooks.star and hooks.star(c, scope))
      end,
    }
    local ok, err = pcall(plan_tree, session, x, def, tree, names)
    session.renaming = nil
    if not ok then
      E.raise("ERROR", "error in %s %s: %s", WHAT[x.kind], x.name, message(err))
    end
    if #toks > 0 then
      table.sort(toks, function(a, b)
        return a.pos > b.pos
      end)
      local text = x.text
      for _, tok in ipairs(toks) do
        text = text:sub(1, tok.pos - 1 - offset)
          .. name_text(tok, new)
          .. text:sub(tok.stop + 1 - offset)
      end
      changes[x.row] = changes[x.row] or {}
      changes[x.row][x.col] = text
    end
  end
  return changes
end

-- The table ALTER TABLE names: its schema, definition, store, unit and schema there.
local function target(session, s)
  local dbs = session.dbs
  local ok, schema, def, st = pcall(dbs.find, dbs, s.schema, s.table)
  if not ok then
    error(schema, 0)
  end
  if schema == "flatql" then
    E.raise("ERROR", "table %s may not be altered", def.name)
  end
  if def.view then
    local a = s.action
    if a == "rename_table" then
      E.raise("ERROR", "view %s may not be altered", def.name)
    elseif a == "rename_column" then
      E.raise("ERROR", 'cannot rename columns of view "%s"', def.name)
    elseif a == "add_column" then
      E.raise("ERROR", "Cannot add a column to a view")
    elseif a == "drop_column" then
      E.raise("ERROR", 'cannot drop column from view "%s"', def.name)
    end
    E.raise("ERROR", 'cannot edit constraints of view "%s"', def.name)
  end
  if dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  local d, sc = dbs:unit_of(schema)
  if not d.catalog:def(sc, def.name) then
    E.raise(
      "ERROR",
      "table %s is not declared: CREATE TABLE adopts its file, then it may be altered",
      def.name
    )
  end
  if st then
    dbs:materialize(st)
  end
  return schema, def, st, d, sc
end

local function reserved(name)
  local l = lower(name)
  return l:sub(1, 7) == "sqlite_" or l:sub(1, 17) == "flatql_autoindex_"
end

-- The catalog's rows changed: fn(t, row) gives a row's new values in a copy (r), with the
-- texts edited.
local function update_catalog(session, d, changes, fn)
  session.journal:push(d.catalog:update(function(t, row)
    local r
    local edits = changes[row]
    if edits then
      r = copy(row)
      for col, text in pairs(edits) do
        r[col] = text
      end
    end
    local changed = fn and fn(t, r or row)
    if changed then
      r = changed
    end
    return r
  end))
end

local function identity(def)
  local map = {}
  for cid = 1, #def.columns do
    map[cid] = cid
  end
  return map
end

-- RENAME TO (alter.c sqlite3AlterRenameTable).
local function rename_table(session, s)
  local dbs = session.dbs
  local schema, def, st, d, sc = target(session, s)
  local new = s.new
  if reserved(new) then
    E.raise("ERROR", "object name reserved for internal use: %s", new)
  end
  if dbs:exists(schema, new) or d.catalog:def(sc, new) or d.catalog:find_index(sc, new) then
    E.raise("ERROR", "there is already another table or index with this name: %s", new)
  end
  if d.unit.kind == "file" and sc == "main" then
    E.raise("ERROR", "the one table of a database of one file cannot be renamed")
  end
  local path = st and st.file and dbs:new_path(schema, new, st.ext or (def.format or ""):lower())
  local old = def.name
  local changes = renamed_texts(session, d, sc, def, new, {
    table = function(f, tdef)
      return tdef == def and f.ntok or nil
    end,
    column = function(e, scope)
      return scope.def == def and not scope.alias and e.ttok or nil
    end,
    star = function(c, scope)
      return scope.def == def and not scope.alias and c.ttok or nil
    end,
  })
  local lold = lower(old)
  local auto = "flatql_autoindex_" .. lold .. "_"
  local function autoname(v)
    if type(v) == "string" and lower(v):sub(1, #auto) == auto then
      return "flatql_autoindex_" .. new .. "_" .. v:sub(#auto + 1)
    end
    return v
  end
  update_catalog(session, d, changes, function(t, row)
    if row[1] == sc and lower(row[2]) == lold then
      local r = copy(row)
      r[2] = new
      if t == "indexes" then
        r[4] = autoname(r[4])
      elseif t == "index_columns" then
        r[3] = autoname(r[3])
      end
      return r
    end
  end)
  local ndef = assert(d.catalog:def(sc, new))
  if st then
    local nst = storage.altered(st, ndef, identity(ndef), nil, nil, path or nil)
    if not path then
      nst.file = nil
    end
    session.journal:push(dbs:rename_store(schema, old, new, nst))
  end
  check_texts(session, d, sc, ndef, "rename")
  return 0
end

-- RENAME [COLUMN] (alter.c sqlite3AlterRenameColumn).
local function rename_column(session, s)
  local dbs = session.dbs
  local schema, def, st, d, sc = target(session, s)
  local cid = def.by_name[lower(s.column)]
  if not cid then
    E.raise("ERROR", 'no such column: "%s"', s.column)
  end
  local new = s.new
  local other = def.by_name[lower(new)]
  if other and other ~= cid then
    E.raise("ERROR", "error in table %s after rename: duplicate column name: %s", def.name, new)
  end
  local oldname = def.columns[cid].name
  local changes = renamed_texts(session, d, sc, def, new, {
    column = function(e, scope, c)
      return scope.def == def and c == cid and e.tok or nil
    end,
  })
  local lt = lower(def.name)
  update_catalog(session, d, changes, function(t, row)
    if row[1] ~= sc or lower(row[2]) ~= lt then
      return nil
    end
    if t == "columns" and row[3] == cid - 1 then
      local r = copy(row)
      r[4] = new
      return r
    elseif t == "index_columns" and row[5] == cid - 1 then
      local r = copy(row)
      r[6] = new
      return r
    end
  end)
  local ndef = assert(d.catalog:def(sc, def.name))
  if st then
    local op = oldname ~= new and { op = "rename", old = oldname, new = new } or nil
    session.journal:push(
      dbs:replace_store(schema, def.name, storage.altered(st, ndef, identity(ndef), nil, op))
    )
  end
  check_texts(session, d, sc, ndef, "rename")
  return 0
end

local ACTIONS = {
  rename_table = rename_table,
  rename_column = rename_column,
}

---Run an ALTER TABLE statement; returns its changes (0).
---@param session table
---@param s table the alter_table statement
---@return integer
function M.run(session, s)
  local fn = ACTIONS[s.action]
  if not fn then
    local what = s.action:upper():gsub("_", " ")
    E.raise("UNSUPPORTED", "ALTER TABLE ... %s is not supported yet (phase 3)", what)
  end
  return fn(session, s)
end

return M
