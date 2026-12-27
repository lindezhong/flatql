-- INFORMATION_SCHEMA (ISO/IEC 9075-11): read-only views of the session's databases, made
-- from their definitions when queried, never stored. Their columns, in order, are
-- PostgreSQL's (information_schema.sql), the standard's where PostgreSQL has no such view or
-- column; what flatql has not is NULL, as there.
--   the catalog is flatql (CURRENT_CATALOG), a schema a database (CURRENT_SCHEMA), the
--   owner the one user (CURRENT_USER)
-- Tables inferred from files are there too (reading those files, as flatql.table_list).
-- A directory or database of the name information_schema hides the views
-- (Dbs:is_system).
local M = {}

local T = require("flatql.types")
local catalog = require("flatql.catalog")
local collations = require("flatql.collation")
local meta = require("flatql.meta")
local sqlpath = require("flatql.sqlpath")

local NULL = T.NULL
local lower = catalog.lower
local floor = math.floor

M.NAME = "information_schema"
local OWNER = "flatql" -- the catalog and the user (planner.lua SESSION_VALUES)

-- The views: their columns, those of cardinal numbers with a # before them, of times
-- with a @ (the others are identifiers, character data, YES or NO).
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
    generation_expression is_system_time_period_start is_system_time_period_end
    system_time_period_timestamp_generation is_updatable declared_data_type
    #declared_numeric_precision #declared_numeric_scale]],
  views = [[table_catalog table_schema table_name view_definition check_option
    is_updatable is_insertable_into is_trigger_updatable is_trigger_deletable
    is_trigger_insertable_into]],
  table_constraints = [[constraint_catalog constraint_schema constraint_name table_catalog
    table_schema table_name constraint_type is_deferrable initially_deferred enforced
    nulls_distinct]],
  key_column_usage = [[constraint_catalog constraint_schema constraint_name table_catalog
    table_schema table_name column_name #ordinal_position #position_in_unique_constraint]],
  referential_constraints = [[constraint_catalog constraint_schema constraint_name
    unique_constraint_catalog unique_constraint_schema unique_constraint_name match_option
    update_rule delete_rule]],
  check_constraints = "constraint_catalog constraint_schema constraint_name check_clause",
  constraint_table_usage = [[table_catalog table_schema table_name constraint_catalog
    constraint_schema constraint_name]],
  constraint_column_usage = [[table_catalog table_schema table_name column_name
    constraint_catalog constraint_schema constraint_name]],
  constraint_period_usage = [[table_catalog table_schema table_name period_name
    constraint_catalog constraint_schema constraint_name]],
  key_period_usage = [[constraint_catalog constraint_schema constraint_name table_catalog
    table_schema table_name period_name]],
  periods = [[table_catalog table_schema table_name period_name start_column_name
    end_column_name]],
  assertions = [[constraint_catalog constraint_schema constraint_name is_deferrable
    initially_deferred]],
  character_sets = [[character_set_catalog character_set_schema character_set_name
    character_repertoire form_of_use default_collate_catalog default_collate_schema
    default_collate_name]],
  collations = "collation_catalog collation_schema collation_name pad_attribute",
  translations = [[translation_catalog translation_schema translation_name
    source_character_set_catalog source_character_set_schema source_character_set_name
    target_character_set_catalog target_character_set_schema target_character_set_name
    translation_source_catalog translation_source_schema translation_source_name]],
  xml_schemas = [[xml_schema_target_namespace xml_schema_location xml_schema_catalog
    xml_schema_schema xml_schema_name xml_schema_is_deterministic xml_schema_is_permanent]],
  xml_schema_namespaces = [[xml_schema_target_namespace xml_schema_location xml_schema_catalog
    xml_schema_schema xml_schema_name xml_schema_namespace
    xml_schema_namespace_is_deterministic]],
  xml_schema_elements = [[xml_schema_target_namespace xml_schema_location xml_schema_catalog
    xml_schema_schema xml_schema_name xml_schema_namespace xml_schema_element
    xml_schema_element_is_deterministic]],
  collation_character_set_applicability = [[collation_catalog collation_schema collation_name
    character_set_catalog character_set_schema character_set_name]],
  domains = [[domain_catalog domain_schema domain_name data_type #character_maximum_length
    #character_octet_length character_set_catalog character_set_schema character_set_name
    collation_catalog collation_schema collation_name #numeric_precision
    #numeric_precision_radix #numeric_scale #datetime_precision interval_type
    #interval_precision domain_default udt_catalog udt_schema udt_name scope_catalog
    scope_schema scope_name #maximum_cardinality dtd_identifier declared_data_type
    #declared_numeric_precision #declared_numeric_scale]],
  domain_constraints = [[constraint_catalog constraint_schema constraint_name
    domain_catalog domain_schema domain_name is_deferrable initially_deferred]],
  column_domain_usage = [[domain_catalog domain_schema domain_name table_catalog
    table_schema table_name column_name]],
  routines = [[specific_catalog specific_schema specific_name routine_catalog
    routine_schema routine_name routine_type module_catalog module_schema module_name
    udt_catalog udt_schema udt_name data_type #character_maximum_length
    #character_octet_length character_set_catalog character_set_schema
    character_set_name collation_catalog collation_schema collation_name
    #numeric_precision #numeric_precision_radix #numeric_scale #datetime_precision
    interval_type #interval_precision type_udt_catalog type_udt_schema type_udt_name
    scope_catalog scope_schema scope_name #maximum_cardinality dtd_identifier
    routine_body routine_definition external_name external_language parameter_style
    is_deterministic sql_data_access is_null_call sql_path schema_level_routine
    #max_dynamic_result_sets is_user_defined_cast is_implicitly_invocable security_type
    to_sql_specific_catalog to_sql_specific_schema to_sql_specific_name as_locator
    @created @last_altered new_savepoint_level is_udt_dependent
    result_cast_from_data_type result_cast_as_locator #result_cast_char_max_length
    #result_cast_char_octet_length result_cast_char_set_catalog
    result_cast_char_set_schema result_cast_char_set_name result_cast_collation_catalog
    result_cast_collation_schema result_cast_collation_name
    #result_cast_numeric_precision #result_cast_numeric_precision_radix
    #result_cast_numeric_scale #result_cast_datetime_precision result_cast_interval_type
    #result_cast_interval_precision result_cast_type_udt_catalog
    result_cast_type_udt_schema result_cast_type_udt_name result_cast_scope_catalog
    result_cast_scope_schema result_cast_scope_name #result_cast_maximum_cardinality
    result_cast_dtd_identifier declared_data_type
    #declared_numeric_precision #declared_numeric_scale
    result_cast_from_declared_data_type #result_cast_declared_numeric_precision
    #result_cast_declared_numeric_scale]],
  parameters = [[specific_catalog specific_schema specific_name #ordinal_position
    parameter_mode is_result as_locator parameter_name data_type
    #character_maximum_length #character_octet_length character_set_catalog
    character_set_schema character_set_name collation_catalog collation_schema
    collation_name #numeric_precision #numeric_precision_radix #numeric_scale
    #datetime_precision interval_type #interval_precision udt_catalog udt_schema
    udt_name scope_catalog scope_schema scope_name #maximum_cardinality dtd_identifier
    parameter_default declared_data_type
    #declared_numeric_precision #declared_numeric_scale]],
  sequences = [[sequence_catalog sequence_schema sequence_name data_type
    #numeric_precision #numeric_precision_radix #numeric_scale start_value minimum_value
    maximum_value increment cycle_option declared_data_type
    #declared_numeric_precision #declared_numeric_scale]],
  triggers = [[trigger_catalog trigger_schema trigger_name event_manipulation
    event_object_catalog event_object_schema event_object_table #action_order
    action_condition action_statement action_orientation action_timing
    action_reference_old_table action_reference_new_table action_reference_old_row
    action_reference_new_row @created]],
  element_types = [[object_catalog object_schema object_name object_type
    collection_type_identifier data_type #character_maximum_length #character_octet_length
    character_set_catalog character_set_schema character_set_name collation_catalog
    collation_schema collation_name #numeric_precision #numeric_precision_radix
    #numeric_scale #datetime_precision interval_type #interval_precision
    udt_catalog udt_schema udt_name scope_catalog scope_schema scope_name
    #maximum_cardinality dtd_identifier declared_data_type
    #declared_numeric_precision #declared_numeric_scale]],
  fields = [[object_catalog object_schema object_name object_type row_identifier
    field_name #ordinal_position data_type #character_maximum_length #character_octet_length
    character_set_catalog character_set_schema character_set_name collation_catalog
    collation_schema collation_name #numeric_precision #numeric_precision_radix
    #numeric_scale #datetime_precision interval_type #interval_precision
    udt_catalog udt_schema udt_name scope_catalog scope_schema scope_name
    #maximum_cardinality dtd_identifier declared_data_type
    #declared_numeric_precision #declared_numeric_scale]],
  attributes = [[udt_catalog udt_schema udt_name attribute_name #ordinal_position
    attribute_default is_nullable data_type #character_maximum_length #character_octet_length
    character_set_catalog character_set_schema character_set_name collation_catalog
    collation_schema collation_name #numeric_precision #numeric_precision_radix
    #numeric_scale #datetime_precision interval_type #interval_precision
    attribute_udt_catalog attribute_udt_schema attribute_udt_name scope_catalog scope_schema
    scope_name #maximum_cardinality dtd_identifier is_derived_reference_attribute
    declared_data_type
    #declared_numeric_precision #declared_numeric_scale]],
  method_specifications = [[specific_catalog specific_schema specific_name udt_catalog
    udt_schema udt_name method_name is_static is_overriding is_constructor data_type
    #character_maximum_length #character_octet_length
    character_set_catalog character_set_schema character_set_name collation_catalog
    collation_schema collation_name #numeric_precision #numeric_precision_radix
    #numeric_scale #datetime_precision interval_type #interval_precision
    return_udt_catalog return_udt_schema return_udt_name scope_catalog scope_schema
    scope_name #maximum_cardinality dtd_identifier method_language parameter_style
    is_deterministic sql_data_access is_null_call to_sql_specific_catalog
    to_sql_specific_schema to_sql_specific_name @created result_cast_from_data_type
    result_cast_as_locator #result_cast_char_max_length #result_cast_char_octet_length
    result_cast_char_set_catalog result_cast_char_set_schema result_cast_char_set_name
    result_cast_collation_catalog result_cast_collation_schema result_cast_collation_name
    #result_cast_numeric_precision #result_cast_numeric_radix #result_cast_numeric_scale
    #result_cast_datetime_precision result_cast_interval_type
    #result_cast_interval_precision result_cast_type_udt_catalog
    result_cast_type_udt_schema result_cast_type_udt_name result_cast_scope_catalog
    result_cast_scope_schema result_cast_scope_name #result_cast_max_cardinality
    result_cast_dtd_identifier declared_data_type
    #declared_numeric_precision #declared_numeric_scale]],
  method_specification_parameters = [[specific_catalog specific_schema specific_name
    #ordinal_position parameter_mode is_result as_locator parameter_name
    from_sql_specific_catalog from_sql_specific_schema from_sql_specific_name data_type
    #character_maximum_length #character_octet_length
    character_set_catalog character_set_schema character_set_name collation_catalog
    collation_schema collation_name #numeric_precision #numeric_precision_radix
    #numeric_scale #datetime_precision interval_type #interval_precision
    parameter_udt_catalog parameter_udt_schema parameter_udt_name scope_catalog
    scope_schema scope_name #maximum_cardinality dtd_identifier declared_data_type
    #declared_numeric_precision #declared_numeric_scale]],
  referenced_types = [[object_catalog object_schema object_name object_type
    reference_type_identifier data_type #character_maximum_length #character_octet_length
    character_set_catalog character_set_schema character_set_name collation_catalog
    collation_schema collation_name #numeric_precision #numeric_precision_radix
    #numeric_scale #datetime_precision interval_type #interval_precision
    udt_catalog udt_schema udt_name scope_catalog scope_schema scope_name
    #maximum_cardinality dtd_identifier declared_data_type
    #declared_numeric_precision #declared_numeric_scale]],
  direct_supertypes = [[udt_catalog udt_schema udt_name supertype_catalog supertype_schema
    supertype_name]],
  direct_supertables = "table_catalog table_schema table_name supertable_name",
  transforms = [[udt_catalog udt_schema udt_name specific_catalog specific_schema
    specific_name group_name transform_type]],
  triggered_update_columns = [[trigger_catalog trigger_schema trigger_name
    event_object_catalog event_object_schema event_object_table event_object_column]],
  user_defined_types = [[user_defined_type_catalog user_defined_type_schema
    user_defined_type_name user_defined_type_category is_instantiable is_final
    ordering_form ordering_category ordering_routine_catalog ordering_routine_schema
    ordering_routine_name reference_type data_type #character_maximum_length
    #character_octet_length character_set_catalog character_set_schema
    character_set_name collation_catalog collation_schema collation_name
    #numeric_precision #numeric_precision_radix #numeric_scale #datetime_precision
    interval_type #interval_precision source_dtd_identifier ref_dtd_identifier
    declared_data_type
    #declared_numeric_precision #declared_numeric_scale]],
  view_table_usage = [[view_catalog view_schema view_name table_catalog table_schema
    table_name]],
  view_column_usage = [[view_catalog view_schema view_name table_catalog table_schema
    table_name column_name]],
  view_period_usage = [[view_catalog view_schema view_name table_catalog table_schema
    table_name period_name]],
  trigger_period_usage = [[trigger_catalog trigger_schema trigger_name table_catalog
    table_schema table_name period_name]],
  view_routine_usage = [[table_catalog table_schema table_name specific_catalog
    specific_schema specific_name]],
  routine_table_usage = [[specific_catalog specific_schema specific_name routine_catalog
    routine_schema routine_name table_catalog table_schema table_name]],
  routine_column_usage = [[specific_catalog specific_schema specific_name routine_catalog
    routine_schema routine_name table_catalog table_schema table_name column_name]],
  routine_period_usage = [[specific_catalog specific_schema specific_name routine_catalog
    routine_schema routine_name table_catalog table_schema table_name period_name]],
  routine_routine_usage = [[specific_catalog specific_schema specific_name routine_catalog
    routine_schema routine_name]],
  routine_sequence_usage = [[specific_catalog specific_schema specific_name
    routine_catalog routine_schema routine_name sequence_catalog sequence_schema
    sequence_name]],
  column_column_usage = [[table_catalog table_schema table_name column_name
    dependent_column]],
  check_constraint_routine_usage = [[constraint_catalog constraint_schema constraint_name
    specific_catalog specific_schema specific_name]],
  table_privileges = [[grantor grantee table_catalog table_schema table_name
    privilege_type is_grantable with_hierarchy]],
  column_privileges = [[grantor grantee table_catalog table_schema table_name column_name
    privilege_type is_grantable]],
  usage_privileges = [[grantor grantee object_catalog object_schema object_name
    object_type privilege_type is_grantable]],
  routine_privileges = [[grantor grantee specific_catalog specific_schema specific_name
    routine_catalog routine_schema routine_name privilege_type is_grantable]],
  enabled_roles = "role_name",
  applicable_roles = "grantee role_name is_grantable",
  sql_features = [[feature_id feature_name sub_feature_id sub_feature_name is_supported
    is_verified_by comments]],
  sql_implementation_info = [[#implementation_info_id implementation_info_name
    #integer_value character_value comments]],
  sql_parts = "part name is_supported is_verified_by comments",
  sql_sizing = "#sizing_id sizing_name #supported_value comments",
}

-- What SQL/XML adds to the views of types (9075-14 20.3 to 20.11): the type XML's modifiers, the
-- schema and the element an XML type is of.
local XML_COLUMNS = [[ xml_primary_modifier xml_secondary_modifier xml_schema_catalog
  xml_schema_schema xml_schema_name xml_schema_namespace xml_schema_element]]
-- Of a string type AS which an external routine passes XML, and of its CAST FROM: not here.
local XML_STRINGS = [[ xml_char_type #xml_char_max_len #xml_char_oct_len xml_char_set_cat
  xml_char_set_sch xml_char_set_name xml_char_coll_cat xml_char_coll_sch xml_char_coll_name
  xml_char_dtd_id xml_option]]
for _, name in ipairs({
  "attributes",
  "columns",
  "domains",
  "element_types",
  "fields",
  "method_specification_parameters",
  "method_specifications",
  "parameters",
  "routines",
}) do
  local more = XML_COLUMNS
  if name == "routines" or name == "method_specifications" then
    more = more .. XML_COLUMNS:gsub("xml_", "result_cast_xml_")
  end
  if name == "parameters" then
    more = more .. XML_STRINGS .. " xml_passing_mechanism"
  elseif name == "routines" then
    more = more .. XML_STRINGS .. " xml_return_mechanism"
  end
  VIEWS[name] = VIEWS[name] .. more
end

M.NAMES = {}
local defs = {}
for name, text in pairs(VIEWS) do
  M.NAMES[#M.NAMES + 1] = name
  local columns, by_name = {}, {}
  for mark, col in text:gmatch("([#@]?)([%w_]+)") do
    local t = mark == "#" and "INTEGER"
      or mark == "@" and "TIMESTAMP(2) WITH TIME ZONE"
      or "CHARACTER VARYING"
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
-- DECFLOAT's precision when not said (digits), a string whose length is 1 when not said (fixed),
-- a date/time type.
local INT = { "integer", bits = 32, scale = 0 }
local SMALL = { "smallint", bits = 16, scale = 0 }
local BIG = { "bigint", bits = 64, scale = 0 }
local REAL = { "real", bits = 24 }
local DOUBLE = { "double precision", bits = 53 }
local DECIMAL = { "numeric", decimal = true }
local DECFLOAT = { "decfloat", digits = 34 }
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
  DECFLOAT = DECFLOAT,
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
  NCLOB = CLOB,
  ["NCHAR LARGE OBJECT"] = CLOB,
  ["NATIONAL CHARACTER LARGE OBJECT"] = CLOB,
  BINARY = BINARY,
  VARBINARY = VARBINARY,
  ["BINARY VARYING"] = VARBINARY,
  BLOB = BLOB,
  ["BINARY LARGE OBJECT"] = BLOB,
  BOOLEAN = { "boolean" },
  BOOL = { "boolean" },
  JSON = { "json" },
  XML = { "xml" },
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
-- The names whose type's is another (DEC and INT are said in full, 9075-2 4.4.1).
local DECLARED = { DECIMAL = "decimal", DEC = "decimal", FLOAT = "float" }

-- Put what a declared type is in a row's data type columns (COLUMNS, DOMAINS, ROUTINES,
-- PARAMETERS have the same). A type the standard has not is given as declared; none
-- (or ANY: any value) is NULL.
---@param r table
---@param declared any
---@param find (fun(ref: table): string?, table?)? the database and the schema of an XML type,
---those of a character set ({ charset = its name as written })
function M.put_type(r, declared, find)
  if type(declared) ~= "string" or declared == "" then
    return
  end
  local set = require("flatql.charset").of_type(declared)
  if set then
    declared = require("flatql.charset").split(declared)
    r.character_set_catalog, r.character_set_schema = OWNER, "flatql"
    r.character_set_name = set.name
  else
    local plain, written = require("flatql.usercharset").in_type(declared)
    local schema, x ---@type string?, table?
    if find and written then
      schema, x = find({ charset = written })
    end
    if plain and x then
      declared, set = plain, require("flatql.charset").named(x.row[3])
      r.character_set_catalog, r.character_set_schema = OWNER, schema
      r.character_set_name = x.row[2]
    end
  end
  local u = declared:upper():gsub("%s+", " ")
  local a, b = u:match("%(%s*(%d+)%s*,?%s*(%d*)%s*%)")
  local base = u:find("^ ?XML ?%(") and "XML"
    or u:gsub("%s*%b()%s*", " "):gsub("^ ", ""):gsub(" $", "")
  if base == "ANY" then
    return
  end
  local of, max, kind = T.collection_type(declared)
  if of then
    r.data_type, r.declared_data_type = kind, kind
    r.maximum_cardinality = kind == "ARRAY" and (max or require("flatql.array").MAX) or nil
    return
  elseif T.row_type(declared) then
    r.data_type, r.declared_data_type = "ROW", "ROW"
    return
  end
  local length, octets = require("flatql.types").length_of(u:match("%((.-)%)"))
  local n, scale = tonumber(a) or length, tonumber(b)
  local t = TYPES[base]
  if require("flatql.types").datetime_type(declared) == "INTERVAL" and base ~= "INTERVAL" then
    t = TYPES.INTERVAL
    -- its fields (PostgreSQL's spelling), the first one's digits apart
    local q = require("flatql.datetime").qualifier_of(declared) or {}
    r.interval_type = u:match("^ ?INTERVAL (.-) ?$"):gsub("^(%a+) ?%b()", function(from)
      return q.lead and (from .. (from == "SECOND" and q.p and ("(%d)"):format(q.p) or "")) or nil
    end)
    r.interval_precision, n = q.lead, q.p
  end
  if base == "FLOAT" then
    t = n and n <= 24 and REAL or DOUBLE
  end
  if not t then
    r.data_type = declared
    return
  end
  r.data_type = t[1]
  if base == "XML" then
    r.xml_primary_modifier = u:match("^ ?XML ?%( ?(%a+)") or "CONTENT"
    if r.xml_primary_modifier ~= "SEQUENCE" then
      r.xml_secondary_modifier = u:match("^ ?XML ?%( ?%a+ ?%( ?(%a+)") or "ANY"
    end
    local ty = require("flatql.xmlschema").type_of(declared)
    local schema, x
    if ty and find then
      schema, x = find(ty.ref)
    end
    if ty and x then
      local p = require("flatql.xmlvalid").of_type({ what = ty.what, ref = ty.ref, found = x })
      r.xml_schema_catalog, r.xml_schema_schema = OWNER, schema
      r.xml_schema_name = select(2, require("flatql.xmlschema").name(x))
      r.xml_schema_namespace, r.xml_schema_element = p.uri, p.name
    end
  end
  -- The type by the name it was declared with (T322), a number's precision and scale as said.
  r.declared_data_type = DECLARED[base] or t[1]
  if t.bits or t.decimal or t.digits then
    r.declared_numeric_precision, r.declared_numeric_scale = n, scale
  end
  if t.bits then
    r.numeric_precision, r.numeric_precision_radix, r.numeric_scale = t.bits, 2, t.scale
  elseif t.digits then
    r.numeric_precision, r.numeric_precision_radix = n or t.digits, 10
  elseif t.decimal then
    r.numeric_precision_radix = 10
    if n then
      r.numeric_precision, r.numeric_scale = n, scale or 0
    end
  elseif t.chars or t.bytes then
    n = length or n or (t.fixed and 1) or nil
    r.character_maximum_length = n
    -- (UTF-8's longest character has 4 bytes; no INTEGER is greater than 2^53 - 1)
    r.character_octet_length = n
      and (
        t.chars and not octets and math.min(n * (set and set.octets or 4), 9007199254740991) or n
      )
  elseif t.time then
    r.datetime_precision = t.time > 0 and n and math.min(n, 6) or t.time
  end
end

local put_type = M.put_type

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
-- Materialized views are not the standard's and not among them, as in PostgreSQL, but when
-- cx.matviews asks for them.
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
      if cx.matviews or not def.matview then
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

---The tables, views and materialized views of a database, or of all but the built-in ones and
---temp, by database and name: a list of { schema, tables = definitions }.
---@param dbs table
---@param only string? the database, as Dbs:database has its name
---@return { schema: string, tables: table[] }[]
function M.contents(dbs, only)
  local cx = context(dbs)
  cx.matviews = true
  local out, by, wanted = {}, {}, {}
  for _, s in ipairs(schemas(cx)) do
    if s.schema == only or not only and not s.system and s.schema ~= "temp" then
      wanted[#wanted + 1] = s
      out[#out + 1] = { schema = s.schema, tables = {} }
      by[s.schema] = out[#out].tables
    end
  end
  cx.schemas = wanted
  for _, rel in ipairs(relations(cx)) do
    table.insert(by[rel.schema], rel.def)
  end
  table.sort(out, function(a, b)
    return a.schema < b.schema
  end)
  return out
end

-- The columns of a list but the hidden one (sysversion.lua): the number in the list, the column,
-- its place among those shown.
local function shown(list)
  local i, place = 0, 0
  return function()
    repeat
      i = i + 1
    until not (list[i] and list[i].hidden)
    if list[i] then
      place = place + 1
      return i, list[i], place
    end
  end
end

-- A relation's columns: a view's are its query's, none when it does not plan now.
local function columns_of(cx, rel)
  if not rel.def.view then
    return rel.def.columns
  end
  if rel.columns == nil then
    local ok, d = pcall(require("flatql.planner").view_def, cx.session, rel.schema, rel.def)
    rel.columns = ok and d.columns or {}
    rel.plan = ok and d.plan or nil
    -- An array an expression makes: its type, for its elements'.
    local overload, distinct = require("flatql.overload"), require("flatql.distinct")
    for _, c in ipairs(rel.columns) do
      local t = not c.type and c.meta and overload.of_column(cx.session, c.meta)
      if t and overload.element_type(t) then
        c.type = distinct.declared(cx.session, t, rel.schema) or overload.plain(cx.session, t)
      end
    end
  end
  return rel.columns
end

-- Whether a view's column i is known never to be NULL (T101).
local function never_null(rel, i)
  return rel.plan ~= nil and require("flatql.nullable").never(rel.plan, i)
end

-- What statements a relation takes without INSTEAD OF triggers (PostgreSQL's
-- relation_is_updatable): { insert, update, delete, columns = { [name] = true } or true
-- (all of them) }.
-- only: of a view of a type without its subviews' rows (typedview.lua).
local function writes(cx, schema, def, only)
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
  elseif def.abstract then -- (11.3 GR 4 n: a table of a type without values of its own)
    return w
  elseif not def.view then
    return { insert = true, update = true, delete = true, columns = true }
  end
  local ok, info = pcall(require("flatql.viewwrite").analyze, cx.session, schema, def, only)
  if not ok or not info then
    return w
  elseif not info.item then
    -- A join's or a UNION ALL's (viewjoin.lua, T111).
    for i, name in ipairs(info.names) do
      if require("flatql.viewjoin").writable(info, i) then
        w.columns[lower(name)], w.update = true, true
      end
    end
    w.insert, w.delete = info.all or false, true
    if def.of_type then -- (a row inserted is one of its own)
      w.insert = writes(cx, schema, def, true).insert
    end
    return w
  end
  local base = writes(cx, info.schema, info.base, info.item.one_table)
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

-- A distinct type's columns: prefix type_ of a ROUTINES row, whose udt_* are a method's.
local function put_distinct(r, schema, dom, prefix)
  prefix = prefix or ""
  if dom.ref then
    r.data_type, r.declared_data_type = "REF", "REF"
    r[prefix .. "udt_catalog"], r[prefix .. "udt_schema"] = OWNER, schema
    r[prefix .. "udt_name"] = dom.of
    if dom.scope then
      r.scope_catalog, r.scope_schema, r.scope_name = OWNER, schema, dom.scope.name
      if dom.scope.schema == "temp" then
        r.scope_schema = "temp"
      end
    end
    return
  end
  r.data_type, r.declared_data_type = "USER-DEFINED", "USER-DEFINED"
  r[prefix .. "udt_catalog"] = OWNER
  r[prefix .. "udt_schema"] = schema
  r[prefix .. "udt_name"] = dom.name
end

-- A column's domain or distinct type, or nil, and its database's name here.
local function domain_of(rel, declared)
  local dom = rel.unit and rel.unit.catalog:domain(rel.inner, declared)
  if not dom then
    return nil
  end
  -- (an attached database's is main in its own unit)
  return dom, dom.schema == rel.inner and rel.schema or dom.schema
end

-- put_type's find for what is declared in the database sc of a unit, or named in a statement.
local function schema_in(cx, unit, sc)
  return function(ref)
    if ref.charset then
      local own = require("flatql.usercharset")
      local row = unit and own.within(unit.catalog, sc, ref.charset)
      local x = row and { row = row } or own.find(cx.session, ref.charset)
      return x and (row and cx.dbs:name_of(unit, row[1]) or x.schema), x or nil
    end
    local registered = require("flatql.xmlschema")
    local x = unit and registered.within(unit.catalog, sc, ref)
      or not unit and registered.find(cx.session, ref)
    if not x then
      return nil
    end
    return x.row and unit and cx.dbs:name_of(unit, x.sc) or (registered.name(x)), x
  end
end

-- A domain's or a distinct type's type as it is declared.
local function base_of(dom)
  local of = dom.source or dom
  local typed = of.xmlschema or of.charset
  return typed and typed.name or dom.base
end

-- of: { coll_name (as written), coll_row (a user's own) }, a column or a domain (catalog.lua).
local function put_collation(cx, r, of)
  local coll, row = of.coll_name or of.collation, of.coll_row
  if row then
    r.collation_catalog = OWNER
    r.collation_schema, r.collation_name = collations.home(cx.session, row), row[2]
  elseif type(coll) == "string" and coll:upper() ~= "BINARY" and not coll:find("^type:") then
    r.collation_catalog, r.collation_schema, r.collation_name = OWNER, "flatql", coll
  end
end

-- fn(rel, c) for each constraint of the user's tables (catalog.constraints_of), and what
-- names both: the columns constraint_* and table_*.
local function each_constraint(cx, fn)
  for _, rel in ipairs(relations(cx)) do
    if not rel.system and not rel.view then
      for _, c in ipairs(catalog.constraints_of(rel.def)) do
        fn(rel, c, {
          constraint_catalog = OWNER,
          constraint_schema = rel.schema,
          constraint_name = c.name,
          table_catalog = OWNER,
          table_schema = rel.schema,
          table_name = rel.def.name,
        })
      end
    end
  end
end

-- fn(schema, row) for each row of a system table about the databases' objects (domains,
-- domain_constraints, ...), schema its database's name here.
local function each_row(cx, name, fn)
  for _, s in ipairs(schemas(cx)) do
    for _, row in ipairs(not s.system and s.unit.catalog.rows[name] or {}) do
      if row[1] == s.inner then
        fn(s.schema, row, s)
      end
    end
  end
end

-- The constraint an index is, by its name, or nil (CREATE UNIQUE INDEX's is none).
local function name_of_index(def, ix)
  for _, c in ipairs(catalog.constraints_of(def)) do
    if c.index == ix then
      return c.name
    end
  end
  return nil
end

-- The rows ------------------------------------------------------------------------------

local ROWS = {}

function ROWS.information_schema_catalog_name(_, emit)
  emit({ catalog_name = OWNER })
end

function ROWS.schemata(cx, emit)
  for _, s in ipairs(schemas(cx)) do
    local own = require("flatql.usercharset")
    local set = s.unit and own.default(s.unit.catalog, s.inner)
    local row = set and own.within(s.unit.catalog, s.inner, set)
    local builtin = set and require("flatql.charset").known(set)
    emit({
      catalog_name = OWNER,
      schema_name = s.schema,
      schema_owner = OWNER,
      default_character_set_catalog = OWNER,
      default_character_set_schema = row and cx.dbs:name_of(s.unit, row[1]) or "flatql",
      default_character_set_name = row and row[2] or builtin and builtin.name or "UTF8",
      sql_path = sqlpath.format(sqlpath.of(cx.dbs, s.schema)),
    })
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
    elseif rel.def.sysperiod and rel.def.sysperiod.mark then
      kind = "SYSTEM VERSIONED"
    end
    local ref = rel.def.of_type and require("flatql.reference").self_column(rel.def)
    local of = rel.def.of_type and rel.unit.catalog:domain(rel.inner, rel.def.of_type)
    emit({
      table_catalog = OWNER,
      table_schema = rel.schema,
      table_name = rel.def.name,
      table_type = kind,
      is_insertable_into = yes(writes_of(cx, rel).insert),
      is_typed = yes(of),
      user_defined_type_catalog = of and OWNER or nil,
      user_defined_type_schema = of and cx.dbs:name_of(rel.unit, of.schema) or nil,
      user_defined_type_name = of and of.name or nil,
      self_referencing_column_name = ref and ref.name or nil,
      reference_generation = ref and ref.generation or nil,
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
    for i, c, place in shown(columns_of(cx, rel)) do
      local r = {
        table_catalog = OWNER,
        table_schema = rel.schema,
        table_name = rel.def.name,
        column_name = c.name,
        ordinal_position = place,
        column_default = c.default_sql,
        dtd_identifier = ("%d"):format(place),
        is_self_referencing = yes(c.self_ref or rel.def.view and rel.def.of_type and i == 1),
        is_generated = c.generated and "ALWAYS" or "NEVER",
        generation_expression = c.generated and c.generated.sql,
        is_system_time_period_start = yes(c.system == "start"),
        is_system_time_period_end = yes(c.system == "end"),
        system_time_period_timestamp_generation = c.system and "ALWAYS",
        is_updatable = yes(w.columns == true or w.columns[lower(c.name)]),
      }
      -- A view's column that is no column of a table has no declared type: its affinity's.
      ---@type string|false|nil
      local declared = c.type or rel.def.view and c.affinity ~= "ANY" and c.affinity
      local dom, dschema = domain_of(rel, declared)
      if rel.def.view and c.meta and not (dom and dom.distinct) then
        -- an expression's of a distinct type, which is no name in the view's database perhaps
        local overload = require("flatql.overload")
        local own = overload.distinct(overload.of_column(cx.session, c.meta))
        if own then
          dom, dschema = own, require("flatql.distinct").home(cx.session, own)
        end
      end
      if dom and dom.distinct then
        put_distinct(r, dschema, dom)
        declared = nil
      elseif dom and dom.composite then
        declared = dom.key and declared or dom.base
      elseif dom and not dom.unnamed then
        declared = base_of(dom)
        r.domain_catalog, r.domain_schema, r.domain_name = OWNER, dschema, dom.name
      end
      if T.charsets and c.meta and declared and not dom and T.affinity(declared) == "TEXT" then
        local charset = require("flatql.charset") -- (an expression's)
        local written = select(2, charset.split(declared))
        local set = not written and charset.of_column(cx.session, c.meta)
        declared = set and declared .. " CHARACTER SET " .. set.name or declared
      end
      put_type(r, declared, schema_in(cx, rel.unit, rel.inner))
      r.is_nullable = yes(not (c.notnull or dom and dom.notnull or never_null(rel, i)))
      put_collation(cx, r, c)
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
        local _, _, check = planner.view_query(rel.def, rel.schema, cx.session, true)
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

local KINDS = { n = "CHECK", c = "CHECK", p = "PRIMARY KEY", u = "UNIQUE", f = "FOREIGN KEY" }

function ROWS.table_constraints(cx, emit)
  each_constraint(cx, function(_, c, r)
    r.constraint_type = KINDS[c.kind]
    local deferrable, deferred = false, false
    if c.fk then
      deferrable, deferred = c.fk.deferrable, c.fk.deferred
    elseif c.index then
      deferrable, deferred = c.index.deferrable ~= nil, c.index.deferrable == "deferred"
    end
    r.is_deferrable, r.initially_deferred = yes(deferrable), yes(deferred)
    local item = c.check or c.fk
    r.enforced = yes(not item or item.enforced)
    r.nulls_distinct = c.kind == "u" and yes(not c.index.nulls_not_distinct)
    emit(r)
  end)
end

function ROWS.key_column_usage(cx, emit)
  local fkey = require("flatql.fkey")
  each_constraint(cx, function(rel, c, r)
    if c.kind == "n" or c.kind == "c" then
      return
    end
    local pcids, index
    if c.fk then
      local _
      _, pcids, index = fkey.parent_of(cx.session, rel.schema, rel.def, c.fk)
    end
    for i, cid in ipairs(c.cids) do
      local k = {}
      for name, v in pairs(r) do
        k[name] = v
      end
      k.column_name, k.ordinal_position = rel.def.columns[cid].name, i
      for at, pcid in ipairs(index and index.cols or {}) do
        if pcids and pcid == pcids[i] then
          k.position_in_unique_constraint = at
        end
      end
      emit(k)
    end
  end)
end

-- The keys WITHOUT OVERLAPS and the foreign keys of a PERIOD, with their own table's.
function ROWS.key_period_usage(cx, emit)
  each_constraint(cx, function(rel, c, r)
    local name = c.index and c.index.period_name or c.fk and c.fk.period
    if name then
      r.period_name = rel.def.periods[lower(name)].name
      emit(r)
    end
  end)
end

function ROWS.periods(cx, emit)
  for _, rel in ipairs(relations(cx)) do
    local names = {}
    for name in pairs(not rel.system and not rel.view and rel.def.periods or {}) do
      names[#names + 1] = name
    end
    table.sort(names)
    for _, name in ipairs(names) do
      local per = rel.def.periods[name]
      emit({
        table_catalog = OWNER,
        table_schema = rel.schema,
        table_name = rel.def.name,
        period_name = per.name,
        start_column_name = rel.def.columns[per.from].name,
        end_column_name = rel.def.columns[per.to].name,
      })
    end
  end
end

function ROWS.referential_constraints(cx, emit)
  local fkey = require("flatql.fkey")
  each_constraint(cx, function(rel, c, r)
    if not c.fk then
      return
    end
    local pdef, _, index = fkey.parent_of(cx.session, rel.schema, rel.def, c.fk)
    local name = pdef and name_of_index(pdef, index)
    if name then
      r.unique_constraint_catalog, r.unique_constraint_schema = OWNER, rel.schema
      r.unique_constraint_name = name
    end
    r.match_option = c.fk.match and c.fk.match:upper() or "NONE"
    r.update_rule = (c.fk.on_update or "no action"):upper()
    r.delete_rule = (c.fk.on_delete or "no action"):upper()
    emit(r)
  end)
end

function ROWS.check_constraints(cx, emit)
  each_constraint(cx, function(rel, c, r)
    if c.kind == "n" then
      r.check_clause = catalog.quote_name(rel.def.columns[c.cids[1]].name) .. " IS NOT NULL"
      emit(r)
    elseif c.kind == "c" then
      r.check_clause = c.check.sql
      emit(r)
    end
  end)
  each_row(cx, "domain_constraints", function(schema, row)
    emit({
      constraint_catalog = OWNER,
      constraint_schema = schema,
      constraint_name = row[3],
      check_clause = row[4] == "n" and "VALUE IS NOT NULL" or row[5],
    })
  end)
  each_row(cx, "assertions", function(schema, row)
    emit({
      constraint_catalog = OWNER,
      constraint_schema = schema,
      constraint_name = row[2],
      check_clause = row[3],
    })
  end)
end

function ROWS.assertions(cx, emit)
  each_row(cx, "assertions", function(schema, row)
    emit({
      constraint_catalog = OWNER,
      constraint_schema = schema,
      constraint_name = row[2],
      is_deferrable = yes(type(row[4]) == "boolean"),
      initially_deferred = yes(row[4] == true),
    })
  end)
end

local uses -- below: the tables a query reads

-- The tables a condition's subqueries read (plan(session) plans it) given to fn as
-- constraint_usage does, with c.kind "s"; r: the constraint's columns.
local function condition_usage(cx, r, plan, fn)
  for _, e in ipairs(uses(cx, plan)) do
    local s = {}
    for k, v in pairs(r) do
      s[k] = v
    end
    s.table_catalog, s.table_schema, s.table_name = OWNER, e.schema, e.def.name
    local used = {}
    for cid in ipairs(e.columns) do
      used[#used + 1] = e.used[cid] and cid or nil
    end
    fn({ kind = "s", periods = e.periods }, s, { columns = e.columns }, used)
  end
end

-- The tables and the columns constraints use: a key's own, a foreign key's parent's
-- (CHECKs' own tables are not in the first, as in PostgreSQL), and those the subqueries of
-- a CHECK, a table's or a domain's, and an assertion's read.
local function constraint_usage(cx, fn)
  local fkey = require("flatql.fkey")
  each_constraint(cx, function(rel, c, r)
    local def, cids = rel.def, c.cids
    if c.fk then
      local pdef, pcids = fkey.parent_of(cx.session, rel.schema, rel.def, c.fk)
      if not pdef then
        return
      end
      def, cids = pdef, pcids
      r.table_name = pdef.name
    end
    fn(c, r, def, cids)
    local planner = require("flatql.planner")
    if c.check and select(2, planner.parse_check(c.check.sql)) then
      r.column_name = nil
      condition_usage(cx, r, function(session)
        planner.subquery_check(session, def, rel.schema, { sql = c.check.sql })
      end, fn)
    end
  end)
  each_row(cx, "domain_constraints", function(schema, row, s)
    local planner = require("flatql.planner")
    if row[4] == "c" and select(2, planner.parse_check(tostring(row[5]))) then
      local r = {
        constraint_catalog = OWNER,
        constraint_schema = schema,
        constraint_name = row[3],
      }
      condition_usage(cx, r, function(session)
        local tree = planner.parse_check(tostring(row[5]))
        require("flatql.domain").plan_check(session, s.unit, row, tree)
      end, fn)
    end
  end)
  each_row(cx, "assertions", function(schema, row)
    local r = { constraint_catalog = OWNER, constraint_schema = schema, constraint_name = row[2] }
    condition_usage(cx, r, function(session)
      local tree = require("flatql.parser").parse("SELECT " .. tostring(row[3]))[1].columns[1].expr
      require("flatql.planner").assertion(session, schema, tree)
    end, fn)
  end)
end

function ROWS.constraint_table_usage(cx, emit)
  constraint_usage(cx, function(c, r)
    if c.kind ~= "n" and c.kind ~= "c" then
      emit(r)
    end
  end)
end

function ROWS.constraint_column_usage(cx, emit)
  constraint_usage(cx, function(_, r, def, cids)
    for _, cid in ipairs(cids) do
      r.column_name = def.columns[cid].name
      emit(r) -- (its values are copied)
    end
  end)
end

-- Those of UNIQUE and PRIMARY KEY, a foreign key's parent's, what a CHECK and an assertion name.
function ROWS.constraint_period_usage(cx, emit)
  constraint_usage(cx, function(c, r, def)
    local names = c.periods or {}
    local key = c.index and c.index.period_name or c.fk and c.fk.ref_period
    if key then
      names = { def.periods[lower(key)].name }
    elseif c.check and def.periods and not c.check.period then
      local own = { schema = r.table_schema, def = def }
      for _, e in
        ipairs(uses(cx, function(session)
          require("flatql.planner").checks(session, def, { c.check }, r.table_schema)
        end, own))
      do
        names = e.def == def and e.periods or names
      end
    end
    for _, name in ipairs(names) do
      r.period_name = name
      emit(r)
    end
  end)
end

-- fn(schema, name, the built-in character set it is or has the characters of, row): the built-in
-- ones, in the schema flatql as the columns of them say, and those of CREATE CHARACTER SET.
local function each_charset(cx, fn)
  local charset = require("flatql.charset")
  for _, name in ipairs(charset.NAMES) do
    fn("flatql", name, charset.named(name))
  end
  each_row(cx, "character_sets", function(schema, row, s)
    fn(schema, row[2], charset.named(row[3]), row, s)
  end)
end

function ROWS.character_sets(cx, emit)
  each_charset(cx, function(schema, name, set, row, s)
    local coll_schema, coll = "flatql", "binary"
    if row and type(row[4]) == "string" then
      local own = s.unit.catalog:collation_row(s.inner, row[4])
      coll = own and own[2] or row[4]
      coll_schema = own and collations.home(cx.session, own) or coll_schema
    end
    emit({
      character_set_catalog = OWNER,
      character_set_schema = schema,
      character_set_name = name,
      character_repertoire = set.repertoire,
      form_of_use = set.name,
      default_collate_catalog = OWNER,
      default_collate_schema = coll_schema,
      default_collate_name = coll,
    })
  end)
end

-- The source is the function, by its specific name.
function ROWS.translations(cx, emit)
  each_row(cx, "translations", function(schema, row, s)
    local r = {
      translation_catalog = OWNER,
      translation_schema = schema,
      translation_name = row[2],
      translation_source_catalog = OWNER,
      translation_source_schema = schema,
      translation_source_name = row[5],
    }
    for k, what in ipairs({ "source", "target" }) do
      local written = tostring(row[2 + k])
      local set = require("flatql.charset").known(written)
      local own = not set and require("flatql.usercharset").within(s.unit.catalog, s.inner, written)
      r[what .. "_character_set_catalog"] = OWNER
      r[what .. "_character_set_schema"] = own and cx.dbs:name_of(s.unit, own[1]) or "flatql"
      r[what .. "_character_set_name"] = own and own[2] or set and set.name
    end
    emit(r)
  end)
end

-- fn(schema, name, whether of PAD SPACE)
local function each_collation(cx, fn)
  local realm = cx.dbs.realm
  for _, name in ipairs(realm:names("collations")) do
    fn("flatql", realm:collation(name).name, name == "rtrim")
  end
  each_row(cx, "collations", function(schema, row, s)
    fn(schema, row[2], collations.pads(row), row, s)
  end)
end

function ROWS.collations(cx, emit)
  each_collation(cx, function(schema, name, pad)
    emit({
      collation_catalog = OWNER,
      collation_schema = schema,
      collation_name = name,
      pad_attribute = pad and "PAD SPACE" or "NO PAD",
    })
  end)
end

-- fn(row's first five columns, what the schema has, whether it is permanent) (9075-14 20.12-20.14)
local function each_xml_schema(cx, fn)
  local registered = require("flatql.xmlschema")
  local function tell(schema, name, x, location, is_permanent)
    local S = registered.described(registered.components(x))
    fn(function()
      return {
        xml_schema_target_namespace = S.target,
        xml_schema_location = location,
        xml_schema_catalog = OWNER,
        xml_schema_schema = schema,
        xml_schema_name = name,
      }
    end, S, is_permanent)
  end
  for _, p in ipairs(registered.PERMANENT) do
    tell(registered.HOME, p.name, { permanent = p }, "", true)
  end
  each_row(cx, "xmlschemas", function(schema, row, s)
    local x = { d = s.unit, sc = s.inner, row = row }
    tell(schema, row[2], x, row[4] ~= NULL and row[4] or "", false)
  end)
end

function ROWS.xml_schemas(cx, emit)
  each_xml_schema(cx, function(new, S, is_permanent)
    local r = new()
    r.xml_schema_is_deterministic, r.xml_schema_is_permanent = yes(not S.open), yes(is_permanent)
    emit(r)
  end)
end

function ROWS.xml_schema_namespaces(cx, emit)
  each_xml_schema(cx, function(new, S)
    for _, ns in ipairs(S.namespaces) do
      local r = new()
      r.xml_schema_namespace = ns.uri
      r.xml_schema_namespace_is_deterministic = yes(not ns.open)
      emit(r)
    end
  end)
end

function ROWS.xml_schema_elements(cx, emit)
  each_xml_schema(cx, function(new, S)
    for _, ns in ipairs(S.namespaces) do
      for _, el in ipairs(ns.elements) do
        local r = new()
        r.xml_schema_namespace, r.xml_schema_element = ns.uri, el.name
        r.xml_schema_element_is_deterministic = yes(not el.open)
        emit(r)
      end
    end
  end)
end

-- A built-in collation orders the texts of every character set; one of CREATE COLLATION is FOR one,
-- UTF8 when it does not say another.
function ROWS.collation_character_set_applicability(cx, emit)
  each_collation(cx, function(schema, name, _, row, s)
    local only = row and (type(row[5]) == "string" and row[5] or "UTF8")
    local own = only and require("flatql.usercharset").within(s.unit.catalog, s.inner, only)
    local builtin = only and not own and require("flatql.charset").known(only)
    each_charset(cx, function(set_schema, set_name, set, set_row)
      if not only or own and own == set_row or builtin and not set_row and set == builtin then
        emit({
          collation_catalog = OWNER,
          collation_schema = schema,
          collation_name = name,
          character_set_catalog = OWNER,
          character_set_schema = set_schema,
          character_set_name = set_name,
        })
      end
    end)
  end)
end

function ROWS.domains(cx, emit)
  each_row(cx, "domains", function(schema, row, s)
    local dom = s.unit.catalog:domain(s.inner, row[2])
    local r = {
      domain_catalog = OWNER,
      domain_schema = schema,
      domain_name = row[2],
      domain_default = row[5],
      dtd_identifier = "1",
    }
    put_type(r, base_of(dom), schema_in(cx, s.unit, s.inner))
    put_collation(cx, r, dom)
    emit(r)
  end)
end

function ROWS.domain_constraints(cx, emit)
  each_row(cx, "domain_constraints", function(schema, row)
    emit({
      constraint_catalog = OWNER,
      constraint_schema = schema,
      constraint_name = row[3],
      domain_catalog = OWNER,
      domain_schema = schema,
      domain_name = row[2],
      is_deferrable = "NO",
      initially_deferred = "NO",
    })
  end)
end

function ROWS.column_domain_usage(cx, emit)
  for _, rel in ipairs(relations(cx)) do
    for _, c in shown(rel.system and {} or columns_of(cx, rel)) do
      local dom, dschema = domain_of(rel, c.type)
      if dom and not dom.key and not dom.composite and not dom.unnamed then
        emit({
          domain_catalog = OWNER,
          domain_schema = dschema,
          domain_name = dom.name,
          table_catalog = OWNER,
          table_schema = rel.schema,
          table_name = rel.def.name,
          column_name = c.name,
        })
      end
    end
  end
end

-- A routine's columns specific_* and routine_*, and what its CREATE text says.
local parsed = setmetatable({}, { __mode = "k" })

local function routine_of(schema, row)
  local s = parsed[row]
  if not s then
    s = require("flatql.parser").parse(tostring(row[9]))[1]
    parsed[row] = require("flatql.method").complete(s, row)
  end
  local specific = require("flatql.routine").specific(row)
  return {
    specific_catalog = OWNER,
    specific_schema = schema,
    specific_name = specific,
    routine_catalog = OWNER,
    routine_schema = schema,
    routine_name = row[2],
  },
    s
end

-- A type of a routine: a domain's is its base type's (as PostgreSQL has them). schema: the
-- session's name of its database.
local function put_routine_type(cx, r, s, schema, declared, prefix)
  local dom = require("flatql.domain").of_cast(cx.session, declared, schema)
  if dom and dom.distinct then
    put_distinct(r, require("flatql.distinct").home(cx.session, dom), dom, prefix)
  else
    dom = s.unit.catalog:domain(s.inner, declared)
    put_type(r, dom and base_of(dom) or declared, schema_in(cx, s.unit, s.inner))
  end
end

-- A time the system tables record (catalog.now); nil when they have none.
local function recorded(text)
  return text ~= NULL and require("flatql.datetime").parse("timestamptz", text .. "+00") or nil
end

function ROWS.routines(cx, emit)
  each_row(cx, "routines", function(schema, row, s)
    local r, ast = routine_of(schema, row)
    r.routine_type = tostring(row[3]):upper()
    local about = require("flatql.method").about(cx.session, schema, s, row)
    if about then
      r.routine_type = about.m.kind:upper() .. " METHOD"
      r.udt_catalog, r.udt_schema, r.udt_name = OWNER, schema, about.dom.name
    end
    if ast.returns_table then
      r.data_type = "MULTISET" -- of rows (9075-2 11.60 SR 4)
      r.dtd_identifier = "0"
    elseif row[5] ~= NULL then
      put_routine_type(cx, r, s, schema, row[5], "type_")
      r.dtd_identifier = "0"
    end
    r.xml_return_mechanism = ast.returns_by and "BY " .. ast.returns_by:upper() or nil
    r.routine_body, r.routine_definition = "SQL", ast.body_sql
    r.is_deterministic = yes(row[6] == true)
    r.sql_data_access = tostring(row[8]):gsub(" SQL.*$", "")
    r.is_null_call = row[3] ~= "procedure" and yes(row[7] ~= true) or nil
    r.schema_level_routine, r.max_dynamic_result_sets = "YES", ast.result_sets or 0
    r.new_savepoint_level = row[3] == "procedure" and yes(ast.savepoint_level == "new") or nil
    r.security_type = ast.security or "DEFINER"
    r.sql_path = sqlpath.format(sqlpath.of(cx.dbs, schema)) -- (its calls are bound by it)
    r.created, r.last_altered = recorded(row[10]), recorded(row[11])
    if row[3] ~= "procedure" then
      local is, stored = require("flatql.usercast").function_of(cx.session, row)
      r.is_user_defined_cast = yes(is)
      r.is_implicitly_invocable = is and yes(stored) or nil
    end
    emit(r)
  end)
end

function ROWS.parameters(cx, emit)
  each_row(cx, "routines", function(schema, row, s)
    local _, ast = routine_of(schema, row)
    for i, p in ipairs(ast.params) do
      local r = routine_of(schema, row)
      r.ordinal_position, r.parameter_mode = i, (p.mode or "in"):upper()
      local about = i == 1 and require("flatql.method").about(cx.session, schema, s, row)
      r.is_result, r.as_locator = yes(about and about.like.result or false), "NO"
      r.parameter_name, r.parameter_default = p.name, p.default_sql
      r.dtd_identifier = ("%d"):format(i)
      put_routine_type(cx, r, s, schema, p.type)
      r.xml_passing_mechanism = p.by and "BY " .. p.by:upper() or nil
      emit(r)
    end
  end)
end

-- (An identity column's is in COLUMNS, not here.)
function ROWS.sequences(cx, emit)
  local C = require("flatql.sequence").C
  each_row(cx, "sequences", function(schema, row)
    if row[C.identity] == true then
      return
    end
    local r = {
      sequence_catalog = OWNER,
      sequence_schema = schema,
      sequence_name = row[C.name],
      start_value = digits(row[C.start]),
      minimum_value = digits(row[C.min]),
      maximum_value = digits(row[C.max]),
      increment = digits(row[C.increment]),
      cycle_option = yes(row[C.cycle] == true),
    }
    put_type(r, row[C.type])
    emit(r)
  end)
end

-- fn(r, s, def, order) for each trigger: the columns naming it and its table, its
-- statement, its table's definition, and its place among those of its table, event and
-- time (as trigger.lua fires them: SQLite's form first, the latest made first, then the
-- standard's, the first made first; TEMP's first in each).
local function each_trigger(cx, fn)
  local places = {}
  local list = { "temp" }
  for _, s in ipairs(schemas(cx)) do
    if s.schema ~= "temp" and not s.system then
      list[#list + 1] = s.schema
    end
  end
  local function scan(schema, std)
    local unit, inner = cx.dbs:unit_of(schema)
    local rows = unit.catalog.rows.tables
    for k = std and 1 or #rows, std and #rows or 1, std and 1 or -1 do
      local row = rows[k]
      local s = row[1] == inner and row[3] == "trigger" and require("flatql.trigger").parse(row)
      if s and (s.std or false) == std then
        local where = schema
        if schema == "temp" then
          where = s.table_schema
        end
        local ok, sc, def = pcall(cx.dbs.find, cx.dbs, where, s.table)
        if ok then
          local key = table.concat({ sc, lower(def.name), s.event, s.timing }, "\0")
          places[key] = (places[key] or 0) + 1
          fn({
            trigger_catalog = OWNER,
            trigger_schema = schema,
            trigger_name = row[2],
            event_object_catalog = OWNER,
            event_object_schema = sc,
            event_object_table = def.name,
            created = recorded(row[11]),
          }, s, { schema = sc, def = def }, places[key])
        end
      end
    end
  end
  for _, std in ipairs({ false, true }) do
    for _, schema in ipairs(list) do
      scan(schema, std)
    end
  end
end

function ROWS.triggers(cx, emit)
  each_trigger(cx, function(r, s, _, order)
    r.event_manipulation, r.action_order = s.event:upper(), order
    r.action_condition, r.action_statement = s.when_sql, s.body_sql
    r.action_orientation = s.std and s.each == "statement" and "STATEMENT" or "ROW"
    for _, x in ipairs(s.refs or {}) do
      r["action_reference_" .. x.which .. (x.table and "_table" or "_row")] = x.name
    end
    r.action_timing = s.timing == "instead" and "INSTEAD OF" or s.timing:upper()
    emit(r)
  end)
end

function ROWS.triggered_update_columns(cx, emit)
  each_trigger(cx, function(r, s, rel)
    for _, name in ipairs(s.columns or {}) do
      r.event_object_column = name
      for _, c in shown(columns_of(cx, rel)) do
        if lower(c.name) == lower(name) then
          r.event_object_column = c.name
        end
      end
      emit(r)
    end
  end)
end

-- Distinct types: ordered by the function that gives the source type's value (9075-2 11.51
-- GR 1). Structured types by the user's (ordering.lua).
function ROWS.user_defined_types(cx, emit)
  each_row(cx, "types", function(schema, row, s)
    local dom = s.unit.catalog:domain(s.inner, row[2])
    local r = {
      user_defined_type_catalog = OWNER,
      user_defined_type_schema = schema,
      user_defined_type_name = row[2],
      user_defined_type_category = "DISTINCT",
      is_instantiable = "YES",
      is_final = "YES",
      ordering_form = "FULL",
      ordering_category = "MAP",
      ordering_routine_catalog = OWNER,
      ordering_routine_schema = schema,
      ordering_routine_name = dom.to_source,
      source_dtd_identifier = "1",
    }
    if dom.structured then
      local rep = s.unit.catalog:domain(s.inner, T.make_ref_type(row[2])).rep
      r.user_defined_type_category = "STRUCTURED"
      r.reference_type = rep.using and "USER GENERATED"
        or rep.from and "DERIVED"
        or "SYSTEM GENERATED"
      if rep.using then -- (USER_DEFINED_TYPES GR 10)
        r.ref_dtd_identifier = "0"
        put_type(r, rep.using)
      end
      r.is_instantiable, r.is_final = yes(dom.instantiable), yes(dom.final)
      r.ordering_form, r.ordering_category, r.source_dtd_identifier = "NONE", nil, nil
      r.ordering_routine_catalog, r.ordering_routine_schema = nil, nil
      r.ordering_routine_name = nil
      local form = require("flatql.ordering").form(row)
      if form then
        r.ordering_form, r.ordering_category = form.equals and "EQUALS" or "FULL", form.by
        r.ordering_routine_catalog, r.ordering_routine_schema = OWNER, schema
        r.ordering_routine_name = row[12]
      end
    else
      put_type(r, base_of(dom), schema_in(cx, s.unit, s.inner))
    end
    emit(r)
  end)
end

-- The structured types: fn(schema, row, s, dom, what names each in the udt_ columns).
local function each_structured(cx, fn)
  each_row(cx, "types", function(schema, row, s)
    local dom = s.unit.catalog:domain(s.inner, row[2])
    if dom.structured then
      fn(schema, row, s, dom, function()
        return { udt_catalog = OWNER, udt_schema = schema, udt_name = row[2] }
      end)
    end
  end)
end

-- The attributes, inherited ones too (9075-2 4.7.7 has them in the type's descriptor).
function ROWS.attributes(cx, emit)
  each_structured(cx, function(schema, row, s, dom, named)
    local from = {}
    local rep = s.unit.catalog:domain(s.inner, T.make_ref_type(row[2])).rep
    for _, name in ipairs(rep.from or {}) do
      from[lower(name)] = true
    end
    for i, a in ipairs(dom.attributes) do
      local r = named()
      r.attribute_name, r.ordinal_position, r.attribute_default = a.name, i, a.default
      r.is_nullable, r.dtd_identifier = "YES", ("%d"):format(i)
      r.is_derived_reference_attribute = yes(from[lower(a.name)])
      put_routine_type(cx, r, s, schema, a.type, "attribute_")
      if a.collate then
        local _, coll = s.unit.catalog:order(s.inner, a.collate)
        put_collation(cx, r, { coll_name = a.collate, coll_row = coll })
      else
        put_collation(cx, r, dom.fields[i] or {})
      end
      emit(r)
    end
  end)
end

-- The methods as their types specify them, made (ROUTINES) or not. What the standard has of a
-- method in another language only is NULL (6.32 GR 10); when one was specified is not recorded.
function ROWS.method_specifications(cx, emit)
  each_structured(cx, function(schema, row, s, _, named)
    for k, x in ipairs(require("flatql.method").listed(cx.session, schema, s, row)) do
      local r = named()
      r.specific_catalog, r.specific_schema, r.specific_name = OWNER, schema, x.m.specific
      r.method_name = x.m.name
      r.is_static, r.is_constructor = yes(x.m.kind == "static"), yes(x.m.kind == "constructor")
      r.is_overriding = yes(x.m.overriding)
      r.method_language, r.dtd_identifier = "SQL", ("m%d"):format(k)
      r.sql_data_access = x.like.data_access or "CONTAINS SQL"
      r.is_null_call = yes(x.like.null_call == false)
      put_routine_type(cx, r, s, schema, x.m.returns, "return_")
      emit(r)
    end
  end)
end

function ROWS.method_specification_parameters(cx, emit)
  each_structured(cx, function(schema, row, s)
    for _, x in ipairs(require("flatql.method").listed(cx.session, schema, s, row)) do
      for i, p in ipairs(x.params) do
        local r = { specific_catalog = OWNER, specific_schema = schema }
        r.specific_name, r.ordinal_position, r.parameter_mode = x.m.specific, i, "IN"
        r.is_result = yes(i == 1 and x.like.result)
        r.as_locator, r.parameter_name = "NO", p.name
        r.dtd_identifier = ("%d"):format(i)
        put_routine_type(cx, r, s, schema, p.type, "parameter_")
        emit(r)
      end
    end
  end)
end

function ROWS.direct_supertypes(cx, emit)
  each_structured(cx, function(schema, _, _, dom, named)
    if dom.super then
      local r = named()
      r.supertype_catalog, r.supertype_schema, r.supertype_name = OWNER, schema, dom.super.name
      emit(r)
    end
  end)
end

-- Of subviews too (11.32: a view under another).
function ROWS.direct_supertables(cx, emit)
  for _, rel in ipairs(relations(cx)) do
    local up = rel.def.under and require("flatql.subtable").super(rel.unit.catalog, rel.def)
    if up then
      emit({
        table_catalog = OWNER,
        table_schema = rel.schema,
        table_name = rel.def.name,
        supertable_name = up.name,
      })
    end
  end
end

-- A row for each function of a group; the group every type has is of none.
function ROWS.transforms(cx, emit)
  each_row(cx, "types", function(schema, row)
    for _, g in ipairs(require("flatql.transform").groups(row) or {}) do
      for _, way in ipairs({ "from_sql", "to_sql" }) do
        if g[way] then
          emit({
            udt_catalog = OWNER,
            udt_schema = schema,
            udt_name = row[2],
            specific_catalog = OWNER,
            specific_schema = schema,
            specific_name = g[way],
            group_name = g.group,
            transform_type = way == "to_sql" and "TO SQL" or "FROM SQL",
          })
        end
      end
    end
  end)
end

-- The types in a type: a row for the elements of each array or multiset type and for each field of
-- each row type, and for the type each reference is to, at any depth. declared the type of an
-- object, id its DTD_IDENTIFIER; the elements' is "a" and it (PostgreSQL's), so an element's
-- elements have aa and it; the i-th field's is "f", i, "_" and it; a reference's type is "r" and
-- it. s, schema: the object's database; what is emitted: "element", "field" or "referenced".
local function put_inner(cx, emit, about, declared, id, s, schema, what)
  local function typed(name)
    return s.unit and s.unit.catalog:domain(s.inner, name)
      or require("flatql.domain").of_cast(cx.session, name, schema)
  end
  -- A domain's elements are its base type's; a distinct type's are its own object's.
  local function base(name)
    local dom = typed(name)
    if dom and not dom.composite then
      return not dom.distinct and base_of(dom) or nil, dom
    end
    return name, dom
  end
  local function put(r, name)
    r.object_catalog, r.object_schema = OWNER, about.schema
    r.object_name, r.object_type = about.name, about.type
    local dom = select(2, base(name))
    if dom and dom.distinct then
      put_distinct(r, require("flatql.distinct").home(cx.session, dom), dom)
    else
      put_type(r, (base(name)), schema_in(cx, s.unit, s.inner))
    end
    emit(r)
  end
  local function walk(name, at)
    local whole, dom = base(name)
    if what == "referenced" and dom and dom.ref then
      put({ reference_type_identifier = at, dtd_identifier = "r" .. at }, dom.of)
    end
    local of = whole and T.collection_type(whole)
    local row = whole and not of and T.row_type(whole)
    if of then
      local own = "a" .. at
      if what == "element" then
        put({ collection_type_identifier = at, dtd_identifier = own }, of)
      end
      walk(of, own)
    end
    if row then
      for i, t in ipairs(row.types) do
        local own = ("f%d_%s"):format(i, at)
        if what == "field" then
          local r = { row_identifier = at, dtd_identifier = own, field_name = row.names[i] }
          r.ordinal_position = i
          put(r, t)
        end
        walk(t, own)
      end
    end
  end
  walk(declared, id)
end

-- put_inner for each object with a type.
local function inner_types(cx, emit, what)
  for _, rel in ipairs(relations(cx)) do
    for _, c, i in shown(rel.system and {} or columns_of(cx, rel)) do
      if type(c.type) == "string" then
        local about = { schema = rel.schema, name = rel.def.name, type = "TABLE" }
        put_inner(cx, emit, about, c.type, ("%d"):format(i), rel, rel.schema, what)
      end
    end
  end
  each_row(cx, "domains", function(schema, row, s)
    local about = { schema = schema, name = row[2], type = "DOMAIN" }
    put_inner(cx, emit, about, row[2], "1", s, schema, what)
  end)
  each_row(cx, "types", function(schema, row, s)
    local about = { schema = schema, name = row[2], type = "USER-DEFINED TYPE" }
    if row[3] ~= NULL then -- (a distinct type's)
      put_inner(cx, emit, about, row[3], "1", s, schema, what)
      return
    end
    for i, a in ipairs(s.unit.catalog:domain(s.inner, row[2]).attributes or {}) do
      put_inner(cx, emit, about, a.type, ("%d"):format(i), s, schema, what)
    end
    for k, x in ipairs(require("flatql.method").listed(cx.session, schema, s, row)) do
      put_inner(cx, emit, about, x.m.returns, ("m%d"):format(k), s, schema, what)
      local own = { schema = schema, name = x.m.specific, type = "USER-DEFINED TYPE" }
      for i, p in ipairs(x.params) do
        put_inner(cx, emit, own, p.type, ("%d"):format(i), s, schema, what)
      end
    end
  end)
  each_row(cx, "routines", function(schema, row, s)
    local r, ast = routine_of(schema, row)
    local about = { schema = schema, name = r.specific_name, type = "ROUTINE" }
    local result = row[5] ~= NULL and row[5] or nil
    if ast.returns_table then -- a multiset of rows (9075-2 11.60 SR 4)
      local names, types = {}, {}
      for i, c in ipairs(ast.returns_table) do
        names[i], types[i] = c.name, c.type
      end
      result = T.make_row_type(names, types).name .. " MULTISET"
    end
    if result then
      put_inner(cx, emit, about, result, "0", s, schema, what)
    end
    for i, p in ipairs(ast.params) do
      put_inner(cx, emit, about, p.type, ("%d"):format(i), s, schema, what)
    end
  end)
end

function ROWS.element_types(cx, emit)
  inner_types(cx, emit, "element")
end

function ROWS.fields(cx, emit)
  inner_types(cx, emit, "field")
end

function ROWS.referenced_types(cx, emit)
  inner_types(cx, emit, "referenced")
end

-- What a query or a routine's statements use ----------------------------------------------

-- The tables of a parsed tree, once each: before it is planned, as the planner leaves its
-- own in it (another view's query among them).
local function nodes_of(tree)
  local out, seen = {}, {}
  local function walk(node)
    if seen[node] then
      return
    end
    seen[node], out[#out + 1] = true, node
    for _, v in pairs(node) do
      if type(v) == "table" and getmetatable(v) == nil then
        walk(v)
      end
    end
  end
  walk(tree)
  return out
end

-- The tables, and their columns, plan(session) reads or writes by name, noted as ALTER
-- TABLE ... RENAME notes them (session.renaming); not those the views it reads use. FROM
-- t AS x (a, b) is planned as a query of all t's columns: it uses them all. In the order
-- met: { schema, def, columns (its own), used = { [cid] = true }, periods = their names }.
-- own: { schema, def } whose columns are read by OLD and NEW or in its CHECK.
function uses(cx, plan, own)
  local session = { dbs = cx.dbs, realm = cx.dbs.realm }
  local out, by_table, by_item, by_def = {}, {}, {}, {}
  local function inner()
    return session.views_busy and next(session.views_busy) ~= nil -- in a view it reads
  end
  local function entry(scope)
    return by_item[scope.from or false] or by_def[scope.def]
  end
  local function add(sc, def)
    local e = { schema = sc, def = def, used = {}, periods = {} }
    e.columns = columns_of(cx, { schema = sc, def = def })
    by_table[sc .. "\0" .. lower(def.name)], out[#out + 1] = e, e
    return e
  end
  if own then
    by_def[own.def] = add(own.schema, own.def)
  end
  session.renaming = {
    table = function(f, _, tdef)
      if inner() then
        return
      end
      local ok, sc, def = pcall(cx.dbs.find, cx.dbs, f.schema, f.name)
      if not ok then
        return
      end
      local key = sc .. "\0" .. lower(def.name)
      local e = by_table[key] or add(sc, def)
      by_item[f], by_def[tdef] = e, e
    end,
    column = function(_, scope, cid)
      local e = not inner() and not scope.trigger and entry(scope)
      if e then
        e.used[cid] = true
      end
    end,
    period = function(_, scope, per)
      local e = not inner() and entry(scope)
      if not e and scope.target and not inner() then -- of UPDATE or DELETE ... FOR PORTION OF
        session.renaming.table(scope.target, nil, scope.def)
        e = entry(scope)
      end
      if e and not e.periods[per.name] then
        e.periods[per.name], e.periods[#e.periods + 1] = true, per.name
      end
    end,
    star = function(_, scope)
      local e = not inner() and entry(scope)
      if e then
        for cid in shown(e.columns) do
          e.used[cid] = true
        end
      end
    end,
  }
  session.no_scan = true
  pcall(plan, session) -- a query that fails now: what it named before it did
  return out
end

-- The columns JOIN ... USING names, of the tables that have them, and those NATURAL JOIN
-- joins by: of two tables or more.
local function using_columns(nodes, list)
  local names, natural = {}, false
  for _, node in ipairs(nodes) do
    natural = natural or node.natural == true
    for _, n in ipairs(type(node.using) == "table" and node.using or {}) do
      if type(n) == "string" then
        names[lower(n)] = true
      end
    end
  end
  local had = {}
  for _, e in ipairs(natural and list or {}) do
    for _, c in shown(e.columns) do
      local l = lower(c.name)
      names[l], had[l] = names[l] or had[l], true
    end
  end
  for _, e in ipairs(next(names) and list or {}) do
    for cid, c in shown(e.columns) do
      e.used[cid] = e.used[cid] or names[lower(c.name)]
    end
  end
  return list
end

-- The routines a tree (nodes_of) calls (home: the database its names are of), once each:
-- routine_of's columns of them.
local function calls(cx, nodes, home)
  local out, had = {}, {}
  for _, node in ipairs(nodes) do
    for _, r in ipairs(require("flatql.callers").called(cx.session, node, home)) do
      if not had[r.row] then
        had[r.row] = true
        out[#out + 1] = (routine_of(r.schema, r.row))
      end
    end
  end
  return out
end

local function merged(a, b)
  local r = {}
  for k, v in pairs(a) do
    r[k] = v
  end
  for k, v in pairs(b) do
    r[k] = v
  end
  return r
end

-- fn(r, nodes, schema, list) for each view: what names it (as prefix_*), its query's
-- nodes, its database and what it uses.
local function each_view(cx, prefix, fn)
  local planner = require("flatql.planner")
  for _, rel in ipairs(relations(cx)) do
    if rel.def.view then
      local tree = require("flatql.parser").parse(rel.def.sql)[1].select -- its own copy
      if rel.schema ~= "temp" then
        planner.fix_schema(tree, rel.schema)
      end
      local nodes = nodes_of(tree)
      local list = uses(cx, function(session)
        planner.select(session, tree, function()
          return NULL
        end)
      end)
      fn({
        [prefix .. "_catalog"] = OWNER,
        [prefix .. "_schema"] = rel.schema,
        [prefix .. "_name"] = rel.def.name,
      }, nodes, rel.schema, using_columns(nodes, list))
    end
  end
end

-- fn(r, nodes, schema, list) for each routine: routine_of's columns, its body's nodes, its
-- database and what its statements use, planned one by one.
local function each_routine(cx, fn)
  local planner = require("flatql.planner")
  each_row(cx, "routines", function(schema, row)
    local r = routine_of(schema, row)
    local s = require("flatql.parser").parse(tostring(row[9]))[1] -- its own copy
    require("flatql.method").complete(s, row)
    if schema ~= "temp" then
      planner.fix_schema(s.body, schema)
    end
    local nodes = nodes_of(s.ptf or s.body)
    local list = uses(cx, function(session)
      session.routine_body = require("flatql.routine").scope(session, row[2], s, function()
        return NULL
      end)
      for _, st in ipairs(require("flatql.routine").statements(s)) do
        if st.kind == "return" then
          st = { kind = "select", columns = { { expr = st.expr } } }
        end
        pcall(
          require("flatql.alter").check_trigger,
          session,
          { name = "", columns = {}, by_name = {} },
          { body = { st } }
        )
      end
    end)
    fn(r, nodes, schema, using_columns(nodes, list))
  end)
end

local function table_usage(each)
  return function(cx, emit)
    each(cx, function(r, _, _, list)
      for _, e in ipairs(list) do
        r.table_catalog, r.table_schema, r.table_name = OWNER, e.schema, e.def.name
        emit(r)
      end
    end)
  end
end

local function column_usage(each)
  return function(cx, emit)
    each(cx, function(r, _, _, list)
      for _, e in ipairs(list) do
        r.table_catalog, r.table_schema, r.table_name = OWNER, e.schema, e.def.name
        for cid, c in shown(e.columns) do
          if e.used[cid] then
            r.column_name = c.name
            emit(r)
          end
        end
      end
    end)
  end
end

local function period_usage(each)
  return function(cx, emit)
    each(cx, function(r, _, _, list)
      for _, e in ipairs(list) do
        r.table_catalog, r.table_schema, r.table_name = OWNER, e.schema, e.def.name
        for _, name in ipairs(e.periods) do
          r.period_name = name
          emit(r)
        end
      end
    end)
  end
end

local function views_as_view(cx, fn)
  each_view(cx, "view", fn)
end

ROWS.view_table_usage = table_usage(views_as_view)
ROWS.view_column_usage = column_usage(views_as_view)
ROWS.routine_table_usage = table_usage(each_routine)
ROWS.routine_column_usage = column_usage(each_routine)
ROWS.view_period_usage = period_usage(views_as_view)
ROWS.routine_period_usage = period_usage(each_routine)
ROWS.trigger_period_usage = period_usage(function(cx, fn)
  each_trigger(cx, function(r, s, rel)
    local list = uses(cx, function(session)
      require("flatql.alter").check_trigger(session, rel.def, s)
    end, rel)
    fn({
      trigger_catalog = r.trigger_catalog,
      trigger_schema = r.trigger_schema,
      trigger_name = r.trigger_name,
    }, nil, nil, list)
  end)
end)

local SPECIFIC = { "specific_catalog", "specific_schema", "specific_name" }

function ROWS.view_routine_usage(cx, emit)
  each_view(cx, "table", function(r, nodes, schema)
    for _, f in ipairs(calls(cx, nodes, schema)) do
      emit(merged(f, r))
    end
  end)
end

-- (specific_* the routine that calls, routine_* the one called)
function ROWS.routine_routine_usage(cx, emit)
  each_routine(cx, function(r, nodes, schema)
    for _, f in ipairs(calls(cx, nodes, schema)) do
      for _, k in ipairs(SPECIFIC) do
        f[k] = r[k]
      end
      emit(f)
    end
  end)
end

-- The sequences NEXT VALUE FOR, nextval() and the like name in a string.
function ROWS.routine_sequence_usage(cx, emit)
  each_routine(cx, function(r, nodes, schema)
    local had = {}
    for _, node in ipairs(nodes) do
      local text = require("flatql.callers").sequence_of(node)
      local db, name = nil, nil
      if text then
        db, name = text:match('^"?([^".]+)"?%.?"?([^".]*)"?$')
        if name == "" then
          db, name = nil, db
        end
      end
      for _, sc in ipairs(name and (db and { db } or { "temp", schema }) or {}) do
        each_row(cx, "sequences", function(qschema, row)
          if qschema == lower(sc) and lower(row[2]) == lower(name) and not had[row] then
            had[row] = true
            emit(merged(r, {
              sequence_catalog = OWNER,
              sequence_schema = qschema,
              sequence_name = row[2],
            }))
          end
        end)
      end
    end
  end)
end

-- column_name: a column a generated column (dependent_column) is made of.
function ROWS.column_column_usage(cx, emit)
  for _, rel in ipairs(relations(cx)) do
    for _, c in ipairs(rel.view and {} or rel.def.columns) do
      for _, cid in ipairs(c.generated and catalog.columns_named(rel.def, c.generated.sql) or {}) do
        emit({
          table_catalog = OWNER,
          table_schema = rel.schema,
          table_name = rel.def.name,
          column_name = rel.def.columns[cid].name,
          dependent_column = c.name,
        })
      end
    end
  end
end

function ROWS.check_constraint_routine_usage(cx, emit)
  local function add(r, sql, schema)
    local ok, list = pcall(require("flatql.parser").parse, "SELECT " .. sql)
    for _, f in ipairs(ok and calls(cx, nodes_of(list[1]), schema) or {}) do
      emit(merged(f, r))
    end
  end
  each_constraint(cx, function(rel, c, r)
    if c.kind == "c" then
      add(r, c.check.sql, rel.schema)
    end
  end)
  each_row(cx, "domain_constraints", function(schema, row)
    if row[4] ~= "n" then
      add({
        constraint_catalog = OWNER,
        constraint_schema = schema,
        constraint_name = row[3],
      }, tostring(row[5]), schema)
    end
  end)
  each_row(cx, "assertions", function(schema, row)
    add({
      constraint_catalog = OWNER,
      constraint_schema = schema,
      constraint_name = row[2],
    }, tostring(row[3]), schema)
  end)
end

-- Privileges ----------------------------------------------------------------------------

-- The one user owns everything and has every privilege of it (no GRANT, no roles), but
-- only reads the built-in databases.
local function granted(r, privilege)
  r.grantor, r.grantee, r.privilege_type, r.is_grantable = OWNER, OWNER, privilege, "YES"
  return r
end

function ROWS.table_privileges(cx, emit)
  local ALL = { "SELECT", "INSERT", "UPDATE", "DELETE", "REFERENCES", "TRIGGER" }
  for _, rel in ipairs(relations(cx)) do
    for _, p in ipairs(rel.system and { "SELECT" } or ALL) do
      emit(granted({
        table_catalog = OWNER,
        table_schema = rel.schema,
        table_name = rel.def.name,
        with_hierarchy = yes(p == "SELECT"),
      }, p))
    end
  end
end

function ROWS.column_privileges(cx, emit)
  local ALL = { "SELECT", "INSERT", "UPDATE", "REFERENCES" }
  for _, rel in ipairs(relations(cx)) do
    for _, c in shown(columns_of(cx, rel)) do
      for _, p in ipairs(rel.system and { "SELECT" } or ALL) do
        emit(granted({
          table_catalog = OWNER,
          table_schema = rel.schema,
          table_name = rel.def.name,
          column_name = c.name,
        }, p))
      end
    end
  end
end

function ROWS.usage_privileges(cx, emit)
  local kinds =
    { { "domains", "DOMAIN" }, { "sequences", "SEQUENCE" }, { "types", "USER-DEFINED TYPE" } }
  for _, kind in ipairs(kinds) do
    each_row(cx, kind[1], function(schema, row)
      if kind[1] == "sequences" and row[require("flatql.sequence").C.identity] == true then
        return -- an identity column's, as in SEQUENCES
      end
      emit(granted({
        object_catalog = OWNER,
        object_schema = schema,
        object_name = row[2],
        object_type = kind[2],
      }, "USAGE"))
    end)
  end
  local function usage(schema, name, kind)
    emit(granted({
      object_catalog = OWNER,
      object_schema = schema,
      object_name = name,
      object_type = kind,
    }, "USAGE"))
  end
  each_collation(cx, function(schema, name)
    usage(schema, name, "COLLATION")
  end)
  each_charset(cx, function(schema, name)
    usage(schema, name, "CHARACTER SET")
  end)
  each_row(cx, "translations", function(schema, row)
    usage(schema, row[2], "TRANSLATION")
  end)
end

function ROWS.routine_privileges(cx, emit)
  each_row(cx, "routines", function(schema, row)
    emit(granted((routine_of(schema, row)), "EXECUTE"))
  end)
end

-- The user is the one role there is; none is granted to it.
function ROWS.enabled_roles(_, emit)
  emit({ role_name = OWNER })
end

function ROWS.applicable_roles() end

-- Conformance ---------------------------------------------------------------------------

-- The standard's features (sqlfeatures.lua, from spec/standard/features.tsv): one flatql
-- has in part is not supported, its comment saying what is missing (as PostgreSQL's).
function ROWS.sql_features(_, emit)
  local names = {}
  for _, e in ipairs(require("flatql.sqlfeatures")) do
    names[e[1]] = e[2]
    local id, part = e[1]:match("^(.-)%-(%d+)$")
    emit({
      feature_id = id or e[1],
      feature_name = id and names[id] or e[2],
      sub_feature_id = part or "",
      sub_feature_name = part and e[2] or "",
      is_supported = yes(e[3] == "yes"),
      comments = e[4],
    })
  end
end

-- The standard's sizing items: 0 is no limit of flatql's own, NULL what flatql has not
-- (connections, users and roles to name, transforms, a path).
local FILE = "a file's or directory's name: the file system's limit"
local SIZING = {
  { 0, "MAXIMUM DRIVER CONNECTIONS" },
  { 1, "MAXIMUM CONCURRENT ACTIVITIES", 0 },
  { 30, "MAXIMUM COLUMN NAME LENGTH", 0 },
  { 31, "MAXIMUM CURSOR NAME LENGTH", 0 },
  { 32, "MAXIMUM SCHEMA NAME LENGTH", 0, FILE },
  { 34, "MAXIMUM CATALOG NAME LENGTH" },
  { 35, "MAXIMUM TABLE NAME LENGTH", 0, FILE },
  { 97, "MAXIMUM COLUMNS IN GROUP BY", 0 },
  { 99, "MAXIMUM COLUMNS IN ORDER BY", 0 },
  { 100, "MAXIMUM COLUMNS IN SELECT", 0 },
  { 101, "MAXIMUM COLUMNS IN TABLE", 0 },
  { 106, "MAXIMUM TABLES IN SELECT", 0 },
  { 107, "MAXIMUM USER NAME LENGTH" },
  { 10005, "MAXIMUM IDENTIFIER LENGTH", 0 },
  { 20000, "MAXIMUM STATEMENT OCTETS", 0 },
  { 20001, "MAXIMUM STATEMENT OCTETS DATA", 0 },
  { 20002, "MAXIMUM STATEMENT OCTETS SCHEMA", 0 },
  { 25000, "MAXIMUM CURRENT DEFAULT TRANSFORM GROUP LENGTH" },
  { 25001, "MAXIMUM CURRENT TRANSFORM GROUP LENGTH" },
  { 25002, "MAXIMUM CURRENT PATH LENGTH" },
  { 25003, "MAXIMUM CURRENT ROLE LENGTH" },
  { 25004, "MAXIMUM SESSION USER LENGTH" },
  { 25005, "MAXIMUM SYSTEM USER LENGTH" },
}

-- The parts of ISO/IEC 9075: none is flatql's whole.
local PARTS = {
  { "1", "Framework (SQL/Framework)" },
  { "2", "Foundation (SQL/Foundation)", "SQL_FEATURES lists the features" },
  { "3", "Call-Level Interface (SQL/CLI)", "the Lua API instead" },
  { "4", "Persistent Stored Modules (SQL/PSM)", "functions and procedures without control flow" },
  { "9", "Management of External Data (SQL/MED)", "as PostgreSQL has it" },
  { "10", "Object Language Bindings (SQL/OLB)" },
  { "11", "Information and Definition Schema (SQL/Schemata)", "INFORMATION_SCHEMA" },
  { "13", "Routines and Types Using the Java Programming Language (SQL/JRT)" },
  { "14", "XML-Related Specifications (SQL/XML)" },
  { "15", "Multi-Dimensional Arrays (SQL/MDA)" },
  { "16", "Property Graph Queries (SQL/PGQ)" },
}

function ROWS.sql_parts(_, emit)
  for _, x in ipairs(PARTS) do
    emit({ part = x[1], name = x[2], is_supported = "NO", comments = x[3] })
  end
end

-- What the standard's SQL/CLI asks of an implementation (GetInfo), by its codes: an integer
-- or a text.
local INFO = {
  { 2, "DATA SOURCE NAME", "" },
  { 13, "SERVER NAME", "" },
  { 17, "DBMS NAME", "flatql" },
  { 18, "DBMS VERSION", require("flatql.version") },
  { 23, "CURSOR COMMIT BEHAVIOR", 1, "closed, but those WITH HOLD; prepared statements stay" },
  { 26, "DEFAULT TRANSACTION ISOLATION", 4, "REPEATABLE READ; user-settable" },
  { 28, "IDENTIFIER CASE", 4, "stored in mixed case - case insensitive (ASCII letters)" },
  { 46, "TRANSACTION CAPABLE", 2, "both DML and DDL" },
  { 85, "NULL COLLATION", 1, "nulls lower than non-nulls" },
  { 94, "SPECIAL CHARACTERS", "$", "all non-ASCII characters allowed" },
  { 10003, "CATALOG NAME", "Y" },
  { 10004, "COLLATING SEQUENCE", "binary", "a column's own with COLLATE" },
}

function ROWS.sql_implementation_info(_, emit)
  for _, x in ipairs(INFO) do
    local number = type(x[3]) == "number"
    emit({
      implementation_info_id = x[1],
      implementation_info_name = x[2],
      integer_value = number and x[3] or nil,
      character_value = not number and x[3] or nil,
      comments = x[4],
    })
  end
end

function ROWS.sql_sizing(_, emit)
  for _, x in ipairs(SIZING) do
    emit({ sizing_id = x[1], sizing_name = x[2], supported_value = x[3], comments = x[4] })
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
