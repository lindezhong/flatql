-- INFORMATION_SCHEMA (ISO/IEC 9075-11): read-only views of the session's databases, made
-- from their definitions when queried, never stored. Their columns, in order, are
-- PostgreSQL's (information_schema.sql); what flatql has not is NULL, as there.
--   the catalog is flatql (CURRENT_CATALOG), a schema a database (CURRENT_SCHEMA), the
--   owner the one user (CURRENT_USER)
-- Tables inferred from files are there too (reading those files, as flatql.table_list).
-- A directory or database of the name information_schema hides the views
-- (Dbs:is_system).
local M = {}

local T = require("flatql.types")
local catalog = require("flatql.catalog")
local meta = require("flatql.meta")

local NULL = T.NULL
local lower = catalog.lower
local floor = math.floor

M.NAME = "information_schema"
local OWNER = "flatql" -- the catalog and the user (planner.lua SESSION_VALUES)

-- The views: their columns, those of cardinal numbers with a # before them (the others
-- are identifiers, character data, YES or NO).
local VIEWS = {
  information_schema_catalog_name = "catalog_name",
  schemata = [[catalog_name schema_name schema_owner default_character_set_catalog
    default_character_set_schema default_character_set_name sql_path]],
  tables = [[table_catalog table_schema table_name table_type self_referencing_column_name
    reference_generation user_defined_type_catalog user_defined_type_schema
    user_defined_type_name is_insertable_into is_typed commit_action]],
  columns = [[table_catalog table_schema table_name column_name #ordinal_position
    column_default is_nullable data_type #character_maximum_length
    #character_octet_length #numeric_precision #numeric_precision_radix #numeric_scale
    #datetime_precision interval_type #interval_precision character_set_catalog
    character_set_schema character_set_name collation_catalog collation_schema
    collation_name domain_catalog domain_schema domain_name udt_catalog udt_schema
    udt_name scope_catalog scope_schema scope_name #maximum_cardinality dtd_identifier
    is_self_referencing is_identity identity_generation identity_start
    identity_increment identity_maximum identity_minimum identity_cycle is_generated
    generation_expression is_updatable]],
  views = [[table_catalog table_schema table_name view_definition check_option
    is_updatable is_insertable_into is_trigger_updatable is_trigger_deletable
    is_trigger_insertable_into]],
}

M.NAMES = {}
local defs = {}
for name, text in pairs(VIEWS) do
  M.NAMES[#M.NAMES + 1] = name
  local columns, by_name = {}, {}
  for mark, col in text:gmatch("(#?)([%w_]+)") do
    local t = mark == "#" and "INTEGER" or "CHARACTER VARYING"
    local cid = #columns + 1
    columns[cid] = { name = col, type = t, affinity = T.affinity(t), notnull = false, pk = 0 }
    by_name[col] = cid
  end
  defs[name] = {
    schema = M.NAME,
    name = name,
    columns = columns,
    by_name = by_name,
    indexes = {},
    system = true,
    computed = true,
  }
end
table.sort(M.NAMES)

---A view's definition, or nil.
---@param name string
---@return table?
function M.def(name)
  return defs[lower(name)]
end

local function yes(v)
  return v and "YES" or "NO"
end

-- A number of a sequence as character data (identity_start, ...).
local function digits(v)
  return type(v) == "number" and ("%.0f"):format(v) or NULL
end

-- Types --------------------------------------------------------------------------------

-- A declared type's name (upper case, no parameters) -> the standard's, as PostgreSQL
-- spells it, and what else says it: a number's binary precision (bits), a decimal, a
-- string whose length is 1 when not said (fixed), a date/time type.
local INT = { "integer", bits = 32, scale = 0 }
local SMALL = { "smallint", bits = 16, scale = 0 }
local BIG = { "bigint", bits = 64, scale = 0 }
local REAL = { "real", bits = 24 }
local DOUBLE = { "double precision", bits = 53 }
local DECIMAL = { "numeric", decimal = true }
local CHAR = { "character", chars = true, fixed = true }
local VARCHAR = { "character varying", chars = true }
local CLOB = { "character large object", chars = true }
local BINARY = { "binary", bytes = true, fixed = true }
local VARBINARY = { "binary varying", bytes = true }
local BLOB = { "binary large object", bytes = true }
local TYPES = {
  INT = INT,
  INTEGER = INT,
  INT4 = INT,
  SMALLINT = SMALL,
  INT2 = SMALL,
  BIGINT = BIG,
  INT8 = BIG,
  REAL = REAL,
  FLOAT4 = REAL,
  FLOAT8 = DOUBLE,
  ["DOUBLE PRECISION"] = DOUBLE,
  DOUBLE = DOUBLE,
  NUMERIC = DECIMAL,
  DECIMAL = DECIMAL,
  DEC = DECIMAL,
  CHAR = CHAR,
  CHARACTER = CHAR,
  NCHAR = CHAR,
  ["NATIONAL CHAR"] = CHAR,
  ["NATIONAL CHARACTER"] = CHAR,
  VARCHAR = VARCHAR,
  ["CHAR VARYING"] = VARCHAR,
  ["CHARACTER VARYING"] = VARCHAR,
  ["NCHAR VARYING"] = VARCHAR,
  ["NATIONAL CHAR VARYING"] = VARCHAR,
  ["NATIONAL CHARACTER VARYING"] = VARCHAR,
  TEXT = { "text", chars = true },
  CLOB = CLOB,
  ["CHAR LARGE OBJECT"] = CLOB,
  ["CHARACTER LARGE OBJECT"] = CLOB,
  BINARY = BINARY,
  VARBINARY = VARBINARY,
  ["BINARY VARYING"] = VARBINARY,
  BLOB = BLOB,
  ["BINARY LARGE OBJECT"] = BLOB,
  BOOLEAN = { "boolean" },
  BOOL = { "boolean" },
  JSON = { "json" },
  DATE = { "date", time = 0 },
  TIME = { "time without time zone", time = 6 },
  ["TIME WITHOUT TIME ZONE"] = { "time without time zone", time = 6 },
  TIMETZ = { "time with time zone", time = 6 },
  ["TIME WITH TIME ZONE"] = { "time with time zone", time = 6 },
  TIMESTAMP = { "timestamp without time zone", time = 6 },
  ["TIMESTAMP WITHOUT TIME ZONE"] = { "timestamp without time zone", time = 6 },
  TIMESTAMPTZ = { "timestamp with time zone", time = 6 },
  ["TIMESTAMP WITH TIME ZONE"] = { "timestamp with time zone", time = 6 },
  INTERVAL = { "interval", time = 6 },
}

-- Put what a declared type is in a row's data type columns (COLUMNS, DOMAINS, ROUTINES,
-- PARAMETERS have the same). A type the standard has not is given as declared; none
-- (or ANY: any value) is NULL.
local function put_type(r, declared)
  if type(declared) ~= "string" or declared == "" then
    return
  end
  local u = declared:upper():gsub("%s+", " ")
  local a, b = u:match("%(%s*(%d+)%s*,?%s*(%d*)%s*%)")
  local base = u:gsub("%s*%b()%s*", " "):gsub("^ ", ""):gsub(" $", "")
  if base == "ANY" then
    return
  elseif base:find("%]$") or base:find(" ARRAY$") then
    r.data_type = "ARRAY"
    return
  end
  local n, scale = tonumber(a), tonumber(b)
  local t = TYPES[base]
  if base == "FLOAT" then
    t = n and n <= 24 and REAL or DOUBLE
  end
  if not t then
    r.data_type = declared
    return
  end
  r.data_type = t[1]
  if t.bits then
    r.numeric_precision, r.numeric_precision_radix, r.numeric_scale = t.bits, 2, t.scale
  elseif t.decimal then
    r.numeric_precision_radix = 10
    if n then
      r.numeric_precision, r.numeric_scale = n, scale or 0
    end
  elseif t.chars or t.bytes then
    n = n or (t.fixed and 1) or nil
    r.character_maximum_length = n
    r.character_octet_length = n and (t.chars and n * 4 or n) -- UTF-8's longest
  elseif t.time then
    r.datetime_precision = t.time > 0 and n and math.min(n, 6) or t.time
  end
end

-- The relations -------------------------------------------------------------------------

-- What a listing works with: { session, dbs, rels }.
local function context(dbs)
  return { dbs = dbs, session = { dbs = dbs, realm = dbs.realm } }
end

-- The databases the views tell of, in order: { schema, unit, inner }, the built-in ones
-- (flatql, information_schema) with system.
local function schemas(cx)
  if cx.schemas then
    return cx.schemas
  end
  local out = {}
  for _, sc in ipairs(meta.databases(cx.dbs)) do
    if cx.dbs:is_system(sc) then
      out[#out + 1] = { schema = sc, system = true }
    else
      local unit, inner = cx.dbs:unit_of(sc)
      out[#out + 1] = { schema = sc, unit = unit, inner = inner }
    end
  end
  if cx.dbs:is_system(M.NAME) then
    out[#out + 1] = { schema = M.NAME, system = true }
  end
  cx.schemas = out
  return out
end

-- The tables and views, by database and name: { schema, def, st, unit, inner, kind }.
-- Materialized views are not the standard's and not among them, as in PostgreSQL.
local function relations(cx)
  if cx.rels then
    return cx.rels
  end
  local out = {}
  for _, s in ipairs(schemas(cx)) do
    local names, seen = {}, {}
    local function add(n)
      if not seen[lower(n)] then
        seen[lower(n)] = true
        names[#names + 1] = n
      end
    end
    if s.schema == M.NAME and s.system then
      names = M.NAMES
    elseif s.system then
      for _, list in ipairs({ catalog.SYSTEM_NAMES, meta.NAMES }) do
        for _, n in ipairs(list) do
          add(n)
        end
      end
    else
      for _, n in ipairs(s.unit.catalog:tables(s.inner)) do
        add(n)
      end
      local info = s.unit.dirs[s.inner]
      for _, f in pairs(info and info.files or {}) do
        add(f.name)
      end
    end
    if names ~= M.NAMES then
      table.sort(names, function(a, b)
        return lower(a) < lower(b)
      end)
    end
    for _, n in ipairs(names) do
      local def, st
      if not s.system then
        local _
        _, def, st = cx.dbs:find(s.schema, n)
      elseif s.schema == M.NAME then
        def = defs[n]
      else
        def = meta.def(n) or catalog.system_def(n)
      end
      ---@cast def -nil
      if not def.matview then
        out[#out + 1] = {
          schema = s.schema,
          def = def,
          st = st,
          unit = s.unit,
          inner = s.inner,
          system = s.system,
          view = def.view or def.computed or false,
        }
      end
    end
  end
  cx.rels = out
  return out
end

-- A relation's columns: a view's are its query's, none when it does not plan now.
local function columns_of(cx, rel)
  if not rel.def.view then
    return rel.def.columns
  end
  if rel.columns == nil then
    local ok, d = pcall(require("flatql.planner").view_def, cx.session, rel.schema, rel.def)
    rel.columns = ok and d.columns or {}
  end
  return rel.columns
end

-- What statements a relation takes without INSTEAD OF triggers (PostgreSQL's
-- relation_is_updatable): { insert, update, delete, columns = { [name] = true } or true
-- (all of them) }.
local function writes(cx, schema, def)
  local w = { insert = false, update = false, delete = false, columns = {} }
  if def.matview then
    return w
  elseif def.system then
    if not def.computed and require("flatql.syswrite").WRITABLE[def.name] then
      return { insert = true, update = true, delete = true, columns = true }
    end
    return w
  elseif def.foreign then
    local med = require("flatql.med")
    for _, op in ipairs({ "insert", "update", "delete" }) do
      w[op] = pcall(med.writable, cx.session, schema, def, op)
    end
    w.columns = w.update and w.delete or {}
    return w
  elseif not def.view then
    return { insert = true, update = true, delete = true, columns = true }
  end
  local ok, info = pcall(require("flatql.viewwrite").analyze, cx.session, schema, def)
  if not ok or not info then
    return w
  end
  local base = writes(cx, info.schema, info.base)
  local any = false
  for i, c in ipairs(info.cols) do
    if c.base and (base.columns == true or base.columns[lower(c.base)]) then
      w.columns[lower(info.names[i])], any = true, true
    end
  end
  w.insert, w.update, w.delete = base.insert and any, base.update and any, base.delete
  return w
end

local function writes_of(cx, rel)
  rel.writes = rel.writes or writes(cx, rel.schema, rel.def)
  return rel.writes
end

-- The rows ------------------------------------------------------------------------------

local ROWS = {}

function ROWS.information_schema_catalog_name(_, emit)
  emit({ catalog_name = OWNER })
end

function ROWS.schemata(cx, emit)
  for _, s in ipairs(schemas(cx)) do
    emit({ catalog_name = OWNER, schema_name = s.schema, schema_owner = OWNER })
  end
end

function ROWS.tables(cx, emit)
  for _, rel in ipairs(relations(cx)) do
    local kind = "BASE TABLE"
    if rel.schema == "temp" then
      kind = "LOCAL TEMPORARY"
    elseif rel.view then
      kind = "VIEW"
    elseif rel.def.foreign then
      kind = "FOREIGN"
    end
    emit({
      table_catalog = OWNER,
      table_schema = rel.schema,
      table_name = rel.def.name,
      table_type = kind,
      is_insertable_into = yes(writes_of(cx, rel).insert),
      is_typed = "NO",
    })
  end
end

-- An identity column's columns, from the sequence it owns.
local function put_identity(r, rel, col)
  r.is_identity, r.identity_cycle = yes(col.identity), "NO"
  if not col.identity then
    return
  end
  local seq = require("flatql.sequence")
  local C = seq.C
  r.identity_generation = col.identity:upper()
  for _, q in ipairs(seq.owned(rel.unit, rel.inner, rel.def.name, col.name)) do
    if q[C.identity] == true then
      r.identity_start, r.identity_increment = digits(q[C.start]), digits(q[C.increment])
      r.identity_maximum, r.identity_minimum = digits(q[C.max]), digits(q[C.min])
      r.identity_cycle = yes(q[C.cycle] == true)
    end
  end
end

function ROWS.columns(cx, emit)
  for _, rel in ipairs(relations(cx)) do
    local w = writes_of(cx, rel)
    for i, c in ipairs(columns_of(cx, rel)) do
      local r = {
        table_catalog = OWNER,
        table_schema = rel.schema,
        table_name = rel.def.name,
        column_name = c.name,
        ordinal_position = i,
        column_default = c.default_sql,
        dtd_identifier = ("%d"):format(i),
        is_self_referencing = "NO",
        is_generated = c.generated and "ALWAYS" or "NEVER",
        generation_expression = c.generated and c.generated.sql,
        is_updatable = yes(w.columns == true or w.columns[lower(c.name)]),
      }
      -- A view's column that is no column of a table has no declared type: its affinity's.
      local declared = c.type or rel.def.view and c.affinity ~= "ANY" and c.affinity
      local dom = rel.unit and rel.unit.catalog:domain(rel.inner, declared)
      if dom then
        declared = dom.base
        r.domain_catalog, r.domain_schema, r.domain_name = OWNER, dom.schema, dom.name
        if dom.schema == rel.inner then
          r.domain_schema = rel.schema -- an attached database's, by its name here
        end
      end
      put_type(r, declared)
      r.is_nullable = yes(not (c.notnull or dom and dom.notnull))
      local coll = c.collation
      if coll and coll:upper() ~= "BINARY" then
        r.collation_catalog, r.collation_schema, r.collation_name = OWNER, "flatql", coll
      end
      put_identity(r, rel, c)
      emit(r)
    end
  end
end

function ROWS.views(cx, emit)
  local planner = require("flatql.planner")
  local trigger = require("flatql.trigger")
  for _, rel in ipairs(relations(cx)) do
    if rel.view then
      local w = writes_of(cx, rel)
      local r = {
        table_catalog = OWNER,
        table_schema = rel.schema,
        table_name = rel.def.name,
        check_option = "NONE",
        is_updatable = yes(w.update and w.delete),
        is_insertable_into = yes(w.insert),
      }
      local on = {}
      if rel.def.view then
        local _, _, check = planner.view_query(rel.def, rel.schema)
        r.view_definition = rel.def.query_sql
        r.check_option = check and check:upper() or "NONE"
        local ok, list = pcall(trigger.of, cx.session, rel.schema, rel.def)
        for _, t in ipairs(ok and list or {}) do
          on[t.event] = on[t.event] or t.timing == "instead"
        end
      end
      r.is_trigger_updatable = yes(on.update)
      r.is_trigger_deletable = yes(on.delete)
      r.is_trigger_insertable_into = yes(on.insert)
      emit(r)
    end
  end
end

---The rows of a view now. While they are made, a user's view that reads this schema (or
---flatql.table_list) is planned, not run: it finds no rows.
---@param dbs table the session's databases
---@param name string one of M.NAMES
---@return table[]
function M.rows(dbs, name)
  local rows = {}
  if dbs.listing then
    return rows
  end
  local cols = defs[name].columns
  local n = #cols
  dbs.listing = true
  local ok, err = pcall(ROWS[name], context(dbs), function(r)
    local row = {}
    for i = 1, n do
      local v = r[cols[i].name]
      if v == nil or v == false then
        v = NULL
      elseif type(v) == "number" then
        v = floor(v)
      end
      row[i] = v
    end
    rows[#rows + 1] = row
  end)
  dbs.listing = nil
  if not ok then
    error(err, 0)
  end
  return rows
end

return M
