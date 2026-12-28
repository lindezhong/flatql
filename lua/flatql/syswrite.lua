-- Writes to the system tables (design 7.5): an INSERT, UPDATE or DELETE on flatql.tables,
-- columns, indexes, index_columns or constraints. The statement runs as any other, on a
-- copy of the table's rows; what it changed in them is then done as the DDL that has that
-- effect does it (a name changed: RENAME; a row deleted: DROP; a column's row inserted: ADD
-- COLUMN...), and a change no DDL makes (a column's type, DEFAULT, NOT NULL, collation; an
-- index's or a CHECK's definition) is made to the rows, which the table's data must then
-- fit: converted to the new types without loss, passing NOT NULL, CHECK and UNIQUE. Last,
-- the rows are checked as a hand-edited .flatql/ is when the database is opened.
--
-- A table and an index are created with CREATE TABLE and CREATE INDEX: their rows are in
-- several system tables, which one statement cannot write together.
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local parser = require("flatql.parser")
local planner = require("flatql.planner")
local storage = require("flatql.storage")
local index = require("flatql.index")

local NULL = T.NULL
local lower = catalog.lower

local M = {}

-- The system tables SQL may write; the others have their statements (CREATE DATABASE,
-- CREATE EXTENSION, PRAGMA...).
M.WRITABLE = {
  tables = true,
  columns = true,
  indexes = true,
  index_columns = true,
  constraints = true,
}

local function null_param()
  return NULL
end

local function refuse(t, fmt, ...)
  E.raise("ERROR", "flatql.%s: " .. fmt, t, ...)
end

local function text(v)
  if v == nil or v == NULL then
    return nil
  end
  return tostring(v)
end

local function copy(row)
  local r = {}
  for i = 1, #row do
    r[i] = row[i]
  end
  return r
end

-- What the statement did to the rows: { { old, new, diff = { [column] = true } } } for an
-- UPDATE (a row keeps its place), the rows added for an INSERT, the rows gone for a DELETE.
local function changes(kind, before, after, ncols)
  local out = {}
  if kind == "update" then
    for i, old in ipairs(before) do
      local new = after[i]
      if new ~= old then
        local diff, any = {}, false
        for c = 1, ncols do
          local a, b = old[c], new[c]
          if a == nil then
            a = NULL
          end
          if b == nil then
            b = NULL
          end
          if a ~= b then
            diff[c], any = true, true
          end
        end
        if any then
          out[#out + 1] = { old = old, new = new, diff = diff }
        end
      end
    end
  elseif kind == "insert" then
    for i = #before + 1, #after do
      out[#out + 1] = after[i]
    end
  else
    local kept = {}
    for _, row in ipairs(after) do
      kept[row] = true
    end
    for _, row in ipairs(before) do
      if not kept[row] then
        out[#out + 1] = row
      end
    end
  end
  return out
end

-- A table's schema and name, which must be a database of this unit's.
local function names(cx, t, row, what)
  if type(row[1]) ~= "string" or type(row[2]) ~= "string" then
    refuse(t, "a row needs its schema and %s", what)
  end
  local dbs = cx.session.dbs
  local schema = dbs:need_database(row[1])
  if dbs:is_system(schema) then
    refuse(t, "the %s database has no %s of its own to record", schema, t)
  elseif dbs:unit_of(schema) ~= dbs then
    refuse(t, "database %s is attached: its own flatql database records it", schema)
  end
  return schema, row[2]
end

local function alter(cx, s)
  s.kind = "alter_table"
  require("flatql.alter").run(cx.session, s)
end

-- The changes no DDL makes are made to a table's rows (rows of the system tables replaced,
-- never changed), the table to be checked again (recheck) with its data as it was.
local function mark(cx, schema, name)
  local key = schema .. "\0" .. lower(name)
  if not cx.marked[key] then
    local dbs = cx.session.dbs
    local _, _, st = dbs:find(schema, name) -- its rows read under the old definition
    if st then
      dbs:materialize(st)
    end
    cx.marked[key] = { schema = schema, name = name }
    cx.order[#cx.order + 1] = key
  end
end

local function replace(cx, t, find, fn)
  local cat = cx.session.dbs.catalog
  cx.session.journal:push(cat:update(function(tt, row)
    if tt == t and find(row) then
      return fn(copy(row))
    end
  end))
end

-- tables --------------------------------------------------------------------------------

local function view_statement(cx, row)
  local ok, list = pcall(parser.parse, text(row[6]) or "")
  if not ok or #list ~= 1 or list[1].kind ~= "create_view" then
    refuse("tables", "the sql of view %s is not CREATE VIEW ... AS SELECT ...", row[2])
  end
  local s = list[1]
  s.schema, s.temp, s.if_not_exists = names(cx, "tables", row, "name"), nil, nil
  s.name = row[2] -- the row's, whatever its sql says
  return s
end

local function no_format(row)
  if row[4] ~= NULL or row[5] ~= NULL then
    refuse("tables", "%s %s has no format nor format_options", row[3], row[2])
  end
end

-- A trigger's row as its CREATE TRIGGER statement, of the row's schema and name.
local function trigger_statement(cx, row)
  local ok, list = pcall(parser.parse, tostring(row[6]))
  if not ok or #list ~= 1 or list[1].kind ~= "create_trigger" then
    refuse("tables", "the sql of trigger %s is not CREATE TRIGGER ... END", row[2])
  end
  local s = list[1]
  local parsed = { schema = s.schema, name = s.name }
  local schema = names(cx, "tables", row, "name")
  s.temp, s.if_not_exists = schema == "temp" or nil, nil
  s.schema = schema ~= "temp" and schema or nil
  s.name = row[2] -- the row's, whatever its sql says
  if parsed.schema or parsed.name ~= row[2] then
    s.trigger_sql = "CREATE TRIGGER " .. catalog.quote_name(row[2]) .. " " .. s.trigger_rest
  end
  return s
end

local TABLES = {}

function TABLES.insert(cx, row)
  names(cx, "tables", row, "name")
  if row[3] == "view" then
    no_format(row)
    cx.exec.create_view(cx.session, view_statement(cx, row))
  elseif row[3] == "trigger" then
    no_format(row)
    cx.exec.create_trigger(cx.session, trigger_statement(cx, row))
  elseif row[3] == "table" then
    refuse("tables", "use CREATE TABLE to create table %s", row[2])
  elseif row[3] == "foreign" then
    refuse("tables", "use CREATE FOREIGN TABLE to create foreign table %s", row[2])
  elseif row[3] == "matview" then
    refuse("tables", "use CREATE MATERIALIZED VIEW to create materialized view %s", row[2])
  else
    refuse(
      "tables",
      "the type of %s is %s: table, view, trigger, foreign or matview",
      row[2],
      tostring(row[3])
    )
  end
end

function TABLES.delete(cx, row)
  local s = { schema = row[1], name = row[2] }
  if row[3] == "view" then
    cx.exec.drop_view(cx.session, s)
  elseif row[3] == "trigger" then
    cx.exec.drop_trigger(cx.session, s)
  elseif row[3] == "foreign" then
    require("flatql.med").drop_tables(cx.session, { tables = { s } })
  elseif row[3] == "matview" then
    s.matview = true
    cx.exec.drop_table(cx.session, s)
  else
    cx.exec.drop_table(cx.session, s)
  end
end

function TABLES.update(cx, old, new, diff)
  if cx.pass == 2 then
    return
  end
  if diff[1] then
    refuse("tables", "the schema of %s cannot be changed", old[2])
  elseif diff[3] then
    refuse("tables", "the type of %s cannot be changed", old[2])
  elseif diff[11] then
    refuse("tables", "the created of %s cannot be changed", old[2])
  elseif diff[12] then
    refuse("tables", "the of_type of %s cannot be changed", old[2])
  elseif diff[13] then
    refuse("tables", "the under of %s cannot be changed", old[2])
  end
  if old[3] == "view" then
    no_format(new)
    if diff[2] or diff[6] then
      local s = view_statement(cx, new)
      cx.exec.drop_view(cx.session, { schema = old[1], name = old[2] })
      cx.exec.create_view(cx.session, s)
    end
    return
  elseif old[3] == "trigger" then
    no_format(new)
    if diff[2] or diff[6] then
      local s = trigger_statement(cx, new)
      cx.exec.drop_trigger(cx.session, { schema = old[1], name = old[2] })
      cx.exec.create_trigger(cx.session, s)
    end
    return
  end
  if diff[8] or diff[9] then
    refuse(
      "tables",
      "the server and ftoptions of %s are changed by ALTER FOREIGN TABLE ... OPTIONS",
      old[2]
    )
  elseif diff[4] or diff[5] then
    refuse("tables", "the format and format_options of table %s cannot be changed", old[2])
  elseif old[3] == "matview" and (diff[6] or diff[10]) then
    refuse(
      "tables",
      "the sql and populated of materialized view %s are changed by CREATE and REFRESH",
      old[2]
    )
  elseif old[3] ~= "matview" and new[6] ~= NULL then
    refuse("tables", "table %s has no sql: its CREATE TABLE is made from its rows", old[2])
  elseif diff[2] then
    if type(new[2]) ~= "string" then
      refuse("tables", "table %s needs a name", old[2])
    end
    alter(cx, { action = "rename_table", schema = old[1], table = old[2], new = new[2] })
  end
end

-- columns -------------------------------------------------------------------------------

local function parse_default(sql, name)
  if not sql then
    return nil
  end
  local ok, list = pcall(parser.parse, "SELECT " .. sql)
  if not ok or #list ~= 1 or not list[1].columns or #list[1].columns ~= 1 then
    refuse("columns", "the default value %s of column %s does not parse", sql, name)
  end
  return list[1].columns[1].expr
end

local COLUMNS = {}

function COLUMNS.insert(cx, row)
  local schema, tname = names(cx, "columns", row, "tbl_name")
  local name = row[4]
  if type(name) ~= "string" then
    refuse("columns", "a column needs its name")
  end
  local _, def = cx.session.dbs:find(schema, tname)
  local n = #def.columns
  if row[3] ~= NULL and row[3] ~= n then
    refuse("columns", "column %s comes after the others: its cid is %d (or NULL)", name, n)
  elseif row[10] == true then
    refuse("columns", "column %s cannot be added AUTOINCREMENT", name)
  elseif row[16] ~= nil and row[16] ~= NULL then
    refuse("columns", "column %s cannot be added an identity column: ALTER TABLE does", name)
  end
  local dflt = text(row[7])
  alter(cx, {
    action = "add_column",
    schema = schema,
    table = tname,
    def = {
      name = name,
      type = text(row[5]),
      notnull = row[6] == true,
      default = parse_default(dflt, name),
      default_sql = dflt,
      collate = text(row[9]),
      notnull_conflict = text(row[11]) and lower(text(row[11])),
      generated = text(row[13]) and { sql = text(row[13]), stored = row[14] == "stored" },
    },
    primary_key = (tonumber(row[8]) or 0) > 0,
    unique = {},
    checks = {},
  })
end

function COLUMNS.delete(cx, row)
  alter(cx, { action = "drop_column", schema = row[1], table = row[2], column = tostring(row[4]) })
end

-- What a column's row may change besides its name: type, notnull, dflt_value, collation,
-- notnull_conflict.
local ATTRIBUTES = { [5] = true, [6] = true, [7] = true, [9] = true, [11] = true }

function COLUMNS.update(cx, old, new, diff)
  if cx.pass == 2 then
    return COLUMNS.attributes(cx, old, new, diff)
  end
  if diff[1] or diff[2] or diff[3] then
    refuse("columns", "the schema, tbl_name and cid of column %s cannot be changed", old[4])
  elseif diff[8] then
    refuse("columns", "the primary key of %s cannot be changed", old[2])
  elseif diff[10] then
    refuse("columns", "the autoincrement of %s cannot be changed", old[2])
  elseif diff[16] then
    refuse("columns", "the identity of %s is ALTER COLUMN's to change", old[4])
  elseif diff[12] then
    refuse("columns", "the type_extension of column %s follows its type", old[4])
  elseif diff[13] or diff[14] then
    refuse("columns", "the generated expression of column %s cannot be changed", old[4])
  elseif diff[15] then
    refuse("columns", "the fdw_options of column %s are changed by ALTER FOREIGN TABLE", old[4])
  end
  if diff[4] then
    if type(new[4]) ~= "string" then
      refuse("columns", "column %s needs a name", old[4])
    end
    alter(cx, {
      action = "rename_column",
      schema = old[1],
      table = old[2],
      column = old[4],
      new = new[4],
    })
  end
end

-- The second pass, after every rename: the changes no DDL makes.
function COLUMNS.attributes(cx, old, new, diff)
  local any = false
  for c in pairs(diff) do
    any = any or ATTRIBUTES[c] == true
  end
  if not any then
    return
  end
  if diff[7] then
    parse_default(text(new[7]), new[4])
  end
  mark(cx, old[1], old[2])
  if diff[7] then
    -- A record without the key read it as the old DEFAULT (design 7.6): written with it.
    local m = cx.marked[old[1] .. "\0" .. lower(old[2])]
    m.missing = m.missing or {}
    m.missing[#m.missing + 1] = old[3] + 1
  end
  local lt = lower(old[2])
  replace(cx, "columns", function(row)
    return row[1] == old[1] and lower(row[2]) == lt and row[3] == old[3]
  end, function(r)
    for c in pairs(ATTRIBUTES) do
      r[c] = new[c]
    end
    r[12] = cx.session.dbs.catalog:type_owner(text(r[5])) or NULL -- of its new type
    if r[6] == NULL then
      r[6] = false
    end
    return r
  end)
end

-- indexes -------------------------------------------------------------------------------

local function reserved(name)
  local l = lower(name)
  return l:sub(1, 7) == "sqlite_" or l:sub(1, 17) == "flatql_autoindex_"
end

local INDEXES = {}

function INDEXES.insert(_, row)
  refuse("indexes", "use CREATE INDEX to create index %s", tostring(row[4]))
end

function INDEXES.delete(cx, row)
  cx.exec.drop_index(cx.session, { schema = row[1], name = tostring(row[4]) })
end

-- What an index's row may change: name, unique, partial, type, where_sql (CREATE INDEX's),
-- on_conflict (a PRIMARY KEY's or UNIQUE's).
function INDEXES.update(cx, old, new, diff)
  if cx.pass == 1 then
    return
  end
  if diff[1] or diff[2] or diff[3] or diff[6] then
    refuse("indexes", "the schema, tbl_name, seq and origin of index %s cannot be changed", old[4])
  end
  if old[6] ~= "c" then
    for c in pairs(diff) do
      if c ~= 10 then
        refuse(
          "indexes",
          "index %s is a PRIMARY KEY's or UNIQUE's: only its on_conflict can be changed",
          old[4]
        )
      end
    end
  elseif diff[12] then
    refuse("indexes", "index %s is CREATE INDEX's: it has no constraint_name", old[4])
  end
  local dbs = cx.session.dbs
  local d, sc = dbs:unit_of(old[1])
  if diff[4] then
    local name = new[4]
    if type(name) ~= "string" then
      refuse("indexes", "index %s needs a name", old[4])
    elseif reserved(name) then
      E.raise("ERROR", "object name reserved for internal use: %s", name)
    elseif d.catalog:def(sc, name) or dbs:exists(old[1], name) then
      E.raise("ERROR", "there is already a table named %s", name)
    elseif lower(name) ~= lower(old[4]) and d.catalog:find_index(sc, name) then
      E.raise("ERROR", "index %s already exists", name)
    end
  end
  if diff[9] and new[9] ~= NULL then
    local ok = pcall(parser.parse, "SELECT " .. tostring(new[9]))
    if not ok then
      refuse("indexes", "the WHERE %s of index %s does not parse", tostring(new[9]), old[4])
    end
  end
  mark(cx, old[1], old[2])
  local lname = lower(old[4])
  replace(cx, "indexes", function(row)
    return row[1] == old[1] and type(row[4]) == "string" and lower(row[4]) == lname
  end, function(r)
    for c = 4, 10 do
      if c ~= 6 then
        r[c] = new[c]
      end
    end
    if diff[9] and not diff[7] then
      r[7] = r[9] ~= NULL -- partial follows the WHERE
    end
    return r
  end)
  if diff[4] then
    replace(cx, "index_columns", function(row)
      return row[1] == old[1] and type(row[3]) == "string" and lower(row[3]) == lname
    end, function(r)
      r[3] = new[4]
      return r
    end)
  end
end

local INDEX_COLUMNS = {}

function INDEX_COLUMNS.insert(_, row)
  refuse(
    "index_columns",
    "the columns of index %s are made by CREATE INDEX: drop it and create it again",
    tostring(row[3])
  )
end
INDEX_COLUMNS.delete = INDEX_COLUMNS.insert

-- What an index column's row may change: cid, name, desc, coll, expr (CREATE INDEX's).
function INDEX_COLUMNS.update(cx, old, new, diff)
  if cx.pass == 1 then
    return
  end
  if diff[1] or diff[2] or diff[3] or diff[4] then
    refuse(
      "index_columns",
      "the schema, tbl_name, index_name and seqno of a column of index %s cannot be changed",
      old[3]
    )
  end
  local d, sc = cx.session.dbs:unit_of(old[1])
  local ix = d.catalog:find_index(sc, old[3])
  if ix and ix.origin ~= "c" then
    refuse(
      "index_columns",
      "index %s is a PRIMARY KEY's or UNIQUE's: its columns cannot be changed",
      old[3]
    )
  end
  mark(cx, old[1], old[2])
  local li = lower(old[3])
  replace(cx, "index_columns", function(row)
    return row[1] == old[1] and lower(row[3]) == li and row[4] == old[4]
  end, function(r)
    for c = 5, 9 do
      r[c] = new[c]
    end
    if diff[5] and not diff[6] and type(r[5]) == "number" then
      -- The name follows the cid: the column's, NULL for an expression's (-2).
      local _, def = cx.session.dbs:find(old[1], old[2])
      local col = def.columns[r[5] + 1]
      r[6] = col and col.name or NULL
    end
    return r
  end)
end

-- constraints ---------------------------------------------------------------------------

local CONSTRAINTS = {}

function CONSTRAINTS.insert(cx, row)
  local schema, tname = names(cx, "constraints", row, "tbl_name")
  local _, def = cx.session.dbs:find(schema, tname)
  if def.view then
    E.raise("ERROR", 'cannot edit constraints of view "%s"', def.name)
  end
  local name = text(row[3])
  if name then
    for _, list in ipairs({ def.checks or {}, def.fkeys or {} }) do
      for _, c in ipairs(list) do
        if c.name and lower(c.name) == lower(name) then
          E.raise("ERROR", "constraint %s already exists", name)
        end
      end
    end
  end
  mark(cx, schema, tname)
  local d = cx.session.dbs:unit_of(schema)
  cx.session.journal:push(d.catalog:insert_rows({ { "constraints", copy(row) } }))
end

function CONSTRAINTS.delete(cx, row)
  local d = cx.session.dbs:unit_of(row[1])
  cx.session.journal:push(d.catalog:remove_rows(function(t, r)
    return t ~= "constraints" or r ~= row
  end))
end

function CONSTRAINTS.update(cx, old, new, diff)
  if cx.pass == 1 then
    return
  end
  if diff[1] or diff[2] then
    refuse("constraints", "the schema and tbl_name of a constraint of %s cannot be changed", old[2])
  end
  mark(cx, old[1], old[2])
  replace(cx, "constraints", function(row)
    return row == old
  end, function()
    return copy(new)
  end)
end

local HANDLERS = {
  tables = TABLES,
  columns = COLUMNS,
  indexes = INDEXES,
  index_columns = INDEX_COLUMNS,
  constraints = CONSTRAINTS,
}

local converted

-- A table whose rows changed as no DDL changes them, checked as CREATE TABLE checks its
-- definition, its data then converted and checked under it (a store in place of its own).
local function recheck(cx, m)
  local session = cx.session
  local dbs = session.dbs
  local d, sc = dbs:unit_of(m.schema)
  local def = d.catalog:def(sc, m.name)
  if not def then
    return -- dropped since
  end
  local realm = session.realm
  for _, col in ipairs(def.columns) do
    if col.collation then
      realm:collation(col.collation) -- no such collation sequence
    end
    if col.default_sql then
      local cx2 = planner.context(session, nil, null_param)
      cx2.default_of, cx2.home = col.name, planner.home_of(session, def)
      local e = parse_default(col.default_sql, col.name)
      e.assigned = true -- (ARRAY[] is of the column's type)
      planner.compile(e, cx2) -- constant
    end
  end
  for _, ix in ipairs(def.indexes) do
    for n, coll in ipairs(ix.colls) do
      if coll ~= NULL and coll ~= nil then
        realm:collation(coll)
      end
      if not ix.exprs[n] and not def.columns[ix.cols[n] or 0] then
        refuse("index_columns", "index %s has no column %s", ix.name, tostring(ix.cols[n]))
      end
    end
  end
  planner.checks(session, def) -- they compile
  for _, per in pairs(def.periods or {}) do
    local from, to = def.columns[per.from].name, def.columns[per.to].name
    local given = { name = per.name, from = from, to = to, system = per.system }
    if per.system then
      local s = { name = def.name, columns = def.columns, periods = { given } }
      require("flatql.sysversion").check(s)
      require("flatql.sysversion").check_table(def)
    else
      require("flatql.period").check(def, given)
    end
  end
  -- Its indexes' texts first: a view over the table plans them too, and would say less.
  for _, ix in ipairs(def.indexes) do
    local texts = { { ix.where_sql, "where" } }
    for n = 1, #ix.cols do
      texts[n + 1] = { ix.exprs[n], "expr" }
    end
    for _, x in ipairs(texts) do
      if x[1] then
        local ok, err = pcall(planner.index_expr, session, def, x[1], x[2])
        if not ok then
          local msg = E.is(err) and err.message or tostring(err)
          E.raise("ERROR", "error in index %s after the change: %s", ix.name, msg)
        end
      end
    end
  end
  local st = d.stores[sc .. "\0" .. lower(def.name)]
  if st then
    session.journal:push(dbs:replace_store(m.schema, def.name, converted(cx, def, st, m.missing)))
  end
  -- Then the views over it, and its CHECKs and indexes as a rename checks them.
  require("flatql.alter").check_texts(session, d, sc, def, "the change")
end

-- A table's rows under its new definition: converted to its types without loss, passing
-- its NOT NULLs and CHECKs, and its indexes (a UNIQUE one fails on two rows of one key).
function converted(cx, def, st, missing)
  local session = cx.session
  local map = {}
  for cid = 1, #def.columns do
    map[cid] = cid
  end
  local nst = storage.altered(st, def, map, nil, nil)
  if cx.only and nst.doc and nst.fmt.retype then
    nst.fmt.retype(nst.doc, st.def.columns[cx.only], def.columns[cx.only])
  end
  for _, cid in ipairs(missing or {}) do
    storage.write_missing(nst, cid)
  end
  if cx.fill then
    cx.fill(nst) -- ALTER COLUMN ... TYPE's USING values
  end
  local gen = cx.regenerate and planner.generated(session, def)
  for _, row in ipairs(nst.rows) do
    for cid = 1, #def.columns do
      local loose = cx.only and cx.only ~= cid
      row[cid] = cx.exec.store_value(def, cid, row[cid], session, loose)
    end
    if gen then
      gen(row) -- a generated column's value computed as its new type has it
    end
    cx.exec.check_row(session, def, row)
  end
  local idx = index.build(session.realm, def, nil, function(t, what)
    return planner.index_expr(session, def, t, what).f
  end)
  local all = {}
  for _, ix in ipairs(idx) do
    all[ix] = true
  end
  nst.idx = idx
  index.fill(nst, all)
  return nst
end

---A table whose definition ALTER COLUMN ... TYPE changed, as a change of flatql.columns'
---type is: checked, its rows converted under it (fill(store) first sets USING's values),
---its generated columns computed again, its views and indexes planned again.
---@param session table
---@param schema string
---@param name string
---@param cid integer the column: the others' values may be longer than their types, as read
---@param fill (fun(store: table))?
function M.rebuild(session, schema, name, cid, fill)
  local exec = require("flatql.executor")
  recheck({ session = session, exec = exec, only = cid, fill = fill, regenerate = true }, {
    schema = schema,
    name = name,
  })
end

---Run an INSERT, UPDATE or DELETE on a system table (M.WRITABLE): run(scratch store)
---runs it on the store given, a copy of the table's rows; returns its result.
---@param session table
---@param s table the statement
---@param t string the system table
---@param run fun(): table
---@param exec table the executor's: create_view, drop_view, drop_table, drop_index,
---store_value, check_row
---@return table
function M.run(session, s, t, run, exec)
  local dbs = session.dbs
  if dbs.readonly then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  local list = dbs.catalog.rows[t]
  local def = assert(catalog.system_def(t))
  local scratch = { def = def, rows = copy(list), idx = {} }
  dbs.scratch = { [t] = scratch }
  local ok, res = pcall(run)
  dbs.scratch = nil
  -- A row failing under FAIL keeps the rows before it (insert.c OE_Fail): they are done.
  if not ok and not (E.is(res) and res.resolve == "fail") then
    error(res, 0)
  end
  local cx = { session = session, exec = exec, marked = {}, order = {} }
  local h = HANDLERS[t]
  local kind = s.kind
  local done = changes(kind, list, scratch.rows, #def.columns)
  if kind == "update" then
    -- What DDL does first (RENAME), then the changes it does not make.
    for pass = 1, 2 do
      cx.pass = pass
      for _, c in ipairs(done) do
        h.update(cx, c.old, c.new, c.diff)
      end
    end
  else
    for _, row in ipairs(done) do
      h[kind](cx, row)
    end
  end
  for _, key in ipairs(cx.order) do
    recheck(cx, cx.marked[key])
  end
  require("flatql.databases").validate(dbs, true)
  if not ok then
    error(res, 0)
  end
  return res
end

return M
