-- The catalog (ARCHITECTURE.md#metadata): what tables exist and how they are declared, kept
-- as the rows of the system tables of the `flatql` database (design 7.5): tables, columns,
-- indexes, index_columns, constraints, settings. Views are rows of tables (type 'view', sql their
-- CREATE VIEW). The rows are the truth; a table's definition (def) is derived
-- from them, so hand-edited .flatql/*.json files (milestone 6) and DDL meet in one form.
-- Queries read the rows as they are: SELECT * FROM flatql.columns.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local sysversion = require("flatql.sysversion")

local NULL = T.NULL

-- The system tables' columns, fixed (not recorded in columns.json). Names are SQLite's
-- (PRAGMA table_info, index_list, index_xinfo), else PostgreSQL's.
M.SYSTEM = {
  tables = {
    { "schema", "TEXT" },
    { "name", "TEXT" },
    -- table / view / trigger / foreign (a foreign table: SQL/MED) / matview (a materialized
    -- view: a table of its query's rows, sql its CREATE MATERIALIZED VIEW)
    { "type", "TEXT" },
    { "format", "TEXT" }, -- USING
    { "format_options", "TEXT" }, -- WITH (...), as a JSON object
    { "sql", "TEXT" }, -- a view's CREATE VIEW statement
    { "without_rowid", "BOOLEAN", omit = true }, -- WITHOUT ROWID (NULL: not)
    { "server", "TEXT", omit = true }, -- a foreign table's server (pg_foreign_table)
    { "ftoptions", "TEXT", omit = true }, -- its OPTIONS, a JSON object (NULL: none)
    -- A materialized view's: false until REFRESH fills it (WITH NO DATA)
    { "populated", "BOOLEAN", omit = true },
    -- When a trigger was made (UTC; NULL: before 0.13.0, and for all else)
    { "created", "TEXT", omit = true },
    { "of_type", "TEXT", omit = true }, -- a typed table's type (typedtable.lua)
    { "under", "TEXT", omit = true }, -- the table a subtable is directly under (subtable.lua)
  },
  columns = {
    { "schema", "TEXT" },
    { "tbl_name", "TEXT" },
    { "cid", "INTEGER" },
    { "name", "TEXT" },
    { "type", "TEXT" },
    { "notnull", "BOOLEAN" },
    { "dflt_value", "TEXT" }, -- the DEFAULT expression's text
    { "pk", "INTEGER" }, -- position in the primary key, 0 if not in it
    { "collation", "TEXT" },
    { "autoincrement", "BOOLEAN" },
    { "notnull_conflict", "TEXT", omit = true }, -- NOT NULL ON CONFLICT (NULL: none)
    { "type_extension", "TEXT", omit = true }, -- the extension of its data type (16.10)
    { "generated", "TEXT", omit = true }, -- a generated column's expression (AS (...))
    { "generated_kind", "TEXT", omit = true }, -- virtual or stored
    { "fdw_options", "TEXT", omit = true }, -- a foreign table column's OPTIONS (JSON)
    -- An identity column's GENERATED ALWAYS | BY DEFAULT AS IDENTITY: always, by default
    -- (PostgreSQL's attidentity); its sequence is the one of flatql.sequences it owns
    -- with identity true.
    { "identity", "TEXT", omit = true },
  },
  indexes = {
    { "schema", "TEXT" },
    { "tbl_name", "TEXT" },
    { "seq", "INTEGER" },
    { "name", "TEXT" },
    { "unique", "BOOLEAN" },
    { "origin", "TEXT" }, -- pk, u (UNIQUE), c (CREATE INDEX, phase 3)
    { "partial", "BOOLEAN" },
    { "type", "TEXT" }, -- the index type: hash (PRIMARY KEY, UNIQUE), ordered or hash
    { "where_sql", "TEXT", omit = true }, -- a partial index's WHERE
    { "on_conflict", "TEXT", omit = true }, -- the constraint's ON CONFLICT (NULL: none)
    -- A deferrable PRIMARY KEY's or UNIQUE's: immediate (checked at the statement's end),
    -- deferred (at COMMIT); NULL: not deferrable (at each row)
    { "deferrable", "TEXT", omit = true },
    { "constraint_name", "TEXT", omit = true }, -- its CONSTRAINT name (NULL: none)
    -- PostgreSQL's pg_index.indnullsnotdistinct: a UNIQUE's NULLs equal (else NULL)
    { "nulls_not_distinct", "BOOLEAN", omit = true },
    -- UNIQUE (VALUE): its columns are the table's, those added later too (else NULL)
    { "entire_row", "BOOLEAN", omit = true },
    -- A period's name: p WITHOUT OVERLAPS (a key may be there twice, not at one time)
    { "period", "TEXT", omit = true },
  },
  index_columns = {
    { "schema", "TEXT" },
    { "tbl_name", "TEXT" },
    { "index_name", "TEXT" },
    { "seqno", "INTEGER" },
    { "cid", "INTEGER" }, -- -2 for an expression (PRAGMA index_xinfo)
    { "name", "TEXT" }, -- NULL for an expression
    { "desc", "BOOLEAN" },
    { "coll", "TEXT" },
    { "expr", "TEXT", omit = true }, -- an expression's text
  },
  -- PostgreSQL's pg_constraint: CHECK constraints (type 'c') and FOREIGN KEYs (type 'f'),
  -- in their declaration's order.
  constraints = {
    { "schema", "TEXT" },
    { "tbl_name", "TEXT" },
    { "name", "TEXT" }, -- CONSTRAINT name, NULL without one
    { "type", "TEXT" }, -- c (CHECK), f (FOREIGN KEY)
    { "sql", "TEXT" }, -- a CHECK's expression's text (NULL for a FOREIGN KEY)
    { "cid", "INTEGER", omit = true }, -- a column constraint's column (NULL: a table's)
    { "columns", "TEXT", omit = true }, -- a FOREIGN KEY's columns: a JSON array of names
    { "ref_table", "TEXT", omit = true }, -- the parent table (of the same database)
    { "ref_columns", "TEXT", omit = true }, -- its columns (JSON array); NULL: its PRIMARY KEY
    { "on_delete", "TEXT", omit = true }, -- set null, set default, cascade, restrict
    { "on_update", "TEXT", omit = true }, -- NULL for either: no action
    -- DEFERRABLE INITIALLY DEFERRED: true, DEFERRABLE [INITIALLY IMMEDIATE]: false
    { "deferred", "BOOLEAN", omit = true },
    { "match", "TEXT", omit = true }, -- full (MATCH FULL); NULL: MATCH SIMPLE
    { "enforced", "BOOLEAN", omit = true }, -- false: NOT ENFORCED; NULL: enforced
    -- FOREIGN KEY (..., PERIOD p) REFERENCES t (..., PERIOD q): p and q
    { "period", "TEXT", omit = true },
    { "ref_period", "TEXT", omit = true },
  },
  -- The periods of tables (9075-2 4.14.1, the PERIODS view): PERIOD FOR name (start, end),
  -- its columns by their names (period.lua).
  periods = {
    { "schema", "TEXT" },
    { "tbl_name", "TEXT" },
    { "name", "TEXT" },
    { "start_column", "TEXT" },
    { "end_column", "TEXT" },
  },
  -- PostgreSQL's pg_settings: the unit's defaults (isolation_level).
  settings = {
    { "name", "TEXT" },
    { "setting", "TEXT" },
  },
  -- The databases CREATE DATABASE made (design 7.4): their directories are subdirectories.
  databases = {
    { "name", "TEXT" },
    { "origin", "TEXT" }, -- create
    { "path", "TEXT", omit = true }, -- CREATE SCHEMA ... PATH (sqlpath.lua; NULL: none)
    { "character_set", "TEXT", omit = true }, -- DEFAULT CHARACTER SET, as written
  },
  -- PostgreSQL's pg_extension: the extensions CREATE EXTENSION declared (design 16.4),
  -- enabled whenever the unit is opened.
  extensions = {
    { "extname", "TEXT" },
    { "extversion", "TEXT" },
  },
  -- The backups of the files an upgrade rewrote (design 16.8): each file as
  -- .<name>.flatql-backup-<id> in the metadata directory's backup/ (backup.lua).
  backups = {
    { "id", "INTEGER" },
    { "extname", "TEXT" },
    { "from_version", "TEXT" },
    { "to_version", "TEXT" },
    { "created", "TEXT" }, -- UTC, YYYY-MM-DD HH:MM:SS
    { "files", "TEXT" }, -- JSON: [{"file": path from the unit's root, "bytes": n}]
    { "restored", "BOOLEAN" },
  },
  -- SQL/MED (ISO/IEC 9075-9), PostgreSQL's catalogs: pg_foreign_data_wrapper,
  -- pg_foreign_server, pg_user_mapping. Options are JSON objects, in the order given.
  foreign_data_wrappers = {
    { "fdwname", "TEXT" },
    { "fdwhandler", "TEXT" }, -- NULL: NO HANDLER
    { "fdwvalidator", "TEXT" }, -- NULL: NO VALIDATOR
    { "fdwoptions", "TEXT" },
  },
  foreign_servers = {
    { "srvname", "TEXT" },
    { "srvfdw", "TEXT" },
    { "srvtype", "TEXT" },
    { "srvversion", "TEXT" },
    { "srvoptions", "TEXT" },
  },
  user_mappings = {
    { "umuser", "TEXT" }, -- public or current_user (flatql has one user: the handle)
    { "srvname", "TEXT" },
    { "umoptions", "TEXT" },
  },
  -- PostgreSQL's pg_sequence (CREATE SEQUENCE): a sequence's definition. Its value is not
  -- here: sequence_values.json (sequence.lua), written outside transactions. seqid names
  -- it there; owned_table and owned_column: OWNED BY's column, dropped with it.
  sequences = {
    { "schema", "TEXT" },
    { "name", "TEXT" },
    { "seqid", "TEXT" },
    { "seqtypid", "TEXT" }, -- smallint, integer, bigint
    { "seqstart", "INTEGER" },
    { "seqincrement", "INTEGER" },
    { "seqmax", "INTEGER" },
    { "seqmin", "INTEGER" },
    { "seqcache", "INTEGER" },
    { "seqcycle", "BOOLEAN" },
    { "owned_table", "TEXT" },
    { "owned_column", "TEXT" },
    { "seqvalue", "TEXT" }, -- its entry in sequence_values.json (sequence.lua)
    { "seqidentity", "BOOLEAN" }, -- an identity column's (OWNED BY it): dropped with it only
  },
  -- PostgreSQL's pg_type of a domain (CREATE DOMAIN): its base type as written (a domain's
  -- name for a domain over a domain), collation and DEFAULT's text, both taken from its
  -- base domain when it gave none (typecmds.c DefineDomain).
  domains = {
    { "schema", "TEXT" },
    { "name", "TEXT" },
    { "type", "TEXT" },
    { "collation", "TEXT" },
    { "dflt_value", "TEXT" },
  },
  -- PostgreSQL's pg_constraint of domains: NOT NULL (type n, at most one) and CHECK (c,
  -- its expression's text, VALUE the value), in the order made; validated false: NOT
  -- VALID (ALTER DOMAIN ... ADD), the rows there not checked.
  domain_constraints = {
    { "schema", "TEXT" },
    { "domain", "TEXT" },
    { "name", "TEXT" },
    { "type", "TEXT" },
    { "sql", "TEXT" },
    { "validated", "BOOLEAN" },
  },
  -- Collations made by CREATE COLLATION (collation.lua): source the built-in one or the
  -- extension's whose order they have (of a collation made from another, that one's), pad
  -- whether spaces at the end make no difference; NULL: as the source has it; the character set
  -- it is FOR, as written, NULL for Unicode's.
  collations = {
    { "schema", "TEXT" },
    { "name", "TEXT" },
    { "source", "TEXT" },
    { "pad", "BOOLEAN" },
    { "character_set", "TEXT", omit = true },
  },
  -- Character sets made by CREATE CHARACTER SET (usercharset.lua): source the built-in one whose
  -- characters they have, the collation of their texts or NULL.
  character_sets = {
    { "schema", "TEXT" },
    { "name", "TEXT" },
    { "source", "TEXT" },
    { "collation", "TEXT" },
  },
  -- Transliterations made by CREATE TRANSLATION (translation.lua): the character sets they are for
  -- and to, as written, and the specific name of their function.
  translations = {
    { "schema", "TEXT" },
    { "name", "TEXT" },
    { "source", "TEXT" },
    { "target", "TEXT" },
    { "routine", "TEXT" },
  },
  -- Distinct types (the standard's S011, CREATE TYPE; distinct.lua): the type whose values
  -- they have, as written; the names of the functions that convert to and from it, NULL when
  -- not given: the type's own name, and its source type's (9075-2 9.9). A structured type
  -- (structured.lua) has no source but its attributes, a JSON array of { name, type, default?,
  -- collate? }, whether it is FINAL and INSTANTIABLE, and the type it is UNDER, whose attributes
  -- come before its own; the methods specified, a JSON array (method.lua); its ordering, with
  -- the specific name of its function (ordering.lua); and what references to it are made of when
  -- the system does not generate them, USING type or FROM [attributes] (reference.lua). The
  -- transform groups of either kind of type, a JSON array (transform.lua).
  types = {
    { "schema", "TEXT" },
    { "name", "TEXT" },
    { "source", "TEXT" },
    { "to_distinct", "TEXT" },
    { "to_source", "TEXT" },
    { "attributes", "TEXT", omit = true },
    { "final", "BOOLEAN", omit = true },
    { "instantiable", "BOOLEAN", omit = true },
    { "supertype", "TEXT", omit = true },
    { "methods", "TEXT", omit = true },
    { "ordering", "TEXT", omit = true },
    { "ordering_routine", "TEXT", omit = true },
    { "reference", "TEXT", omit = true },
    { "transforms", "TEXT", omit = true },
  },
  -- User-defined casts (the standard's S211, CREATE CAST; usercast.lua): the two types as
  -- written, a distinct type by its name; the specific name of the function; whether it converts
  -- a value that is stored (AS ASSIGNMENT). A distinct type's own two have no row, but one
  -- without a function when dropped (assignment NULL too) or made again.
  casts = {
    { "schema", "TEXT" },
    { "source", "TEXT" },
    { "target", "TEXT" },
    { "routine", "TEXT" },
    { "assignment", "BOOLEAN" },
  },
  -- Registered XML schemas (CREATE XMLSCHEMA; xmlschema.lua): the target namespace ("" for none),
  -- the location given, the document.
  xmlschemas = {
    { "schema", "TEXT" },
    { "name", "TEXT" },
    { "namespace", "TEXT" },
    { "location", "TEXT" },
    { "text", "TEXT" },
  },
  -- Assertions (the standard's F521; assertion.lua): a condition of the whole database, its
  -- text. deferred: NULL NOT DEFERRABLE, false DEFERRABLE, true INITIALLY DEFERRED.
  assertions = {
    { "schema", "TEXT" },
    { "name", "TEXT" },
    { "sql", "TEXT" },
    { "deferred", "BOOLEAN" },
  },
  -- PostgreSQL's pg_description (COMMENT ON): an object's comment. A table's, a view's, a
  -- materialized view's, a foreign table's, a sequence's, a domain's: objname NULL; a
  -- column's, an index's, a trigger's: its name, tbl_name its table; a server's, a
  -- wrapper's: schema and tbl_name NULL.
  comments = {
    { "schema", "TEXT" },
    { "tbl_name", "TEXT" },
    -- table, view, materialized view, foreign table, sequence, column, index, trigger,
    -- server, foreign data wrapper, domain
    { "objtype", "TEXT" },
    { "objname", "TEXT" },
    { "description", "TEXT" },
  },
  -- SQL-invoked routines (CREATE FUNCTION, CREATE PROCEDURE; the standard's ROUTINES and
  -- PARAMETERS views, PostgreSQL's pg_proc): kind function or procedure; params a JSON
  -- array of { name?, mode? (out, inout; else in), type, default? (its text) }; returns the
  -- result's type (NULL for a procedure); deterministic; null_call false: RETURNS NULL ON
  -- NULL INPUT; data_access CONTAINS SQL, READS SQL DATA, MODIFIES SQL DATA or NO SQL; sql
  -- the CREATE text, which is what it is (the others say what it says).
  routines = {
    { "schema", "TEXT" },
    { "name", "TEXT" },
    { "kind", "TEXT" },
    { "params", "TEXT" },
    { "returns", "TEXT" },
    { "deterministic", "BOOLEAN" },
    { "null_call", "BOOLEAN" },
    { "data_access", "TEXT" },
    { "sql", "TEXT" },
    -- When it was made, and last replaced or its text rewritten by a RENAME (UTC; NULL:
    -- before 0.13.0)
    { "created", "TEXT", omit = true },
    { "altered", "TEXT", omit = true },
    -- Its specific name: unique in its database (NULL: before 0.13.0's overloading)
    { "specific", "TEXT", omit = true },
    -- A method's type
    { "type", "TEXT", omit = true },
  },
}

---The time now as the system tables record it: UTC, to the hundredth of a second (the
---standard's TIMESTAMP(2) of CREATED), not later than it is.
---@param session table
---@return string
function M.now(session)
  local ms = (session.clock or require("flatql.date").clock)()
  local text = os.date("!%Y-%m-%d %H:%M:%S", math.floor(ms / 1000))
  return ("%s.%02d"):format(text, math.floor(ms % 1000 / 10))
end

M.SYSTEM_NAMES = {
  "tables",
  "columns",
  "indexes",
  "index_columns",
  "constraints",
  "periods",
  "settings",
  "databases",
  "extensions",
  "backups",
  "foreign_data_wrappers",
  "foreign_servers",
  "user_mappings",
  "comments",
  "sequences",
  "domains",
  "domain_constraints",
  "routines",
  "assertions",
  "types",
  "collations",
  "casts",
  "xmlschemas",
  "character_sets",
  "translations",
}

-- The system tables whose rows are a table's: schema and table name first.
local TABLE_ROWS = {
  "tables",
  "columns",
  "indexes",
  "index_columns",
  "constraints",
  "periods",
  "comments",
  "sequences",
}

---The settings flatql knows, and whether a value is one of them (normalized), else nil.
M.SETTINGS = {
  isolation_level = function(v)
    local ok, level = pcall(require("flatql.databases").isolation_level, v)
    return ok and level or nil
  end,
  -- How many backups of upgrades to keep per extension (design 16.8; 0: none written).
  backup_keep = function(v)
    local n = tonumber(v)
    if n and n >= 0 and n == math.floor(n) and n < 2 ^ 31 then
      return tostring(math.floor(n))
    end
    return nil
  end,
  -- Whether a session checks foreign keys unless it says (PRAGMA foreign_keys, the open
  -- option): "1" (the default) or "0".
  foreign_keys = function(v)
    return require("flatql.fkey").flag(v)
  end,
  -- PRAGMA user_version and application_id (SQLite's header values): 32-bit integers.
  user_version = function(v)
    return M.int32(v)
  end,
  application_id = function(v)
    return M.int32(v)
  end,
}

---A setting's 32-bit integer as text, or nil.
function M.int32(v)
  local n = tonumber(v)
  if n and n == math.floor(n) and n >= -2147483648 and n <= 2147483647 then
    return ("%d"):format(n)
  end
  return nil
end

local function lower(s)
  return (s:gsub("%u", string.lower))
end
M.lower = lower

local function by_name(columns)
  local map = {}
  for cid, c in ipairs(columns) do
    map[lower(c.name)] = cid
  end
  return map
end

-- The definition of a system table: its columns, no constraints, read-only. A column
-- marked omit (added in 0.4.0) is not written while it is NULL (storage.sync), so that
-- 0.3.0, which refuses a key it does not know, opens a database that does not use it.
local system_defs = {}
for name, cols in pairs(M.SYSTEM) do
  local columns = {}
  for i, c in ipairs(cols) do
    columns[i] = { name = c[1], type = c[2], affinity = T.affinity(c[2]), notnull = false, pk = 0 }
    columns[i].omit_null = c.omit
  end
  system_defs[name] = {
    schema = "flatql",
    name = name,
    columns = columns,
    by_name = by_name(columns),
    indexes = {},
    system = true,
  }
end

---A system table's definition, or nil.
---@param name string
---@return table?
function M.system_def(name)
  return system_defs[lower(name)]
end

local Catalog = {}
Catalog.__index = Catalog

---A catalog over the rows of its system tables: lists given (the stores of .flatql/'s
---files, design 7.5), else empty ones. The lists are changed in place, never replaced, so
---that they stay the rows of their stores.
---@param rows table<string, table[]>?
function M.new(rows)
  local self = setmetatable({ rows = {}, defs = {}, changed = false }, Catalog)
  for _, name in ipairs(M.SYSTEM_NAMES) do
    self.rows[name] = rows and rows[name] or {}
  end
  return self
end

---The data types of extensions (design 16.10), as the unit's realm has them: types =
---{ resolve(typename) -> xtype?, owner(typename) -> extension?, generation() }; set by
---databases.lua (a catalog without them has none).
---@param types table
function Catalog:set_types(types)
  self.types = types
  self.defs = {}
end

---The extension whose data type a declared type is, or nil.
---@param typename string?
---@return string?
function Catalog:type_owner(typename)
  local t = self.types
  return t and typename and t.owner(typename) or nil
end

---The collation an index takes on a column of a data type that orders its values
---("type:semver"), or nil.
---@param typename string?
---@return string?
function Catalog:type_collation(typename)
  local t = self.types
  local xt = t and typename and t.resolve(typename)
  return xt and xt.coll and xt.coll.name or nil
end

local function matches(row, schema, lname)
  return row[1] == schema and lower(row[2]) == lname
end

local function collation_in(self, schema, lname)
  for _, row in ipairs(self.rows.collations) do
    if row[1] == schema and lower(tostring(row[2])) == lname then
      return row
    end
  end
  return nil
end

---The row of flatql.collations a name written in an object of schema is of: found as a type's
---(domain_row); nil for another collation.
---@param schema string
---@param name string
---@return table?
function Catalog:collation_row(schema, name)
  if not self.rows.collations[1] then
    return nil
  end
  local lname = lower(name)
  local at, bare = M.type_parts(lname)
  return collation_in(self, schema, lname)
    or schema == "temp" and collation_in(self, "main", lname)
    or at and collation_in(self, at, bare)
    or nil
end

---The collation a PRIMARY KEY's, a UNIQUE's or an index's column is of when it is given none: its
---data type's own order, else the column's own (coll), else its domain's (parse_type.c
---GetColumnDefCollation).
---@param schema string
---@param typename string?
---@param coll string?
---@return string
function Catalog:default_collation(schema, typename, coll)
  local own = self:type_collation(typename) or coll
  local dom = not own and self:domain(schema, typename)
  if dom and dom.collation then
    own = dom.coll_name
    if dom.coll_row and self:collation_row(schema, own) ~= dom.coll_row then
      own = dom.coll_row[1] .. "." .. dom.coll_row[2]
    end
  end
  return own or "BINARY"
end

---The order a collation's name means in an object of schema, as Realm:collation knows it; for one
---of flatql.collations its row too.
---@param schema string
---@param name string
---@return string
---@return table?
function Catalog:order(schema, name)
  local row = self:collation_row(schema, name)
  return row and M.order_of(row) or name, row
end

-- The collations whose order is that of the bytes.
local BYTES = { binary = true, c = true, ucs_basic = true, rtrim = true }

---@param row table of flatql.collations
---@return string
function M.order_of(row)
  local source, pad = lower(tostring(row[3])), row[4]
  if pad == true then
    return BYTES[source] and "rtrim" or "pad:" .. source
  elseif pad == false and source == "rtrim" then
    return "binary"
  end
  return source
end

local function domain_in(self, schema, lname)
  for _, t in ipairs({ "domains", "types" }) do
    for _, row in ipairs(self.rows[t]) do
      if row[1] == schema and lower(tostring(row[2])) == lname then
        return row, t == "types"
      end
    end
  end
  return nil, false
end

---A type's name with its database's, "db.name", in two; nil without one.
---@param typename string
---@return string? schema
---@return string? name
function M.type_parts(typename)
  if typename:find("[sS][eE][tT]%s") then
    typename = require("flatql.charset").split(typename)
  end
  return typename:match("^([^.(]+)%.(.+)$")
end

---The row of flatql.domains or flatql.types (second: true) a declared type names for an
---object of schema (domain.lua, distinct.lua): of its database, of TEMP's then main's for
---TEMP's, or of the database it names; nil for another type.
---@param schema string
---@param typename any
---@return table?
---@return boolean? distinct
function Catalog:domain_row(schema, typename)
  if type(typename) ~= "string" or #self.rows.domains + #self.rows.types == 0 then
    return nil
  end
  local lname = lower(typename)
  local row, distinct = domain_in(self, schema, lname)
  if not row and schema == "temp" then
    row, distinct = domain_in(self, "main", lname)
  end
  local at, name = M.type_parts(lname)
  if not row and at then
    row, distinct = domain_in(self, at, name)
  end
  return row, distinct
end

local serials = 0

---The designator of a distinct or a structured type by its row: its alone, of every catalog's.
---@param row table
---@return string
function Catalog:type_key(row)
  if not self.serial then
    serials = serials + 1
    self.serial = serials
  end
  return ("=%d.%s"):format(self.serial, row[1] .. "\1" .. lower(tostring(row[2])))
end

-- Whether values made of a type are to be checked (domain.lua check).
local function checked(dom)
  return dom.checked or dom.notnull or dom.checks[1] ~= nil
end

---The type of arrays or multisets of a distinct type's or a domain's values (usd ARRAY[3]), as
---Catalog:domain gives a type: its base one of the source type's, element the type, or another of
---these; its key only with a distinct type in it.
---@param dom table
---@param typename string
---@return table
function M.collection_of(dom, typename)
  local _, max, kind = T.collection_type(typename)
  return {
    schema = dom.schema,
    name = typename,
    base = dom.base .. " " .. kind .. (max and ("[%d]"):format(max) or ""),
    notnull = false,
    checks = {},
    element = dom,
    composite = true,
    checked = checked(dom),
    key = dom.key and dom.key .. " " .. kind,
  }
end

---A row type with fields of distinct types or domains (ROW(x usd, y integer)), as Catalog:domain
---gives a type: its base one of the source types. fields: these types by the fields' places,
---element the first of them, the first distinct one if any is.
---@param ty table types.row_type's
---@param doms table [i] = a field's, or nil
---@return table
function M.row_of(ty, doms)
  local bases, keys, first, any = {}, {}, nil, false
  local builtin = require("flatql.overload").builtin
  for i, t in ipairs(ty.types) do
    local dom = doms[i]
    first = (not first or dom and dom.key and not first.key) and dom or first
    any = any or dom and checked(dom)
    bases[i] = dom and dom.base or t
    keys[i] = dom and dom.key or builtin(bases[i]) or bases[i]:upper()
  end
  return {
    schema = first.schema,
    name = ty.name,
    base = T.make_row_type(ty.names, bases).name,
    notnull = false,
    checks = {},
    element = first,
    fields = doms,
    composite = true,
    checked = any,
    key = first.key and T.make_row_type(ty.names, keys).name,
  }
end

---What a type named by find makes of a row type: M.row_of's, nil when no field is of a distinct
---type or a domain.
---@param typename string
---@param find fun(typename: string): table?
---@return table?
function M.row_domain(typename, find)
  local ty, doms = T.row_type(typename), {}
  if ty and ty.object then
    return nil -- (a structured type's own: structured.lua)
  end
  for i, t in ipairs(ty and ty.types or {}) do
    doms[i] = find(t)
  end
  return ty and next(doms) and M.row_of(ty, doms) or nil
end

---What a domain a declared type names is (domain.lua): { schema, name, base (the type
---that is no domain), collation?, default? (its DEFAULT's text), notnull (one of its chain
---is NOT NULL), checks ({ name, sql, schema } of the chain: a base domain's first, each domain's
---by name: typcache.c load_domaintype_info) }; nil for another type. Kept with the
---definitions, made again when the catalog changes. A distinct type (distinct.lua) is one
---too, of no constraints: { distinct = true, key (of it alone), to_distinct, to_source }; a
---structured type one with structured set (structured.lua describe).
---@param schema string
---@param typename any
---@return table?
function Catalog:domain(schema, typename)
  local row, distinct = self:domain_row(schema, typename)
  if not row then
    local xml = type(typename) == "string" and typename:find("(XMLSCHEMA ", 1, true)
    if xml and require("flatql.xmlschema").type_of(typename) then
      local at = schema .. "\3" .. typename
      local dom = self.defs[at]
        or require("flatql.xmlschema").domain(typename, schema, function(ref)
          return require("flatql.xmlschema").within(self, schema, ref)
        end)
      self.defs[at] = dom
      return dom
    end
    local usercharset = type(typename) == "string" and require("flatql.usercharset")
    if usercharset and usercharset.in_type(typename) then
      local at = schema .. "\4" .. typename
      local dom = self.defs[at]
        or usercharset.domain(typename, schema, function(written)
          return usercharset.within(self, schema, written), self
        end)
      self.defs[at] = dom
      return dom
    end
    local any = xml
      or type(typename) == "string"
        and (self.rows.types[1] or self.rows.domains[1] or self.rows.character_sets[1])
    local ref = any and T.ref_type(typename)
    if ref then
      local at = schema .. "\2" .. typename
      local dom = self.defs[at] or require("flatql.reference").describe(self, schema, ref)
      self.defs[at] = dom
      return dom
    end
    local of = any and T.collection_type(typename)
    local dom = of and self:domain(schema, of)
    if any and not of and T.row_type(typename) then
      return M.row_domain(typename, function(t)
        return self:domain(schema, t)
      end)
    end
    return dom and M.collection_of(dom, typename) or nil
  end
  local key = row[1] .. "\1" .. lower(tostring(row[2]))
  local info = self.defs[key]
  if info then
    return info
  end
  if distinct then
    info = {
      schema = row[1],
      name = row[2],
      base = tostring(row[3]),
      notnull = false,
      checks = {},
      distinct = true,
      key = self:type_key(row),
    }
    if type(row[6]) == "string" then
      require("flatql.structured").describe(self, row, info)
    else
      info.to_distinct = lower(tostring(row[4] ~= NULL and row[4] or row[2]))
      info.to_source =
        lower(row[5] ~= NULL and tostring(row[5]) or require("flatql.distinct").source_name(row[3]))
      if
        info.base:find("(XMLSCHEMA ", 1, true) or require("flatql.usercharset").in_type(info.base)
      then
        info.source = self:domain(row[1], info.base)
        info.base = info.source and info.source.base or info.base
      end
    end
    self.defs[key] = info
    return info
  end
  info = {
    schema = row[1],
    name = row[2],
    default = row[5] ~= NULL and row[5] or nil,
    notnull = false,
    checks = {},
  }
  if row[4] ~= NULL and row[4] then
    info.collation, info.coll_row = self:order(row[1], tostring(row[4]))
    info.coll_name = tostring(row[4])
  end
  local chain, seen = {}, {}
  local r = row ---@type table?
  while r and not seen[r] do
    seen[r], chain[#chain + 1] = true, r
    info.base = tostring(r[3])
    r = self:domain_row(r[1], r[3])
  end
  local inner = self:domain(chain[#chain][1], info.base)
  if inner and not inner.key then -- over arrays of a domain
    info.base, info.element, info.checked = inner.base, inner.element, inner.checked
    info.xmlschema, info.charset = inner.xmlschema, inner.charset
    if inner.collation and not info.collation then
      info.collation, info.coll_row, info.coll_name =
        inner.collation, inner.coll_row, inner.coll_name
    end
  end
  for i = #chain, 1, -1 do
    local lv, list = chain[i], {}
    local ln = lower(tostring(chain[i][2]))
    for _, c in ipairs(self.rows.domain_constraints) do
      if c[1] == lv[1] and lower(tostring(c[2])) == ln then
        if c[4] == "n" then
          info.notnull, info.notnull_name = true, tostring(c[3])
        else
          list[#list + 1] = { name = tostring(c[3]), sql = tostring(c[5]), schema = lv[1] }
        end
      end
    end
    table.sort(list, function(a, b)
      return a.name < b.name
    end)
    for _, c in ipairs(list) do
      info.checks[#info.checks + 1] = c
    end
  end
  self.defs[key] = info
  return info
end

-- A row of flatql.tables of a table or a view (a trigger's name is of another namespace,
-- as SQLite's trigHash).
local function matches_table(row, schema, lname)
  return row[1] == schema and row[3] ~= "trigger" and lower(row[2]) == lname
end

local function refill(list, from)
  for i = #list, 1, -1 do
    list[i] = nil
  end
  for i, r in ipairs(from) do
    list[i] = r
  end
end

-- Keep the rows for an undo, which puts them back in place.
function Catalog:snapshot()
  local saved = {}
  for _, name in ipairs(M.SYSTEM_NAMES) do
    local copy = {}
    for i, r in ipairs(self.rows[name]) do
      copy[i] = r
    end
    saved[name] = copy
  end
  self.defs = {}
  self.changed = true
  self.gen = (self.gen or 0) + 1
  return function()
    for _, name in ipairs(M.SYSTEM_NAMES) do
      refill(self.rows[name], saved[name])
    end
    self.defs = {}
    self.gen = self.gen + 1
  end
end

-- A list of names as a JSON array, and back (nil when the text is not one).
local function json_names(list)
  local out = {}
  for i, n in ipairs(list) do
    out[i] = require("flatql.jsonvalue").quote(n)
  end
  return "[" .. table.concat(out, ", ") .. "]"
end
M.json_names = json_names

function M.names_of(text)
  local tree = type(text) == "string" and require("flatql.jsonvalue").parse(text)
  if not tree or tree.t ~= "a" or tree.n == 0 then
    return nil
  end
  local out = {}
  for k = 1, tree.n do
    if tree[k].t ~= "s" then
      return nil
    end
    out[k] = tree[k].v
  end
  return out
end

---The column enforced of a constraint's row: false when it is NOT ENFORCED, else NULL.
---@param enforced boolean?
---@return any
function M.enforced_value(enforced)
  if enforced == false then
    return false
  end
  return NULL
end

---The flatql.constraints row of a CHECK; cid: a column's CHECK's column (0-based).
---@param schema string
---@param tname string
---@param name string?
---@param sql string
---@param cid integer?
---@param enforced boolean? false: NOT ENFORCED
---@return table
function M.check_row(schema, tname, name, sql, cid, enforced)
  return {
    schema,
    tname,
    name or NULL,
    "c",
    sql,
    cid or NULL,
    NULL,
    NULL,
    NULL,
    NULL,
    NULL,
    NULL,
    NULL,
    M.enforced_value(enforced),
    NULL,
    NULL,
  }
end

---The flatql.constraints row of a FOREIGN KEY (the parser's: name, columns, table,
---ref_columns, on_delete, on_update, deferred, match, enforced); cid: a column's
---REFERENCES's column.
---@param schema string
---@param tname string
---@param fk table
---@param cid integer? 0-based
---@return table
function M.fkey_row(schema, tname, fk, cid)
  local deferred = NULL ---@type any
  if fk.deferred then
    deferred = true
  elseif fk.deferrable then
    deferred = false
  end
  return {
    schema,
    tname,
    fk.name or NULL,
    "f",
    NULL,
    cid or NULL,
    json_names(fk.columns),
    fk.table,
    fk.ref_columns and json_names(fk.ref_columns) or NULL,
    fk.on_delete or NULL,
    fk.on_update or NULL,
    deferred,
    fk.match or NULL,
    M.enforced_value(fk.enforced),
    fk.period or NULL,
    fk.ref_period or NULL,
  }
end

---The flatql.periods row of a PERIOD FOR name (start, end) (the parser's).
---@param schema string
---@param tname string
---@param per table { name, from, to }
---@return table
function M.period_row(schema, tname, per)
  return { schema, tname, per.name, per.from, per.to }
end

local function json_object(pairs_)
  local out = {}
  for i, p in ipairs(pairs_) do
    local function q(s)
      return '"'
        .. s:gsub('[%c"\\]', function(c)
          return ("\\u%04x"):format(c:byte())
        end)
        .. '"'
    end
    out[i] = q(p.key) .. ": " .. q(p.value)
  end
  return "{" .. table.concat(out, ", ") .. "}"
end

---Record a table from its CREATE TABLE statement (already checked by the caller for the
---schema and the name), stored in format (the file extension; s.using when nil); returns
---the undo.
---@param schema string
---@param s table the create_table statement
---@param format string?
---@return fun() undo
function Catalog:add_table(schema, s, format)
  local columns = {}
  for i, c in ipairs(s.columns) do
    local k = lower(c.name)
    if columns[k] then
      E.raise("ERROR", "duplicate column name: %s", c.name)
    end
    columns[k] = i - 1
  end
  local function cid_of(name)
    local cid = columns[lower(name)]
    if not cid then
      E.raise("ERROR", "no such column: %s", name)
    end
    return cid
  end
  local pk = {}
  if s.primary_key then
    for n, k in ipairs(s.primary_key.columns) do
      pk[cid_of(k.name)] = n
      if s.columns[cid_of(k.name) + 1].generated then
        E.raise("ERROR", "generated columns cannot be part of the PRIMARY KEY")
      end
    end
  end
  local plain = false
  for _, c in ipairs(s.columns) do
    plain = plain or not c.generated
    if not c.hidden then
      sysversion.check_name(c.name)
    end
  end
  if not plain then
    E.raise("ERROR", "must have at least one non-generated column") -- build.c:2911
  end
  for _, c in ipairs(s.columns) do
    if c.autoincrement then
      local ty = (c.type or ""):upper()
      if ty ~= "INTEGER" or #s.primary_key.columns ~= 1 then
        E.raise("ERROR", "AUTOINCREMENT is only allowed on an INTEGER PRIMARY KEY")
      elseif s.without_rowid then
        E.raise("ERROR", "AUTOINCREMENT not allowed on WITHOUT ROWID tables") -- build.c:2884
      end
    end
  end
  if s.without_rowid and not s.primary_key then
    E.raise("ERROR", "PRIMARY KEY missing on table %s", s.name)
  end
  local undo = self:snapshot()
  self:drop_table_comments(schema, lower(s.name))
  local name = s.name
  local opts = #s.with > 0 and json_object(s.with) or NULL
  local r = self.rows
  local med = s.foreign and require("flatql.med")
  if med then
    r.tables[#r.tables + 1] = {
      schema,
      name,
      "foreign",
      NULL,
      NULL,
      NULL,
      NULL,
      s.server,
      med.encode(med.apply({}, s.options)),
      NULL,
      NULL,
      NULL,
      NULL,
    }
  else
    local mv = s.matview
    local populated = NULL ---@type any
    if mv then
      populated = mv.populated == true
    end
    r.tables[#r.tables + 1] = {
      schema,
      name,
      mv and "matview" or "table",
      format or s.using or NULL,
      opts,
      mv and mv.sql or NULL,
      s.without_rowid or NULL,
      NULL,
      NULL,
      populated,
      NULL,
      s.of and s.of.type or NULL,
      s.of and s.of.under and s.of.under.name or NULL,
    }
  end
  for i, c in ipairs(s.columns) do
    r.columns[#r.columns + 1] = {
      schema,
      name,
      i - 1,
      c.name,
      c.type or NULL,
      c.notnull,
      c.default_sql or NULL,
      pk[i - 1] or 0,
      c.collate or NULL,
      c.autoincrement,
      c.notnull_conflict or NULL,
      self:type_owner(c.type) or NULL,
      c.generated and c.generated.sql or NULL,
      c.generated and (c.generated.stored and "stored" or "virtual") or NULL,
      med and med.encode(med.apply({}, c.fdw_options)) or NULL,
      c.identity and c.identity.when or NULL,
    }
  end
  -- The INTEGER PRIMARY KEY (the rowid's alias: SQLite makes no index of it).
  local ipk = not s.without_rowid
    and s.primary_key
    and not s.primary_key.period
    and #s.primary_key.columns == 1
    and not s.primary_key.columns[1].desc
    and (s.columns[cid_of(s.primary_key.columns[1].name) + 1].type or ""):upper() == "INTEGER"
  local seq = 0
  local made = {} -- { key = columns and collations, row }
  local function index(origin, u)
    local cols, conflict, deferrable, cname = u.columns, u.conflict, u.deferrable, u.name
    local nulls, entire, period = u.nulls_not_distinct, u.entire, u.period
    local terms, parts = {}, {}
    for n, k in ipairs(cols) do
      local cid = cid_of(k.name)
      local col = s.columns[cid + 1]
      local coll = k.collate or self:default_collation(schema, col.type, col.collate)
      terms[n] = { cid = cid, coll = coll, desc = k.desc == true }
      parts[n] = cid .. " " .. lower(coll)
    end
    local key = table.concat(parts, ",") .. (nulls and " nulls" or "") .. (entire and " row" or "")
    key = key .. (period and " period" or "")
    -- A constraint of the same columns, collations and NULLs as one before makes no index of its
    -- own: the one before takes its ON CONFLICT, if it has none (build.c:4491).
    for _, m in ipairs(made) do
      if m.key == key then
        local had = m.row[10]
        if conflict and had ~= NULL and had ~= conflict then
          undo() -- nothing of the table stays
          E.raise("ERROR", "conflicting ON CONFLICT clauses specified")
        end
        if conflict and had == NULL then
          m.row[10] = conflict
        end
        -- one index for both: checked as the sooner of them
        local d = m.row[11]
        if d == NULL or not deferrable then
          m.row[11] = NULL
        elseif d == "deferred" then
          m.row[11] = deferrable
        end
        if m.row[12] == NULL then
          m.row[12] = cname or NULL
        end
        return
      end
    end
    seq = seq + 1
    local iname = ("flatql_autoindex_%s_%d"):format(name, seq)
    local row = {
      schema,
      name,
      seq - 1,
      iname,
      true,
      origin,
      false,
      "hash",
      NULL,
      conflict or NULL,
      deferrable or NULL,
      cname or NULL,
      nulls or NULL,
      entire or NULL,
      period or NULL,
    }
    r.indexes[#r.indexes + 1] = row
    if not (origin == "pk" and ipk) then
      made[#made + 1] = { key = key, row = row }
    end
    for n, t in ipairs(terms) do
      r.index_columns[#r.index_columns + 1] =
        { schema, name, iname, n - 1, t.cid, s.columns[t.cid + 1].name, t.desc, t.coll, NULL }
    end
  end
  if s.primary_key then
    if ipk and s.primary_key.deferrable then
      undo() -- nothing of the table stays
      E.raise("UNSUPPORTED", "a deferrable INTEGER PRIMARY KEY is not supported")
    end
    index("pk", s.primary_key)
  end
  for _, u in ipairs(s.unique) do
    index("u", u)
  end
  for _, c in ipairs(s.checks or {}) do
    local owner = NULL ---@type any
    for i, col in ipairs(s.columns) do
      if col == c.column then
        owner = i - 1
      end
    end
    r.constraints[#r.constraints + 1] = M.check_row(schema, name, c.name, c.sql, owner, c.enforced)
  end
  for _, fk in ipairs(s.foreign_keys or {}) do
    local cid = fk.column and cid_of(fk.columns[1]) or nil
    r.constraints[#r.constraints + 1] = M.fkey_row(schema, name, fk, cid)
  end
  for _, per in ipairs(s.periods or {}) do
    r.periods[#r.periods + 1] = M.period_row(schema, name, per)
  end
  return undo
end

---A key of a table's: for UNIQUE (VALUE) (9075-2 11.7, the standard's S291) one of every
---column, unless a column has that name.
---@param key table { columns, value? }
---@param columns table[] the table's, { name }
---@return table
function M.entire_key(key, columns)
  if not key.value then
    return key
  end
  local cols = {}
  for _, c in ipairs(columns) do
    if lower(c.name) == "value" then
      return key
    end
    cols[#cols + 1] = not c.hidden and { name = c.name } or nil
  end
  local out = {}
  for k, v in pairs(key) do
    out[k] = v
  end
  out.columns, out.entire = cols, true
  return out
end

---The index of that name in a schema, or nil: { table = its table's name, name, origin }.
---@param schema string
---@param name string
---@return table?
function Catalog:find_index(schema, name)
  local lname = lower(name)
  for _, row in ipairs(self.rows.indexes) do
    if row[1] == schema and type(row[4]) == "string" and lower(row[4]) == lname then
      return { table = row[2], name = row[4], origin = row[6] }
    end
  end
  return nil
end

---Record an index CREATE INDEX made on a table: its terms { cid (0-based; -2 for an
---expression), name, desc, coll, expr }, unique, type (ordered or hash), a partial
---index's WHERE; returns the undo.
---@param schema string
---@param tbl string the table's name as recorded
---@param name string
---@param unique boolean
---@param kind string
---@param terms table[]
---@param where_sql string?
---@param nulls true? NULLS NOT DISTINCT
---@return fun() undo
function Catalog:add_index(schema, tbl, name, unique, kind, terms, where_sql, nulls)
  local undo = self:snapshot()
  self:drop_comments(schema, "index", lower(name)) -- left by a version without comments
  local r = self.rows
  local seq, ltbl = 0, lower(tbl)
  for _, row in ipairs(r.indexes) do
    if matches(row, schema, ltbl) and type(row[3]) == "number" and row[3] >= seq then
      seq = row[3] + 1
    end
  end
  r.indexes[#r.indexes + 1] = {
    schema,
    tbl,
    seq,
    name,
    unique,
    "c",
    where_sql ~= nil,
    kind,
    where_sql or NULL,
    NULL,
    NULL,
    NULL,
    nulls or NULL,
    NULL,
    NULL,
  }
  for n, t in ipairs(terms) do
    r.index_columns[#r.index_columns + 1] =
      { schema, tbl, name, n - 1, t.cid, t.name or NULL, t.desc == true, t.coll, t.expr or NULL }
  end
  return undo
end

---Record a PRIMARY KEY or UNIQUE constraint added to a table (ALTER TABLE ... ADD): its
---index, under the first flatql_autoindex_ name free, a PRIMARY KEY's before the table's
---others (as CREATE TABLE records it: a definition's first index is its key's), and the
---columns' place in the key. key: { origin = "pk" | "u", terms = { { cid (0-based), name,
---desc, coll } }, conflict, deferrable, name, nulls, entire, period }; returns the undo.
---@param schema string
---@param tbl string the table's name as recorded
---@param key table
---@return fun() undo
function Catalog:add_key(schema, tbl, key)
  local undo = self:snapshot()
  local r, ltbl = self.rows, lower(tbl)
  local n = 1
  while self:find_index(schema, ("flatql_autoindex_%s_%d"):format(tbl, n)) do
    n = n + 1
  end
  local iname = ("flatql_autoindex_%s_%d"):format(tbl, n)
  self:drop_comments(schema, "index", lower(iname))
  local pk = key.origin == "pk"
  local kept, seq, at = {}, pk and 1 or 0, nil
  for _, row in ipairs(r.indexes) do
    if matches(row, schema, ltbl) then
      at = at or #kept + 1
      if row[3] ~= seq then
        local c = {}
        for i = 1, #row do
          c[i] = row[i]
        end
        c[3], row = seq, c
      end
      seq = seq + 1
    end
    kept[#kept + 1] = row
  end
  table.insert(kept, pk and at or #kept + 1, {
    schema,
    tbl,
    pk and 0 or seq,
    iname,
    true,
    key.origin,
    false,
    "hash",
    NULL,
    key.conflict or NULL,
    key.deferrable or NULL,
    key.name or NULL,
    key.nulls or NULL,
    key.entire or NULL,
    key.period or NULL,
  })
  refill(r.indexes, kept)
  local place = {}
  for i, t in ipairs(key.terms) do
    place[t.cid] = i
    r.index_columns[#r.index_columns + 1] =
      { schema, tbl, iname, i - 1, t.cid, t.name, t.desc == true, t.coll, NULL }
  end
  for i, row in ipairs(r.columns) do
    if pk and matches(row, schema, ltbl) and place[row[3]] then
      local c = {}
      for k = 1, #row do
        c[k] = row[k]
      end
      c[8] = place[row[3]]
      r.columns[i] = c
    end
  end
  return undo
end

---Forget a table's PRIMARY KEY's columns (its index: remove_index), which stay NOT NULL
---(PostgreSQL's); returns the undo.
---@param schema string
---@param tbl string
---@return fun() undo
function Catalog:remove_primary_key(schema, tbl)
  local ltbl = lower(tbl)
  return self:update(function(t, row)
    if t == "columns" and matches(row, schema, ltbl) and (tonumber(row[8]) or 0) > 0 then
      local c = {}
      for k = 1, #row do
        c[k] = row[k]
      end
      c[6], c[8] = true, 0
      return c
    end
  end)
end

---Forget an index (DROP INDEX); returns the undo.
---@param schema string
---@param name string
---@return fun() undo
function Catalog:remove_index(schema, name)
  local undo = self:snapshot()
  local lname = lower(name)
  self:drop_comments(schema, "index", lname)
  for _, t in ipairs({ { "indexes", 4 }, { "index_columns", 3 } }) do
    local kept = {}
    for _, row in ipairs(self.rows[t[1]]) do
      local v = row[t[2]]
      if not (row[1] == schema and type(v) == "string" and lower(v) == lname) then
        kept[#kept + 1] = row
      end
    end
    refill(self.rows[t[1]], kept)
  end
  return undo
end

---Record a view from its CREATE VIEW statement, as CREATE VIEW name [(columns)] AS query
---(its text as written); returns the undo.
---@param schema string
---@param s table the create_view statement
---@return fun() undo
function Catalog:add_view(schema, s)
  local undo = self:snapshot()
  self:drop_table_comments(schema, lower(s.name))
  local r = self.rows
  local row = { schema, s.name, "view", NULL, NULL, M.view_sql(s), NULL, NULL, NULL, NULL, NULL }
  row[12] = s.of and s.of.type or NULL -- a view of a type (typedview.lua)
  row[13] = s.of and s.of.under and s.of.under.name or NULL
  r.tables[#r.tables + 1] = row
  return undo
end

---A view's text, as flatql.tables has it.
---@param s table the create_view statement
---@return string
function M.view_sql(s)
  local cols = {}
  for i, c in ipairs(s.columns or {}) do
    cols[i] = M.quote_name(c)
  end
  return ("CREATE VIEW %s%s AS %s%s"):format(
    M.quote_name(s.name),
    s.of and require("flatql.typedview").header(s)
      or #cols > 0 and (" (" .. table.concat(cols, ", ") .. ")")
      or "",
    s.select_sql,
    s.check_option and (" WITH %s CHECK OPTION"):format(s.check_option:upper()) or ""
  )
end

---Record a trigger from its CREATE TRIGGER statement (its text as SQLite keeps it); returns
---the undo.
---@param schema string
---@param s table the create_trigger statement
---@param created string when (M.now)
---@return fun() undo
function Catalog:add_trigger(schema, s, created)
  local undo = self:snapshot()
  self:drop_comments(schema, "trigger", lower(s.name))
  local r = self.rows
  local row = { schema, s.name, "trigger", NULL, NULL, s.trigger_sql, NULL, NULL, NULL, NULL }
  row[11], row[12], row[13] = created, NULL, NULL
  r.tables[#r.tables + 1] = row
  return undo
end

---A trigger's row of a schema, or nil.
---@param schema string
---@param name string
---@return table?
function Catalog:find_trigger(schema, name)
  local lname = lower(name)
  for _, row in ipairs(self.rows.tables) do
    if row[1] == schema and row[3] == "trigger" and lower(row[2]) == lname then
      return row
    end
  end
  return nil
end

---Remove the triggers keep(row) is false of; returns the undo, or nil when there were none.
---@param keep fun(row: table): boolean
---@return (fun())?
function Catalog:remove_triggers(keep)
  local any = false
  for _, row in ipairs(self.rows.tables) do
    any = any or (row[3] == "trigger" and not keep(row))
  end
  if not any then
    return nil
  end
  local undo = self:snapshot()
  local kept = {}
  for _, row in ipairs(self.rows.tables) do
    if row[3] ~= "trigger" or keep(row) then
      kept[#kept + 1] = row
    else
      self:drop_comments(row[1], "trigger", lower(row[2]))
    end
  end
  refill(self.rows.tables, kept)
  return undo
end

-- Comments (COMMENT ON) -------------------------------------------------------------------

-- Whether a comment's row is of an object: its schema (NULL for a server's, a wrapper's),
-- its table (nil: any), its type and its name (nil: none, a table's own).
local function comment_of(row, schema, ltbl, objtype, lname)
  return row[1] == schema
    and row[3] == objtype
    and (ltbl == nil or (type(row[2]) == "string" and lower(row[2]) == ltbl))
    and (lname == nil and row[4] == NULL or (type(row[4]) == "string" and lower(row[4]) == lname))
end

-- A table's comments and its objects', without a snapshot of their own: those a version
-- without comments left when it dropped a table of that name (0.11.0 and earlier).
function Catalog:drop_table_comments(schema, ltbl)
  local kept = {}
  for _, row in ipairs(self.rows.comments) do
    if not matches(row, schema, ltbl) then
      kept[#kept + 1] = row
    end
  end
  refill(self.rows.comments, kept)
end

-- An object's comments out, without a snapshot of their own (in a change that has one).
function Catalog:drop_comments(schema, objtype, lname, ltbl)
  local kept = {}
  for _, row in ipairs(self.rows.comments) do
    if not comment_of(row, schema, ltbl, objtype, lname) then
      kept[#kept + 1] = row
    end
  end
  refill(self.rows.comments, kept)
end

---An object's comment, or nil. A table's own: name nil; a server's, a wrapper's: schema and
---tbl nil.
---@param schema string?
---@param tbl string?
---@param objtype string
---@param name string?
---@return string?
function Catalog:comment(schema, tbl, objtype, name)
  local s = schema == nil and NULL or schema
  for _, row in ipairs(self.rows.comments) do
    if comment_of(row, s, tbl and lower(tbl), objtype, name and lower(name)) then
      return tostring(row[5])
    end
  end
  return nil
end

---Set an object's comment (text nil: none), as Catalog:comment names it; returns the undo.
---@param schema string?
---@param tbl string?
---@param objtype string
---@param name string?
---@param text string?
---@return fun() undo
function Catalog:set_comment(schema, tbl, objtype, name, text)
  local undo = self:snapshot()
  local s = schema == nil and NULL or schema
  self:drop_comments(s, objtype, name and lower(name), tbl and lower(tbl))
  if text then
    local r = self.rows.comments
    r[#r + 1] = { s, tbl or NULL, objtype, name or NULL, text }
  end
  return undo
end

---A server's or a wrapper's comment renamed with it, or dropped (new nil); returns the
---undo.
---@param objtype string
---@param old string
---@param new string?
---@return fun() undo
function Catalog:move_comment(objtype, old, new)
  local undo = self:snapshot()
  local lold = lower(old)
  local list = self.rows.comments
  for i, row in ipairs(list) do
    if comment_of(row, NULL, nil, objtype, lold) and new then
      list[i] = { row[1], row[2], row[3], new, row[5] }
    end
  end
  if not new then
    self:drop_comments(NULL, objtype, lold)
  end
  return undo
end

---The CREATE TRIGGER statements of a table's triggers (of schema, here inner), in the order
---they were made, as .schema writes them: TEMP's as CREATE TEMP TRIGGER, an attached
---database's with its name (shown). With name nil: the TEMP triggers on tables of other
---databases (a table of that name not TEMP), those whose table is like pattern
---(in any case, as names are).
---@param inner string
---@param name string?
---@param shown string
---@param pattern string?
---@return string[]
function Catalog:trigger_sqls(inner, name, shown, pattern)
  local out = {}
  for _, row in ipairs(self.rows.tables) do
    if row[1] == inner and row[3] == "trigger" then
      local s = require("flatql.parser").parse(tostring(row[6]))[1]
      local fits
      if name then
        fits = lower(s.table) == lower(name)
      else
        local like = require("flatql.pattern").like
        fits = not self:def("temp", s.table)
          and (not pattern or like(lower(pattern), lower(s.table)))
      end
      if fits then
        local sql = tostring(row[6])
        if shown == "temp" then
          sql = sql:gsub("^CREATE TRIGGER ", "CREATE TEMP TRIGGER ")
        elseif shown ~= "main" then
          sql = sql:gsub("^CREATE TRIGGER ", "CREATE TRIGGER " .. M.quote_name(shown) .. ".")
        end
        out[#out + 1] = sql
      end
    end
  end
  return out
end

---A setting's value (flatql.settings), or nil.
---@param name string
---@return string?
function Catalog:setting(name)
  for _, row in ipairs(self.rows.settings) do
    if row[1] == name and row[2] ~= NULL then
      return tostring(row[2])
    end
  end
  return nil
end

---Set a setting (flatql.settings); returns the undo.
---@param name string
---@param value string
---@return fun() undo
function Catalog:set_setting(name, value)
  local undo = self:snapshot()
  for _, row in ipairs(self.rows.settings) do
    if row[1] == name then
      -- Changed in place, so the file keeps the record where it is (storage.sync).
      local old = row[2]
      row[2] = value
      return function()
        row[2] = old
        undo()
      end
    end
  end
  local r = self.rows.settings
  r[#r + 1] = { name, value }
  return undo
end

---Whether a system table row is written to .flatql/ (temp's are the session's only).
function M.persisted(row)
  return row[1] ~= "temp"
end

---Change rows of the tables' system tables (ALTER TABLE): fn(table name, row) returns a
---new row in its place, or nil to keep it (rows are shared with the undo's copy, so they
---are replaced, never changed); returns the undo.
---@param fn fun(t: string, row: table): table?
---@return fun() undo
function Catalog:update(fn)
  local undo = self:snapshot()
  for _, t in ipairs(TABLE_ROWS) do
    local list = self.rows[t]
    for i, row in ipairs(list) do
      local r = fn(t, row)
      if r then
        list[i] = r
      end
    end
  end
  return undo
end

---Add rows to the tables' system tables (ALTER TABLE): { { table name, row }... };
---returns the undo.
---@param rows table[]
---@return fun() undo
function Catalog:insert_rows(rows)
  local undo = self:snapshot()
  for _, x in ipairs(rows) do
    local list = self.rows[x[1]]
    list[#list + 1] = x[2]
  end
  return undo
end

---Change rows of the named system tables: fn(table name, row) returns a new row in its
---place, false to remove it, or nil to keep it; returns the undo.
---@param names string[]
---@param fn fun(t: string, row: table): table|false|nil
---@return fun() undo
function Catalog:edit(names, fn)
  local undo = self:snapshot()
  for _, t in ipairs(names) do
    local kept = {}
    for _, row in ipairs(self.rows[t]) do
      local r = fn(t, row)
      if r ~= false then
        kept[#kept + 1] = r or row
      end
    end
    refill(self.rows[t], kept)
  end
  return undo
end

---Remove rows of the tables' system tables: those keep(table name, row) is false for;
---returns the undo.
---@param keep fun(t: string, row: table): boolean
---@return fun() undo
function Catalog:remove_rows(keep)
  local undo = self:snapshot()
  for _, t in ipairs(TABLE_ROWS) do
    local kept = {}
    for _, row in ipairs(self.rows[t]) do
      if keep(t, row) then
        kept[#kept + 1] = row
      end
    end
    refill(self.rows[t], kept)
  end
  return undo
end

---Remove a table's rows; returns the undo.
---@param schema string
---@param name string
---@return fun() undo
function Catalog:remove_table(schema, name)
  local undo = self:snapshot()
  local lname = lower(name)
  -- The sequences OWNED BY its columns go with it (PostgreSQL's dependency), and their
  -- comments.
  local owned, others = {}, {}
  for _, row in ipairs(self.rows.sequences) do
    if row[1] == schema and type(row[11]) == "string" and lower(row[11]) == lname then
      owned[lower(tostring(row[2]))] = true
    else
      others[#others + 1] = row
    end
  end
  refill(self.rows.sequences, others)
  if next(owned) then
    local left = {}
    for _, row in ipairs(self.rows.comments) do
      if not (row[1] == schema and row[3] == "sequence" and owned[lower(tostring(row[2]))]) then
        left[#left + 1] = row
      end
    end
    refill(self.rows.comments, left)
  end
  for _, t in ipairs(TABLE_ROWS) do
    local kept = {}
    local m = t == "tables" and matches_table or matches
    for _, row in ipairs(self.rows[t]) do
      if not m(row, schema, lname) then
        kept[#kept + 1] = row
      end
    end
    refill(self.rows[t], kept)
  end
  return undo
end

---The databases CREATE DATABASE recorded: { { name, origin, path? } }.
---@return table[]
function Catalog:databases()
  local out = {}
  for _, row in ipairs(self.rows.databases) do
    out[#out + 1] = { name = row[1], origin = row[2], path = row[3] ~= NULL and row[3] or nil }
  end
  return out
end

---Record a database CREATE DATABASE made; returns the undo.
---@param name string
---@param path any its SQL path (sqlpath.kept)
---@param set string? its default character set as written
---@return fun() undo
function Catalog:add_database(name, path, set)
  local undo = self:snapshot()
  local r = self.rows.databases
  r[#r + 1] = { name, "create", path or NULL, set or NULL }
  return undo
end

---Forget a database: its record, and every row of its tables; returns the undo.
---@param name string
---@return fun() undo
function Catalog:remove_database(name)
  local undo = self:snapshot()
  local lname = lower(name)
  local names = { "domains", "domain_constraints", "routines", "assertions", "types" }
  names[6], names[7], names[8] = "collations", "casts", "xmlschemas"
  names[9], names[10] = "character_sets", "translations"
  for _, t in ipairs(TABLE_ROWS) do
    names[#names + 1] = t
  end
  for _, t in ipairs(names) do
    local kept = {}
    for _, row in ipairs(self.rows[t]) do
      if not (type(row[1]) == "string" and lower(row[1]) == lname) then
        kept[#kept + 1] = row
      end
    end
    refill(self.rows[t], kept)
  end
  local kept = {}
  for _, row in ipairs(self.rows.databases) do
    if not (type(row[1]) == "string" and lower(row[1]) == lname) then
      kept[#kept + 1] = row
    end
  end
  refill(self.rows.databases, kept)
  return undo
end

---The extensions CREATE EXTENSION declared, in the order declared: { { name, version } }.
---@return table[]
function Catalog:extensions()
  local out = {}
  for _, row in ipairs(self.rows.extensions) do
    if type(row[1]) == "string" then
      out[#out + 1] = { name = lower(row[1]), version = tostring(row[2]) }
    end
  end
  return out
end

---The version an extension was declared with, or nil.
---@param name string
---@return string?
function Catalog:extension(name)
  for _, e in ipairs(self:extensions()) do
    if e.name == lower(name) then
      return e.version
    end
  end
  return nil
end

---Declare an extension; returns the undo.
---@param name string
---@param version string
---@return fun() undo
function Catalog:add_extension(name, version)
  local undo = self:snapshot()
  local r = self.rows.extensions
  r[#r + 1] = { lower(name), version }
  return undo
end

---Set the version an extension's data is of (an upgrade); returns the undo.
---@param name string
---@param version string
---@return fun() undo
function Catalog:set_extension(name, version)
  local undo = self:snapshot()
  for _, row in ipairs(self.rows.extensions) do
    if type(row[1]) == "string" and lower(row[1]) == lower(name) then
      local old = row[2]
      row[2] = version -- in place: the file keeps the record where it is
      return function()
        row[2] = old
        undo()
      end
    end
  end
  return undo
end

---Forget an extension; returns the undo.
---@param name string
---@return fun() undo
function Catalog:remove_extension(name)
  local undo = self:snapshot()
  local kept = {}
  for _, row in ipairs(self.rows.extensions) do
    if not (type(row[1]) == "string" and lower(row[1]) == lower(name)) then
      kept[#kept + 1] = row
    end
  end
  refill(self.rows.extensions, kept)
  return undo
end

---The rows of a system table that has no rows of a table's (SQL/MED's): the list itself,
---not to be changed but through set_rows.
---@param t string
---@return table[]
function Catalog:rows_of(t)
  return self.rows[t]
end

---Replace the rows of such a system table; returns the undo.
---@param t string
---@param rows table[]
---@return fun() undo
function Catalog:set_rows(t, rows)
  local undo = self:snapshot()
  refill(self.rows[t], rows)
  return undo
end

---The backups recorded: { { id, extname, from, to, created, files, restored } }, by id.
---@return table[]
function Catalog:backups()
  local out = {}
  for _, row in ipairs(self.rows.backups) do
    if type(row[1]) == "number" then
      out[#out + 1] = {
        id = row[1],
        extname = row[2],
        from = row[3],
        to = row[4],
        created = row[5],
        files = row[6],
        restored = row[7] == true,
        row = row,
      }
    end
  end
  table.sort(out, function(a, b)
    return a.id < b.id
  end)
  return out
end

---Record a backup; returns the undo.
---@param b table { id, extname, from, to, created, files }
---@return fun() undo
function Catalog:add_backup(b)
  local undo = self:snapshot()
  local r = self.rows.backups
  r[#r + 1] = { b.id, b.extname, b.from, b.to, b.created, b.files, false }
  return undo
end

---Forget backups (by id); returns the undo.
---@param ids table { [id] = true }
---@return fun() undo
function Catalog:remove_backups(ids)
  local undo = self:snapshot()
  local kept = {}
  for _, row in ipairs(self.rows.backups) do
    if not ids[row[1]] then
      kept[#kept + 1] = row
    end
  end
  refill(self.rows.backups, kept)
  return undo
end

---Mark a backup restored; returns the undo.
---@param id integer
---@return fun() undo
function Catalog:mark_restored(id)
  local undo = self:snapshot()
  for _, row in ipairs(self.rows.backups) do
    if row[1] == id then
      local old = row[7]
      row[7] = true -- in place: the file keeps the record where it is
      return function()
        row[7] = old
        undo()
      end
    end
  end
  return undo
end

---The tables of a schema, as recorded (names as written).
---@param schema string
---@return string[]
function Catalog:tables(schema)
  local out = {}
  for _, row in ipairs(self.rows.tables) do
    if row[1] == schema and row[3] ~= "trigger" then
      out[#out + 1] = row[2]
    end
  end
  return out
end

---A table's definition derived from the rows, or nil when there is no such table:
---{ schema, name, columns = { { name, type, affinity, notnull, default_sql, pk,
---collation, autoincrement } }, by_name, pk = { cid... }?, rowid = cid?, indexes = { {
---name, origin, cols = { cid... }, colls = { name... } } }, checks = { { name?, sql } } }.
---Column indexes (cid) are 1-based here. A view's: { schema, name, view = true, sql,
---columns = {} }.
---@param schema string
---@param name string
---@return table?
function Catalog:def(schema, name)
  local types = self.types
  if types and self.types_generation ~= types.generation() then
    self.defs, self.types_generation = {}, types.generation() -- an extension came or went
  end
  local lname = lower(name)
  local key = schema .. "\0" .. lname
  local d = self.defs[key]
  if d then
    return d
  end
  local trow
  for _, row in ipairs(self.rows.tables) do
    if matches_table(row, schema, lname) then
      trow = row
      break
    end
  end
  if not trow then
    return nil
  end
  if trow[3] == "view" then
    -- Its columns are its query's, known when a statement plans it (planner).
    d = {
      schema = schema,
      name = trow[2],
      view = true,
      sql = tostring(trow[6]),
      columns = {},
      by_name = {},
      indexes = {},
    }
    if type(trow[12]) == "string" then -- a view of a type (typedview.lua)
      d.of_type, d.cat = trow[12], self
      if type(trow[13]) == "string" then
        d.under = trow[13]
        d.above = function()
          return self:def(schema, d.under)
        end
      end
    end
    self.defs[key] = d
    return d
  end
  local checks, fks = {}, {}
  for _, row in ipairs(self.rows.constraints) do
    if matches(row, schema, lname) and row[4] == "c" then
      checks[#checks + 1] = {
        name = row[3] ~= NULL and row[3] or nil,
        sql = tostring(row[5]),
        cid = type(row[6]) == "number" and row[6] + 1 or nil, -- a column's (1-based)
        enforced = row[14] ~= false,
        row = row,
      }
    elseif matches(row, schema, lname) and row[4] == "f" then
      fks[#fks + 1] = M.fkey_of(row)
    end
  end
  local columns, pk = {}, {}
  for _, row in ipairs(self.rows.columns) do
    if matches(row, schema, lname) then
      local cid = row[3] + 1
      columns[cid] = {
        name = row[4],
        type = row[5] ~= NULL and row[5] or nil,
        affinity = T.affinity(row[5] ~= NULL and row[5] or nil),
        notnull = row[6] == true or (tonumber(row[8]) or 0) > 0, -- a primary key is NOT NULL
        declared_notnull = row[6] == true, -- NOT NULL as written (PRAGMA table_info)
        default_sql = row[7] ~= NULL and row[7] or nil,
        pk = tonumber(row[8]) or 0,
        collation = row[9] ~= NULL and row[9] or nil,
        autoincrement = row[10] == true,
        notnull_conflict = row[11] ~= nil and row[11] ~= NULL and lower(tostring(row[11])) or nil,
        type_extension = row[12] ~= nil and row[12] ~= NULL and tostring(row[12]) or nil,
      }
      if row[13] ~= nil and row[13] ~= NULL then
        local stored = row[14] == "stored"
        columns[cid].generated = { sql = tostring(row[13]), stored = stored }
        columns[cid].virtual = not stored or nil -- not in the file (storage)
      end
      if trow[3] == "foreign" then
        columns[cid].fdw_options = require("flatql.med").decode(row[15])
      end
      if row[16] == "always" or row[16] == "by default" then
        columns[cid].identity = row[16]
      end
      local col = columns[cid]
      if col.collation then
        -- collation: the order its name means; coll_name: the name, coll_row: a user's own
        col.coll_name = tostring(col.collation)
        col.collation, col.coll_row = self:order(schema, col.coll_name)
      end
      local dom = self:domain(schema, col.type)
      if dom then
        -- A domain's column (domain.lua): its base type's values, its collation unless
        -- the column has one, its DEFAULT unless the column has one (planner.default_value).
        col.domain, col.affinity = dom, T.affinity(dom.base)
        if not col.collation then
          col.collation, col.coll_name, col.coll_row = dom.collation, dom.coll_name, dom.coll_row
          if dom.coll_row and self:collation_row(schema, dom.coll_name) ~= dom.coll_row then
            col.coll_name = dom.coll_row[1] .. "." .. dom.coll_row[2]
          end
        end
      end
      if not col.collation and T.padded(dom and dom.base or col.type) then
        col.collation = "type:char" -- compared without the spaces that pad it (realm.lua)
      end
      local xt = types and types.resolve(dom and dom.base or col.type)
      if xt then
        col.xtype, col.affinity = xt, xt.affinity
      elseif col.type_extension then
        col.xtype = { missing = col.type_extension } -- its extension is not enabled
      end
      if (tonumber(row[8]) or 0) > 0 then
        pk[row[8]] = cid
      end
    end
  end
  local indexes = {}
  for _, row in ipairs(self.rows.indexes) do
    if matches(row, schema, lname) then
      indexes[#indexes + 1] = {
        name = row[4],
        origin = row[6],
        unique = row[5] == true,
        type = row[8] ~= NULL and lower(tostring(row[8])) or "hash",
        where_sql = row[9] ~= NULL and tostring(row[9]) or nil,
        on_conflict = row[10] ~= nil and row[10] ~= NULL and lower(tostring(row[10])) or nil,
        deferrable = (row[11] == "immediate" or row[11] == "deferred") and row[11] or nil,
        constraint = row[12] ~= nil and row[12] ~= NULL and tostring(row[12]) or nil,
        nulls_not_distinct = row[13] == true or nil,
        entire = row[14] == true or nil,
        period_name = row[15] ~= nil and row[15] ~= NULL and tostring(row[15]) or nil,
        cols = {},
        colls = {},
        coll_names = {}, -- as written
        coll_rows = {},
        desc = {},
        exprs = {},
      }
    end
  end
  for _, ix in ipairs(indexes) do
    for _, row in ipairs(self.rows.index_columns) do
      if matches(row, schema, lname) and row[3] == ix.name then
        local n = row[4] + 1
        ix.cols[n], ix.desc[n], ix.colls[n] = row[5] + 1, row[7] == true, row[8]
        if type(row[8]) == "string" then
          ix.coll_names[n] = row[8]
          ix.colls[n], ix.coll_rows[n] = self:order(schema, row[8])
        end
        if row[9] ~= NULL then
          ix.cols[n], ix.exprs[n] = false, tostring(row[9]) -- an expression
        elseif columns[ix.cols[n]] and columns[ix.cols[n]].collation == "type:char" then
          ix.colls[n] = lower(ix.colls[n]) == "binary" and "type:char" or ix.colls[n]
        end
      end
    end
  end
  -- Its periods by name: { name, from, to (their columns' cids) }; a CHECK of each (period.lua).
  local columns_of, periods = by_name(columns), nil
  local sysperiod
  for _, row in ipairs(self.rows.periods) do
    if matches(row, schema, lname) then
      local from, to = columns_of[lower(tostring(row[4]))], columns_of[lower(tostring(row[5]))]
      if from and to and lower(tostring(row[3])) == "system_time" then
        -- The system's (sysversion.lua); versioned, the table has the hidden column.
        local mark = columns_of[sysversion.MARK]
        sysperiod = { name = "SYSTEM_TIME", from = from, to = to, mark = mark, row = row }
        sysperiod.system = true
        columns[from].system, columns[to].system = "start", "end"
        if mark then
          columns[mark].hidden = true
        end
        periods = periods or {}
        periods.system_time = sysperiod
      elseif from and to then
        local period = { name = tostring(row[3]), from = from, to = to, row = row }
        periods = periods or {}
        periods[lower(period.name)] = period
        checks[#checks + 1] = {
          sql = M.quote_name(columns[from].name) .. " < " .. M.quote_name(columns[to].name),
          enforced = true,
          period = period,
        }
      end
    end
  end
  for _, ix in ipairs(indexes) do
    if ix.period_name then -- not one row a key: no key to those that ask for one
      ix.period, ix.unique = periods and periods[lower(ix.period_name)], false
    end
  end
  local options = {}
  if trow[5] ~= NULL then
    local tree = require("flatql.jsonvalue").parse(tostring(trow[5])) or { t = "z" }
    for _, k in ipairs(tree.t == "o" and tree.keys or {}) do
      local v = tree.map[k]
      options[k] = v.t == "s" and v.v or require("flatql.jsonvalue").encode(v)
    end
  end
  d = {
    schema = schema,
    name = trow[2],
    format = trow[4] ~= NULL and trow[4] or nil,
    format_options = options,
    columns = columns,
    by_name = columns_of,
    periods = periods,
    sysperiod = sysperiod,
    pk = #pk > 0 and pk or nil,
    indexes = indexes,
    checks = checks,
    fkeys = fks[1] and fks or nil,
    without_rowid = trow[7] == true or nil,
  }
  if type(trow[12]) == "string" then -- a typed table (typedtable.lua)
    local dom = self:domain(schema, trow[12])
    d.of_type, d.of_attributes = trow[12], dom and dom.attributes or {}
    d.abstract = dom ~= nil and dom.instantiable == false or nil
    if type(trow[13]) == "string" then
      d.under = trow[13]
      d.above = function()
        return self:def(schema, d.under)
      end
    end
    if columns[1] and require("flatql.reference").self_column(d) then
      columns[1].self_ref = true
    end
  end
  if trow[3] == "matview" then
    -- A materialized view (matview.lua): a table its query fills.
    d.matview = { sql = tostring(trow[6]), populated = trow[10] == true }
  end
  if trow[3] == "foreign" then
    -- A foreign table (SQL/MED): its rows are its wrapper's, scanned at each statement.
    d.foreign = { server = tostring(trow[8]), options = require("flatql.med").decode(trow[9]) }
  end
  for _, c in ipairs(columns) do
    if c.generated then
      d.has_generated = true
      d.has_virtual = d.has_virtual or c.virtual
    end
  end
  -- INTEGER PRIMARY KEY (exactly that type, ascending): NULL takes the next integer, as
  -- SQLite's rowid alias. WITHOUT ROWID: no rowid, the key's columns NOT NULL as declared
  -- (build.c convertToWithoutRowidTable).
  if d.without_rowid then
    for _, cid in ipairs(pk) do
      columns[cid].declared_notnull = true
    end
  elseif #pk == 1 then
    local c = columns[pk[1]]
    local pkix = indexes[1]
    local plain = not (pkix and (pkix.desc[1] or pkix.period_name))
    if (c.type or ""):upper() == "INTEGER" and plain then
      d.rowid = pk[1]
      d.autoincrement = c.autoincrement
    end
  end
  self.defs[key] = d
  return d
end

-- CREATE TABLE text ---------------------------------------------------------------------

---A name as SQL can read it back: as it is, or in double quotes (a keyword, or not a plain
---identifier).
---@param name string
---@return string
function M.quote_name(name)
  if name:find("^[%a_][%w_]*$") and not require("flatql.lexer").KEYWORDS[name:upper()] then
    return name
  end
  return '"' .. name:gsub('"', '""') .. '"'
end
local quote_name = M.quote_name

local function quote_text(s)
  return "'" .. tostring(s):gsub("'", "''") .. "'"
end

-- SQL/MED's OPTIONS (name 'value', ...) as written.
local function options_sql(list)
  local out = {}
  for i, o in ipairs(list) do
    -- An option's name unquoted is folded to lower case: other names are quoted.
    local n = o[1]:find("^[a-z_][a-z0-9_]*$") and quote_name(o[1])
      or ('"' .. o[1]:gsub('"', '""') .. '"')
    out[i] = n .. " " .. quote_text(o[2])
  end
  return "OPTIONS (" .. table.concat(out, ", ") .. ")"
end

-- A collation's name as COLLATE takes it: with its database's before it, perhaps.
local function quote_collation(name)
  local at, bare = M.type_parts(name)
  if at and bare then
    return quote_name(at) .. "." .. quote_name(bare)
  end
  return quote_name(name)
end

-- An index's columns as written: name [COLLATE c] [DESC], ... (COLLATE when not the
-- column's).
local function key_terms(def, ix)
  local cols = {}
  for n, cid in ipairs(ix.cols) do
    local t
    if not cid then
      t = ix.exprs[n] -- with its COLLATE, as written
    else
      local col = def.columns[cid]
      t = quote_name(col.name)
      local coll = ix.colls[n]
      -- A data type's own ordering (type:semver) is the column's: not written.
      local own = ix.coll_rows and ix.coll_rows[n] -- (a user's own of the same order is another)
      local other = coll and lower(coll) ~= lower(col.collation or "binary") or own ~= col.coll_row
      if coll and other and not coll:find("^type:") then
        t = t .. " COLLATE " .. quote_collation(ix.coll_names[n] or ix.colls[n])
      end
    end
    if ix.desc[n] then
      t = t .. " DESC"
    end
    cols[n] = t
  end
  return table.concat(cols, ", ")
end

---The CREATE INDEX statements of a table's indexes that CREATE INDEX made, in the order
---they were made.
---@param def table a definition from Catalog:def
---@return string[]
function M.index_sqls(def)
  local out = {}
  for _, ix in ipairs(def.indexes or {}) do
    if ix.origin == "c" then
      local schema = def.schema
          and def.schema ~= "main"
          and def.schema ~= "temp"
          and (quote_name(def.schema) .. ".")
        or ""
      out[#out + 1] = ("CREATE %sINDEX %s%s ON %s%s (%s)%s%s"):format(
        ix.unique and "UNIQUE " or "",
        schema,
        quote_name(ix.name),
        quote_name(def.name),
        ix.type ~= "ordered" and (" USING " .. ix.type) or "",
        key_terms(def, ix),
        ix.nulls_not_distinct and " NULLS NOT DISTINCT" or "",
        ix.where_sql and (" WHERE " .. ix.where_sql) or ""
      )
    end
  end
  return out
end

---A FOREIGN KEY of a constraints row: { name, names (its columns'), table, ref_columns
---(names, nil: the parent's PRIMARY KEY), on_delete, on_update, deferred, match, enforced,
---row }.
---@param row table
---@return table
function M.fkey_of(row)
  local function text(v)
    return v ~= nil and v ~= NULL and tostring(v) or nil
  end
  return {
    name = text(row[3]),
    cid = type(row[6]) == "number" and row[6] + 1 or nil, -- a column's (1-based)
    names = M.names_of(row[7]) or {},
    table = text(row[8]) or "",
    ref_columns = M.names_of(row[9]),
    on_delete = text(row[10]),
    on_update = text(row[11]),
    deferred = row[12] == true,
    deferrable = row[12] == true or row[12] == false,
    match = (row[13] == "full" or row[13] == "partial") and row[13] or nil,
    enforced = row[14] ~= false,
    period = text(row[15]),
    ref_period = text(row[16]),
    row = row,
  }
end

---The columns of a table an expression's text names, in the table's order: cids.
---@param def table
---@param sql string
---@return integer[]
local function columns_named(def, sql)
  local ok, list = pcall(require("flatql.parser").parse, "SELECT " .. sql)
  local found, out = {}, {}
  local function walk(node)
    if (node.kind == "column" or node.kind == "period_name") and type(node.name) == "string" then
      local cid = def.by_name[lower(node.name)]
      local per = not cid and def.periods and def.periods[lower(node.name)]
      found[cid or 0] = true
      if per then
        found[per.from], found[per.to] = true, true
      end
    end
    for _, v in pairs(node) do
      if type(v) == "table" and getmetatable(v) == nil then
        walk(v)
      end
    end
  end
  if ok and list[1] and list[1].columns then
    walk(list[1].columns)
  end
  for cid = 1, #def.columns do
    if found[cid] then
      out[#out + 1] = cid
    end
  end
  return out
end

M.columns_named = columns_named

-- The name PostgreSQL makes for a constraint of a table's columns: none of taken.
local function made_name(def, cids, suffix, taken)
  local parts = { def.name }
  for _, cid in ipairs(suffix == "pkey" and {} or cids) do
    if suffix == "check" and #cids > 1 then
      break -- of several columns: the table's
    end
    parts[#parts + 1] = def.columns[cid].name
  end
  parts[#parts + 1] = suffix
  local base = table.concat(parts, "_")
  local name, n = base, 0
  while taken[lower(name)] do
    n = n + 1
    name = base .. n
  end
  return name
end

---The name a constraint added to a table without one would have (constraints_of).
---@param def table
---@param cids integer[] its columns
---@param suffix string "check", "not_null"...
---@return string
function M.made_name(def, cids, suffix)
  local taken = {}
  for _, c in ipairs(M.constraints_of(def)) do
    taken[lower(c.name)] = true
  end
  return made_name(def, cids, suffix, taken)
end

---A table's constraints, each with a name: its CONSTRAINT name, else one made as
---PostgreSQL makes it (ChooseConstraintName, ChooseIndexName: t_pkey, t_b_key, t_c_check,
---t_x_fkey, t_b_not_null, with a number when the table has the name), computed from the
---definition, never stored. In order: NOT NULLs, PRIMARY KEY and UNIQUE, CHECKs, FOREIGN
---KEYs. Kept with the definition.
---@param def table a table's definition
---@return table[] { name, kind = "n" | "p" | "u" | "c" | "f", made? (no name written),
---cids (its columns), index? (of def.indexes), check?, fk? }
function M.constraints_of(def)
  if def.constraint_list then
    return def.constraint_list
  end
  local out, taken = {}, {}
  for _, ix in ipairs(def.indexes) do
    taken[lower(ix.constraint or ix.name)] = true
  end
  for _, list in ipairs({ def.checks or {}, def.fkeys or {} }) do
    for _, c in ipairs(list) do
      if c.name then
        taken[lower(c.name)] = true
      end
    end
  end
  local function add(c, written, suffix)
    if written then
      c.name = written
    else
      local entire = c.index and c.index.entire -- t_value_key, whatever columns come
      c.name = made_name(def, entire and {} or c.cids, entire and "value_key" or suffix, taken)
      c.made = true
      taken[lower(c.name)] = true
    end
    out[#out + 1] = c
  end
  for cid, col in ipairs(def.columns) do
    if col.notnull then
      add({ kind = "n", cids = { cid } }, nil, "not_null")
    end
  end
  for _, ix in ipairs(def.indexes) do
    if ix.origin == "pk" then
      add({ kind = "p", cids = ix.cols, index = ix }, ix.constraint, "pkey")
    elseif ix.origin == "u" then
      add({ kind = "u", cids = ix.cols, index = ix }, ix.constraint, "key")
    end
  end
  for _, ck in ipairs(def.checks or {}) do
    add({ kind = "c", cids = columns_named(def, ck.sql), check = ck }, ck.name, "check")
  end
  for _, fk in ipairs(def.fkeys or {}) do
    local cids = {}
    for _, n in ipairs(fk.names) do
      cids[#cids + 1] = def.by_name[lower(n)]
    end
    add({ kind = "f", cids = cids, fk = fk }, fk.name, "fkey")
  end
  def.constraint_list = out
  return out
end

---A table's constraint by the name made for it (constraints_of), or nil.
---@param def table
---@param name string
---@return table?
function M.made_constraint(def, name)
  local ln = lower(name)
  for _, c in ipairs(M.constraints_of(def)) do
    if c.made and lower(c.name) == ln then
      return c
    end
  end
  return nil
end

-- A FOREIGN KEY's clause, from REFERENCES on (its CREATE TABLE text).
local function fkey_sql(fk)
  local t = { "REFERENCES " .. quote_name(fk.table) }
  if fk.ref_columns then
    local q = {}
    for i, n in ipairs(fk.ref_columns) do
      q[i] = quote_name(n)
    end
    q[#q + 1] = fk.ref_period and "PERIOD " .. quote_name(fk.ref_period)
    t[1] = t[1] .. " (" .. table.concat(q, ", ") .. ")"
  end
  if fk.match then
    t[#t + 1] = "MATCH " .. fk.match:upper()
  end
  if fk.on_delete then
    t[#t + 1] = "ON DELETE " .. fk.on_delete:upper()
  end
  if fk.on_update then
    t[#t + 1] = "ON UPDATE " .. fk.on_update:upper()
  end
  if fk.deferred then
    t[#t + 1] = "DEFERRABLE INITIALLY DEFERRED"
  elseif fk.deferrable then
    t[#t + 1] = "DEFERRABLE"
  end
  if not fk.enforced then
    t[#t + 1] = "NOT ENFORCED"
  end
  return table.concat(t, " ")
end

-- A table's USING and WITH (...), as CREATE TABLE gives them.
local function storage_sql(def)
  local sql = ""
  if def.format then
    sql = sql .. " USING " .. def.format
  end
  local keys = {}
  for k in pairs(def.format_options or {}) do
    keys[#keys + 1] = k
  end
  table.sort(keys)
  if #keys > 0 then
    local opts = {}
    for i, k in ipairs(keys) do
      opts[i] = quote_name(k) .. " = " .. quote_text(def.format_options[k])
    end
    sql = sql .. " WITH (" .. table.concat(opts, ", ") .. ")"
  end
  return sql
end

-- A definition's columns but the hidden one (sysversion.lua), as ipairs gives them.
local function columns_shown(def)
  local cid = 0
  return function()
    repeat
      cid = cid + 1
    until not (def.columns[cid] and def.columns[cid].hidden)
    if def.columns[cid] then
      return cid, def.columns[cid]
    end
  end
end

-- A type's name as written, with its database's or not, quoted where it needs to be.
local function type_sql(typename)
  local at, name = M.type_parts(typename)
  return (at and quote_name(at) .. "." or "") .. quote_name(name or typename)
end
M.type_sql = type_sql

---The CREATE TABLE statement of a definition (the catalog keeps rows, not the text: it is
---made from them, as .schema shows it). Single-column keys are written on their column.
---@param def table a definition from Catalog:def
---@return string
function M.create_sql(def)
  if def.matview then
    -- Its text as recorded (CREATE MATERIALIZED VIEW name (columns) AS ...), with its
    -- database's name, USING and WITH; WITH NO DATA while it has no rows.
    local s = require("flatql.parser").parse(def.matview.sql)[1]
    local cols = {}
    for i, c in ipairs(s.columns) do
      cols[i] = quote_name(c)
    end
    local schema = def.schema and def.schema ~= "main" and (quote_name(def.schema) .. ".") or ""
    return ("CREATE MATERIALIZED VIEW %s%s (%s)%s AS %s%s"):format(
      schema,
      quote_name(def.name),
      table.concat(cols, ", "),
      storage_sql(def),
      s.select_sql,
      def.matview.populated and "" or " WITH NO DATA"
    )
  end
  if def.view then
    -- The text as recorded (CREATE VIEW name AS ...), with TEMP or the database.
    if def.schema == "temp" then
      return (def.sql:gsub("^CREATE VIEW ", "CREATE TEMP VIEW "))
    elseif def.schema and def.schema ~= "main" then
      return (def.sql:gsub("^CREATE VIEW ", "CREATE VIEW " .. quote_name(def.schema) .. "."))
    end
    return def.sql
  end
  local parts = {}
  local inline, tables = {}, {}
  local tabled = {} -- the columns of a PRIMARY KEY written after them
  for _, ix in ipairs(def.indexes or {}) do
    local one = #ix.cols == 1
    local c = one and def.columns[ix.cols[1]]
    local coll = one and ix.colls[1]
    local same_coll = c
      and lower(coll or "binary") == lower(c.collation or "binary")
      and (ix.coll_rows and ix.coll_rows[1]) == c.coll_row
    -- CREATE INDEX's indexes are statements of their own (index_sqls).
    local onconf = ix.on_conflict and (" ON CONFLICT " .. ix.on_conflict:upper()) or ""
    if ix.deferrable then
      onconf = onconf .. " DEFERRABLE INITIALLY " .. ix.deferrable:upper()
    end
    -- A named one is the table's: on a column its name would be the next constraints' too
    -- (column_def); but AUTOINCREMENT is only a column's.
    local cname = ix.constraint and ("CONSTRAINT " .. quote_name(ix.constraint) .. " ") or ""
    local named = ix.constraint and not (c and ix.origin == "pk" and c.autoincrement)
    if ix.origin ~= "c" and c and c.self_ref then
      inline[ix.cols[1]] = false -- (REF IS says it)
    elseif
      ix.origin ~= "c"
      and one
      and same_coll
      and not named
      and not ix.nulls_not_distinct
      and not ix.entire
      and not ix.period_name
      and not inline[ix.cols[1]]
    then
      inline[ix.cols[1]] =
        { pk = ix.origin == "pk", desc = ix.desc[1], onconf = onconf, cname = cname }
    elseif ix.origin ~= "c" then
      if ix.origin == "pk" and one then
        tabled[ix.cols[1]] = true
      end
      tables[#tables + 1] = cname
        .. (ix.origin == "pk" and "PRIMARY KEY (" or "UNIQUE ")
        .. (ix.nulls_not_distinct and "NULLS NOT DISTINCT " or "")
        .. (ix.origin == "pk" and "" or "(")
        .. (ix.entire and not def.by_name.value and "VALUE" or key_terms(def, ix))
        .. (ix.period_name and ", " .. quote_name(ix.period_name) .. " WITHOUT OVERLAPS" or "")
        .. ")"
        .. onconf
    end
  end
  local ref = def.of_type and require("flatql.reference").self_column(def)
  local above = def.under and def.above() or nil
  if ref and not def.under then
    parts[1] = "REF IS " .. quote_name(ref.name) .. " " .. ref.generation
  end
  for cid, c in columns_shown(def) do
    local t = { quote_name(c.name) }
    local of = def.of_type and { name = c.name } -- (its type's attribute: only what differs)
    for _, a in ipairs(of and def.of_attributes or {}) do
      of = lower(a.name) == lower(c.name) and a or of
    end
    local up = above and above.columns[above.by_name[lower(c.name)] or 0]
    if up then -- (a column of the supertable's, whose default it had when it was made)
      of = { name = c.name, type = up.type, default = up.default_sql, collate = up.coll_name }
    end
    if of then
      t[#t + 1] = "WITH OPTIONS"
      local scope = c.type and c.type ~= of.type and T.ref_type(c.type)
      scope = scope and scope.scope
      if scope then
        t[#t + 1] = "SCOPE "
          .. (scope[1] and quote_name(scope[1]) .. "." or "")
          .. quote_name(scope[2])
      end
    elseif c.type then
      t[#t + 1] = c.type
    end
    local k = inline[cid]
    if k and k.pk then
      t[#t + 1] = k.cname .. "PRIMARY KEY" .. (k.desc and " DESC" or "") .. k.onconf
      if c.autoincrement then
        t[#t + 1] = "AUTOINCREMENT"
      end
    end
    if
      c.notnull
      and not (k and k.pk and not c.notnull_conflict)
      and not (tabled[cid] and not c.declared_notnull)
      and not c.system
    then
      t[#t + 1] = "NOT NULL"
        .. (c.notnull_conflict and (" ON CONFLICT " .. c.notnull_conflict:upper()) or "")
    end
    if k and not k.pk then
      t[#t + 1] = "UNIQUE" .. k.onconf
    end
    if c.default_sql and not (of and of.default == c.default_sql) then
      t[#t + 1] = "DEFAULT " .. c.default_sql
    elseif of and of.default and not c.default_sql then
      t[#t + 1] = "DEFAULT NULL"
    end
    if
      c.collation
      and c.collation ~= "type:char"
      and not (of and lower(of.collate or "") == lower(c.coll_name or c.collation))
    then
      t[#t + 1] = "COLLATE " .. quote_collation(c.coll_name or c.collation)
    end
    if c.generated then
      t[#t + 1] = "AS (" .. c.generated.sql .. ")" .. (c.generated.stored and " STORED" or "")
    end
    if c.identity then
      t[#t + 1] = "GENERATED " .. c.identity:upper() .. " AS IDENTITY"
    elseif c.system then
      t[#t + 1] = "GENERATED ALWAYS AS ROW " .. c.system:upper()
    end
    if def.foreign and #c.fdw_options > 0 then
      table.insert(t, c.type and 3 or 2, options_sql(c.fdw_options))
    end
    for _, ck in ipairs(def.checks or {}) do
      if ck.cid == cid then
        t[#t + 1] = (ck.name and ("CONSTRAINT " .. quote_name(ck.name) .. " ") or "")
          .. "CHECK ("
          .. ck.sql
          .. (ck.enforced and ")" or ") NOT ENFORCED")
      end
    end
    for _, fk in ipairs(def.fkeys or {}) do
      if fk.cid == cid then
        t[#t + 1] = (fk.name and ("CONSTRAINT " .. quote_name(fk.name) .. " ") or "")
          .. fkey_sql(fk)
      end
    end
    if not c.self_ref and (not of or #t > 2) then
      parts[#parts + 1] = table.concat(t, " ")
    end
  end
  local periods = { def.sysperiod }
  for _, c in ipairs(def.checks or {}) do
    periods[#periods + 1] = c.period
  end
  for _, per in ipairs(periods) do
    parts[#parts + 1] = ("PERIOD FOR %s (%s, %s)"):format(
      quote_name(per.name),
      quote_name(def.columns[per.from].name),
      quote_name(def.columns[per.to].name)
    )
  end
  for _, t in ipairs(tables) do
    parts[#parts + 1] = t
  end
  for _, c in ipairs(def.checks or {}) do
    if not c.cid and not c.period then -- a column's is on its column
      parts[#parts + 1] = (c.name and ("CONSTRAINT " .. quote_name(c.name) .. " ") or "")
        .. "CHECK ("
        .. c.sql
        .. (c.enforced and ")" or ") NOT ENFORCED")
    end
  end
  for _, fk in ipairs(def.fkeys or {}) do
    if not fk.cid then -- a column's is on its column
      local q = {}
      for i, n in ipairs(fk.names) do
        q[i] = quote_name(n)
      end
      q[#q + 1] = fk.period and "PERIOD " .. quote_name(fk.period)
      parts[#parts + 1] = (fk.name and ("CONSTRAINT " .. quote_name(fk.name) .. " ") or "")
        .. "FOREIGN KEY ("
        .. table.concat(q, ", ")
        .. ") "
        .. fkey_sql(fk)
    end
  end
  local temp = def.schema == "temp"
  local sql = ("CREATE %sTABLE %s%s%s%s"):format(
    def.foreign and "FOREIGN " or temp and "TEMP " or "",
    def.schema and def.schema ~= "main" and not temp and (quote_name(def.schema) .. ".") or "",
    quote_name(def.name),
    def.of_type
        and " OF " .. type_sql(def.of_type) .. (def.under and " UNDER " .. quote_name(def.under) or "")
      or "",
    parts[1] and " (" .. table.concat(parts, ", ") .. ")" or ""
  )
  if def.without_rowid then
    sql = sql .. " WITHOUT ROWID"
  end
  if def.sysperiod and def.sysperiod.mark then
    sql = sql .. (def.without_rowid and "," or "") .. " WITH SYSTEM VERSIONING"
  end
  if def.foreign then
    sql = sql .. " SERVER " .. quote_name(def.foreign.server)
    if #def.foreign.options > 0 then
      sql = sql .. " " .. options_sql(def.foreign.options)
    end
  end
  return sql .. storage_sql(def)
end

return M
