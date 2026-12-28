-- The parser (ARCHITECTURE.md#a-statement): SQL text to a list of statement ASTs. The
-- grammar is SQLite's (src/parse.y), hand-written as recursive descent with a Pratt parser
-- for expressions (parse.y's precedence). What flatql does not support yet is recognized
-- and refused with UNSUPPORTED.
--
-- Statements (every one has .sql, its text, and .pos / .line):
--   { kind = "select", distinct, columns | values, from, where, group_by, grouping_sets?,
--     having, compound, order_by, limit, offset, with_ties?, limit_percent? }
--       grouping_sets: { { term numbers of group_by }, ... } (GROUPING SETS, ROLLUP, CUBE)
--       columns: { { expr = e, alias = name?, text } | { star = true, table = name? } };
--       of (e).* and t.a.* all = the row e, names = AS (name, ...)'s (sqlrow.lua spread)
--       values: { { exprs }, ... } (VALUES in place of SELECT columns FROM ...)
--       from: a list of tables as SQLite's SrcList, or nil: { schema?, name, alias? } or
--         { select, alias? }, the second on with join = ","|"inner"|"cross"|"left"|
--         "right"|"full", natural, on = expr?, using = { names }?; columns = { names }?
--         (AS alias (columns))
--       compound: { { op = "union"|"union all"|"intersect"|"intersect all"|"except"|
--         "except all", select }, ... }, the selects after the first (without ORDER BY /
--         LIMIT, which apply to the whole)
--       order_by: { { expr, desc, nulls } }
--   { kind = "insert", alg?, schema?, table, alias?, columns?,
--     rows? | select? | default_values, upsert?, returning? }
--     alg: "rollback" | "abort" | "fail" | "ignore" | "replace" (OR ..., REPLACE INTO)
--     upsert: { { target? = order terms, target_where?, set? (nil: DO NOTHING), where? } }
--   { kind = "update", alg?, schema?, table, alias?, set = { { column, expr } }, from?,
--     where?, returning?, order_by?, limit?, offset?, portion? }
--   { kind = "delete", schema?, table, alias?, where?, returning?, order_by?, limit?,
--     offset?, portion? }
--     portion: FOR PORTION OF name FROM from TO to = { name, from, to, line, col }
--     returning: result columns as a SELECT's; from, order_by, limit, offset: as a
--     SELECT's
--   { kind = "create_table", schema?, name, temp, if_not_exists, columns, primary_key?,
--     unique, checks, using?, with, without_rowid?, as_select? (CREATE TABLE ... AS SELECT:
--     no columns), no_data? (WITH NO DATA) }
--       column: { name, type?, notnull, pk?, autoincrement, unique, default?,
--                 default_sql?, collate?, generated? { expr, sql, stored } };
--                 pk: { order = "ASC"|"DESC"|nil }
--       primary_key / unique[i]: { columns = { { name, desc, collate } } }
--       checks[i]: { expr, sql (its text), name? } (column and table CHECKs in order)
--   { kind = "drop_table", schema?, name, if_exists, cascade? }
--   { kind = "create_view", schema?, name, temp, if_not_exists, columns?, select,
--     select_sql (its text), check_option? ("cascaded" | "local") }
--   { kind = "drop_view", schema?, name, if_exists, cascade? }
--   { kind = "create_routine", routine ("function" | "procedure"), or_replace?, schema?,
--     name, params ({ name?, type, default?, default_sql? }), returns?, returns_table?
--     ({ name, type }; then returns is its text), deterministic?,
--     null_call?, data_access?, specific?, body (statements; { kind = "return", expr }),
--     atomic?, text_body? (AS's token), body_sql (the body's text), routine_sql (its CREATE text),
--     ptf? (a polymorphic table function's component procedures: parseptf.lua) }
--   { kind = "drop_routine", routine, names ({ schema?, name, types?,
--     specific? }), specific?, if_exists, cascade? }
--   { kind = "call", schema?, name, args, arg_names? (as a call's) }
--   { kind = "declare_cursor", name, scroll? (true | false), hold?, select,
--     with_return?, insensitive?, sensitive?, for_update?, for_update_of? (names), read_only?,
--     for_update_toks? (their tokens) }
--   { kind = "fetch", name, move?, dir ("forward" | "backward" | "absolute" |
--     "relative"), count (a number; math.huge for ALL), into? ({ qualifier?, target }) }
--   { kind = "open_cursor", name }
--   { kind = "allocate_cursor", name, schema?, procedure, specific? }
--   { kind = "close_cursor", name? (nil: ALL) }
--   { kind = "use", name }
--   { kind = "set_session", what = "catalog" | "schema" | "names" | "path"
--       | "time zone", value = expr? }
--   { kind = "set_session", what = "xml option", document = boolean }
--   { kind = "begin", mode? (deferred | immediate | exclusive), isolation?, read_only? }
--   { kind = "commit" | "rollback" }   { kind = "savepoint" | "release" | "rollback_to", name }
--   { kind = "set_isolation", scope = "transaction" | "session", isolation?, read_only? }
--   { kind = "pragma", schema?, name, value? }
--   { kind = "attach", file (an expression), name }   { kind = "detach", name }
--   { kind = "create_database", name, if_not_exists }
--   { kind = "drop_database", name, if_exists }
--   { kind = "create_schema", name, if_not_exists, authorization?, path?, elements (CREATE
--     TABLE, VIEW, INDEX, SEQUENCE, TRIGGER statements) }
--   { kind = "drop_schema", names, if_exists, cascade? }
--   { kind = "load", name }  (an extension, for this session: design 16.4)
--   { kind = "import_foreign_schema", remote, list_type? ("limit" | "except"), tables?,
--     server, into, options? }
--   { kind = "create_extension", name, if_not_exists, version?, cascade }
--   { kind = "drop_extension", name, if_exists }
--   { kind = "alter_extension", schema?, name, version? }  (UPDATE [TO v])
--   SQL/MED (PostgreSQL's, ISO/IEC 9075-9): options are { { name, value } } in order; in
--   ALTER { { op = add | set | drop, name, value? } }; user is "public" or "current_user"
--   or a role's name:
--   { kind = "create_fdw", name, handler? (false: NO HANDLER), validator?, options? }
--   { kind = "alter_fdw", name, handler?, validator?, options?, rename? }
--   { kind = "drop_fdw", names, if_exists, cascade }
--   { kind = "create_server", name, if_not_exists, type?, version?, fdw, options? }
--   { kind = "alter_server", name, version?, options?, rename? }
--   { kind = "drop_server", names, if_exists, cascade }
--   { kind = "create_user_mapping", user, server, if_not_exists, options? }
--   { kind = "alter_user_mapping", user, server, options }
--   { kind = "drop_user_mapping", user, server, if_exists }
--   Sequences (PostgreSQL's): options { as?, increment?, minvalue?, maxvalue?, start?,
--   cache?, cycle?, owned? ({ names }), restart? (ALTER: true or a value) }, false for NO
--   MINVALUE / NO MAXVALUE / NO CYCLE / OWNED BY NONE:
--   { kind = "create_sequence", temp, if_not_exists, schema?, name, options }
--   { kind = "alter_sequence", if_exists, schema?, name, options?, rename? }
--   { kind = "drop_sequence", if_exists, names ({ schema?, name }), cascade }
--   { kind = "create_domain", schema?, name, type, collate?, default?, default_sql?,
--     constraints ({ kind = "n" | "c", name?, expr?, sql? }) }
--   { kind = "alter_domain", schema?, name, action, default?, default_sql?, constraint?,
--     if_exists?, cascade?, new? }
--   { kind = "drop_domain", if_exists, names ({ schema?, name }), cascade }
--   { kind = "create_type", schema?, name, type (its source), final?, to_distinct?,
--     to_source? } (a distinct type: distinct.lua); attributes ({ name, type, default?,
--     default_sql?, collate? }), under?, instantiable?, methods? (a structured one: parsetype.lua)
--   { kind = "alter_type", schema?, name, actions ({ action, attribute?, method?, name?, new?,
--     cascade? }...) } (parsetype.lua, altertype.lua)
--   { kind = "drop_type", if_exists, names ({ schema?, name }), cascade }
--   { kind = "create_cast", source, target (types), routine ({ schema?, name, types?,
--     specific? }), assignment? } (usercast.lua)
--   { kind = "drop_cast", if_exists, source, target, cascade }
--   { kind = "create_ordering", type, tytok, equals, by ("RELATIVE", "MAP", "STATE"), routine
--     (as create_cast's, with kind)?, specific? }, { kind = "drop_ordering", type, tytok,
--     cascade } (ordering.lua)
--   { kind = "create_transform", type, tytok, groups = { name, elements = { way ("to_sql",
--     "from_sql"), routine }... }... }, { kind = "alter_transform", type, tytok, groups = {
--     name, actions = { add, elements, cascade }... }... }, { kind = "drop_transform", group?
--     (nil: ALL), type, tytok, cascade } (transform.lua)
--   { kind = "create_collation", schema?, name, if_not_exists?, charset?, source ("c",
--     "db.c"), pad? (PAD SPACE: true, NO PAD: false) }
--   { kind = "drop_collation", if_exists, names ({ schema?, name }), cascade }
--   { kind = "create_xmlschema", schema?, name, if_not_exists?, location?, text };
--   { kind = "drop_xmlschema", as drop_collation }
--   { kind = "create_assertion", schema?, name, expr, check (its text), deferred?,
--     deferrable? }
--   { kind = "drop_assertion", schema?, name, cascade }
--   Materialized views (PostgreSQL's): an ALTER MATERIALIZED VIEW is an alter_table with
--   matview = true (RENAME only):
--   { kind = "create_matview", schema?, name, if_not_exists, columns?, using?, with,
--     select, select_sql, no_data }
--   { kind = "refresh_matview", schema?, name, concurrently, no_data }
--   { kind = "drop_matview", if_exists, names ({ schema?, name }), cascade }
--     isolation: read_uncommitted | read_committed | repeatable_read | serializable
-- Expressions:
--   literal { value }            param { name, index }       column { schema?, table?,
--   array { list }               element { expr, index } (x[i])
--   unary { op, expr }           binary { op, left, right }    name, quoted }
--   is { left, right, negated, distinct_from }    isnull { expr, negated }
--   between { expr, low, high, negated }          inlist { expr, list, negated }
--   like { op, expr, pattern, escape?, negated }   collate { expr, collation }
--   call { name, args, distinct, star }
--   subquery { select }   exists { select }   inlist { expr, list | select | table,
--                                                     negated }
--   quantified { op, all, left, select }  (x op ANY | SOME | ALL (select))
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local lexer = require("flatql.lexer")

local FALLBACK, JOIN_KW = lexer.FALLBACK, lexer.JOIN_KW

-- parse.y's precedence, lowest first (%left / %right lines 309-320).
-- The standard's string forms (std_call): TRIM's specifications and the functions that
-- have such forms.
local TRIM_SPEC = { LEADING = "ltrim", TRAILING = "rtrim", BOTH = "trim" }
-- The functions with SQL/JSON's syntax (parsejson.lua).
local JSON_NAMES = {
  json = true,
  json_array = true,
  json_exists = true,
  json_query = true,
  json_value = true,
  json_arrayagg = true,
  json_object = true,
  json_objectagg = true,
  json_scalar = true,
  json_serialize = true,
  xmlcomment = "xml", -- (parsexml.lua)
  xmlconcat = "xml",
  xmldocument = "xml",
  xmlcast = "xml",
  xmlelement = "xml",
  xmlexists = "xml",
  xmlforest = "xml",
  xmlparse = "xml",
  xmlpi = "xml",
  xmlquery = "xml",
  xmlserialize = "xml",
  xmltext = "xml",
  xmlvalidate = "xml",
  cursor_to_xml = "xml",
  cursor_to_xmlschema = "xml",
  database_to_xml = "xml",
  database_to_xml_and_xmlschema = "xml",
  database_to_xmlschema = "xml",
  query_to_xml = "xml",
  query_to_xml_and_xmlschema = "xml",
  query_to_xmlschema = "xml",
  schema_to_xml = "xml",
  schema_to_xml_and_xmlschema = "xml",
  schema_to_xmlschema = "xml",
  table_to_xml = "xml",
  table_to_xml_and_xmlschema = "xml",
  table_to_xmlschema = "xml",
}
local STD_NAMES = {
  substring = true,
  trim = true,
  position = true,
  overlay = true,
  extract = true,
  char_length = true,
  character_length = true,
  normalize = true,
  row_number = true,
  value_of = true,
  translate = true,
  convert = true,
}
-- The functions of regular expressions, and what may follow the text in each.
local REGEX_NAMES = {
  occurrences_regex = {},
  position_regex = { OCCURRENCE = true, GROUP = true },
  substring_regex = { OCCURRENCE = true, GROUP = true },
  translate_regex = { WITH = true, OCCURRENCE = true },
}
for name in pairs(REGEX_NAMES) do
  STD_NAMES[name] = true
end
-- The rows a nested window function may name (T619), by a key no name is.
REGEX_NAMES[" markers"] = {
  BEGIN_PARTITION = true,
  BEGIN_FRAME = true,
  CURRENT_ROW = true,
  FRAME_ROW = true,
  END_FRAME = true,
  END_PARTITION = true,
}

-- An INTERVAL's fields in their order (interval_fields), and the words of typed literals
-- (typed_literal).
local INTERVAL_FIELDS = { YEAR = 1, MONTH = 2, DAY = 3, HOUR = 4, MINUTE = 5, SECOND = 6 }
local TYPED = {
  DATE = true,
  TIME = true,
  TIMETZ = true,
  TIMESTAMP = true,
  TIMESTAMPTZ = true,
  INTERVAL = true,
  XML = true,
}

local PREC = {
  OR = 1,
  AND = 2,
  NOT = 3,
  EQ = 4, -- IS MATCH LIKE_KW BETWEEN IN ISNULL NOTNULL NE EQ
  CMP = 5, -- GT LE LT GE
  ESCAPE = 6,
  BIT = 7, -- BITAND BITOR LSHIFT RSHIFT
  ADD = 8,
  MUL = 9,
  CONCAT = 10, -- CONCAT PTR
  COLLATE = 11,
  UNARY = 12, -- BITNOT, unary + -
}

local FRAME = { RANGE = "range", ROWS = "rows", GROUPS = "groups" } -- a window frame's units

-- The aggregates that take WITHIN GROUP (func.c: SQLITE_SELFORDER1).
local ORDERED_SET =
  { median = true, percentile = true, percentile_cont = true, percentile_disc = true }

local BINARY = {
  ["="] = { PREC.EQ, "=" },
  ["=="] = { PREC.EQ, "=" },
  ["!="] = { PREC.EQ, "!=" },
  ["<>"] = { PREC.EQ, "!=" },
  ["<"] = { PREC.CMP, "<" },
  ["<="] = { PREC.CMP, "<=" },
  [">"] = { PREC.CMP, ">" },
  [">="] = { PREC.CMP, ">=" },
  ["+"] = { PREC.ADD, "+" },
  ["-"] = { PREC.ADD, "-" },
  ["*"] = { PREC.MUL, "*" },
  ["/"] = { PREC.MUL, "/" },
  ["%"] = { PREC.MUL, "%" },
  ["||"] = { PREC.CONCAT, "||" },
  ["->"] = { PREC.CONCAT, "->" },
  ["->>"] = { PREC.CONCAT, "->>" },
}
local BITWISE = { ["&"] = true, ["|"] = true, ["<<"] = true, [">>"] = true }

local LIKE_KW = { LIKE = true, GLOB = true, REGEXP = true, MATCH = true }

-- parse.y orconf / resolvetype: OR ROLLBACK | ABORT | FAIL | IGNORE | REPLACE.
local ALGORITHMS = { ROLLBACK = true, ABORT = true, FAIL = true, IGNORE = true, REPLACE = true }

-- The keywords that may follow a FROM term (parse.y seltablist and what ends a FROM).
local FROM_FOLLOW = {}
for kw in
  ([[WHERE GROUP HAVING WINDOW ORDER LIMIT UNION INTERSECT EXCEPT JOIN NATURAL LEFT
RIGHT FULL INNER CROSS OUTER ON USING RETURNING]]):gmatch("%S+")
do
  FROM_FOLLOW[kw] = true
end

-- Statements recognized and refused, by the keyword that starts them.
local UNSUPPORTED_STATEMENTS = { EXPLAIN = "EXPLAIN without QUERY PLAN" }

-- Flagging (F812): the tokens that are not the standard's SQL wherever they are (keywords
-- not taken as names), by what the warning calls them.
local NONSTANDARD_OPS = {
  ["=="] = "==",
  ["!="] = "!=",
  ["%"] = "% (as MOD)",
  ["<<"] = "bitwise operators",
  [">>"] = "bitwise operators",
  ["&"] = "bitwise operators",
  ["|"] = "bitwise operators",
  ["~"] = "bitwise operators",
  ["->"] = "-> and ->>",
  ["->>"] = "-> and ->>",
}
local NONSTANDARD_KEYWORDS = {
  LIMIT = "LIMIT",
  GLOB = "GLOB",
  REGEXP = "REGEXP",
  MATCH = "MATCH",
  ISNULL = "ISNULL",
  NOTNULL = "NOTNULL",
  PRAGMA = "PRAGMA",
  ATTACH = "ATTACH",
  DETACH = "DETACH",
  DATABASE = "DATABASE",
  VACUUM = "VACUUM",
  REINDEX = "REINDEX",
  ANALYZE = "ANALYZE",
  EXPLAIN = "EXPLAIN",
  INDEX = "CREATE / DROP INDEX",
  INDEXED = "INDEXED BY / NOT INDEXED",
  AUTOINCREMENT = "AUTOINCREMENT",
  CONFLICT = "ON CONFLICT",
  IGNORE = "OR IGNORE",
  ABORT = "OR ABORT",
  FAIL = "OR FAIL",
  REPLACE = "REPLACE",
  RETURNING = "RETURNING",
  IF = "IF [NOT] EXISTS",
  TEMP = "TEMP",
  TEMPORARY = "TEMPORARY",
  MATERIALIZED = "MATERIALIZED",
  RAISE = "RAISE",
  VIRTUAL = "VIRTUAL",
}
local NONSTANDARD_QUOTES = { ["`"] = "`quoted` names", ["["] = "[quoted] names" }
-- What the standard's trigger runs (as a procedure's body: routine.lua IN_PROCEDURE).
local TRIGGERED =
  { insert = true, update = true, delete = true, merge = true, select = true, call = true }
-- what IS may be followed by in the standard: IS [NOT] TRUE | FALSE | UNKNOWN | JSON
local BOOL_NAMES = { ["true"] = true, ["false"] = true, unknown = true, json = true }

-- Whether METHOD, INSTANCE | STATIC | CONSTRUCTOR METHOD or SPECIFIC METHOD is at the token t, u
-- the next one (parsetype.lua).
M.METHOD_KINDS = { INSTANCE = true, STATIC = true, CONSTRUCTOR = true }
function M.method_at(t, u)
  local function word(x)
    return x.type == "id" and not x.quoted and x.value:upper() or nil
  end
  local w = word(t)
  return w == "METHOD" or (M.METHOD_KINDS[w] or w == "SPECIFIC") and word(u) == "METHOD" or false
end

-- What may have a subscript: x[1] is an element of an array, or x with the alias "1".
M.SUBSCRIPTED = {
  column = true,
  call = true,
  cast = true,
  case = true,
  param = true,
  routine_param = true,
  subquery = true,
  array = true,
  element = true,
  field = true,
  vector = true,
}

-- The words an operator or a predicate of multisets starts with (parsemultiset.lua), or after NOT.
M.MULTISET_WORDS = { MULTISET = true, MEMBER = true, SUBMULTISET = true }

-- The first words of cursors' statements and dynamic SQL's (parsedynamic.lua).
local DYNAMIC_NAME = { string = true, variable = true } -- an extended name's token
local DYNAMIC = {}
for w in
  ([[DECLARE OPEN FETCH MOVE CLOSE ALLOCATE PREPARE EXECUTE DEALLOCATE DESCRIBE]]):gmatch("%a+")
do
  DYNAMIC[w] = true
end

-- Whether token k is [SQL] DESCRIPTOR.
local function is_descriptor(is_word, k)
  return is_word("DESCRIPTOR", k) or is_word("SQL", k) and is_word("DESCRIPTOR", k + 1)
end

-- A statement without its table is a positioned one (9075-2 20.23, 20.25).
local function positioned(s, syntax)
  if not s.table and not (s.where and s.where.kind == "current_of") then
    syntax()
  end
  return s
end

-- A parser: its functions, made once for many texts, and the state they share, which the
-- function it returns resets for each text. A variable that a text changes is reset there; one
-- of a later parser's (parsexml.lua, parsepattern.lua) in that one's reset().
local function new_parser()
  local sql, file, dynamic ---@type string, string, boolean?
  local toks ---@type table[]
  local i = 1
  local nvar, varnames = 0, {}
  -- parsing a trigger's body: true SQLite's (parse.y trigger_cmd), "standard" the standard's
  local in_trigger = false ---@type boolean | "standard"
  local in_portion = false -- in the FROM of FOR PORTION OF, which a TO ends

  local function peek(k)
    return toks[i + (k or 0)]
  end

  -- Flagging (the standard's F812): what of the statement is not the standard's SQL, as
  -- labels in order (s.nonstandard); the tokens that say so alone are found after it is
  -- parsed (NONSTANDARD_TOKENS), the rest where the grammar takes them.
  local flags
  local function nonstd(label)
    if flags and not flags[label] then
      flags[label] = true
      flags[#flags + 1] = label
    end
  end

  local function fail_at(t, code, msg, ...)
    E.raise_at(code, { file = file, line = t.line, col = t.col }, msg, ...)
  end

  local function near(t)
    if t.type == "eof" then
      return "incomplete input"
    elseif t.type == "colon" then
      return "unrecognized token: :"
    end
    return ('near "%s": syntax error'):format(sql:sub(t.pos, t.stop))
  end

  local function syntax(t)
    t = t or peek()
    fail_at(t, "SYNTAX", near(t))
  end

  local function unsupported(t, what)
    fail_at(t, "UNSUPPORTED", "%s is not supported", what)
  end

  -- GRANT, REVOKE and roles, at t: a privilege that whoever opens the files goes around would
  -- only seem to protect them.
  local function no_privileges(t, what)
    local why = "%s is not supported: the permissions of a database are those of its files"
    fail_at(t, "UNSUPPORTED", why, what)
  end

  local function is_kw(word, k)
    local t = peek(k)
    return t.type == "keyword" and t.value == word
  end

  local function is_op(op, k)
    local t = peek(k)
    return t.type == "op" and t.value == op
  end

  local function accept_kw(word)
    if is_kw(word) then
      i = i + 1
      return true
    end
    return false
  end

  local function accept_op(op)
    if is_op(op) then
      i = i + 1
      return true
    end
    return false
  end

  local function expect_kw(word)
    if not accept_kw(word) then
      syntax()
    end
  end

  local function expect_op(op)
    if not accept_op(op) then
      syntax()
    end
  end

  -- A word: an unquoted identifier or a keyword, upper-cased; where the grammar has words
  -- that are not SQLite's keywords (ISOLATION LEVEL, FETCH NEXT ... ONLY, ...).
  local function is_word(w, k)
    local t = peek(k)
    return ((t.type == "id" and not t.quoted) or t.type == "keyword") and t.value:upper() == w
  end

  -- After IS: [NFC | NFD | NFKC | NFKD] NORMALIZED read, the form; nil, nothing read, for other
  -- words (a column may be named nfc, or "normalized").
  local function normal_form()
    if is_word("NORMALIZED") then
      i = i + 1
      return "nfc"
    end
    local t = peek()
    local form = t.type == "id" and is_word("NORMALIZED", 1) and t.value:lower()
    if form and require("flatql.normalize").FORMS[form] then
      i = i + 2
      return form
    end
  end

  local function word()
    local t = peek()
    if (t.type == "id" and not t.quoted) or t.type == "keyword" then
      i = i + 1
      return t.value:upper()
    end
    syntax(t)
  end

  local function accept_word(w)
    if is_word(w) then
      i = i + 1
      return true
    end
    return false
  end

  local function expect_word(w)
    if not accept_word(w) then
      syntax()
    end
  end

  -- A name: an identifier, a %fallback keyword, a JOIN_KW (parse.y: nm ::= idj | STRING),
  -- and a string where `strings` allows it.
  local function is_name(k, strings)
    local t = peek(k)
    if t.type == "id" then
      return true
    elseif t.type == "keyword" then
      return FALLBACK[t.value] or JOIN_KW[t.value] or false
    end
    return strings and t.type == "string" or false
  end

  local function name(strings)
    local t = peek()
    if not is_name(0, strings) then
      syntax(t)
    end
    i = i + 1
    if t.type == "keyword" then
      t.named = true -- not flagged as its keyword
      return sql:sub(t.pos, t.stop), nil, t -- a keyword as a name keeps its spelling
    end
    return t.value, t.quoted, t
  end

  -- INDEXED BY name | NOT INDEXED after a table (parse.y indexed_opt), into t.
  local function indexed(t)
    if accept_kw("INDEXED") then
      expect_kw("BY")
      t.indexed_by = name()
    elseif is_kw("NOT") and is_kw("INDEXED", 1) then
      expect_kw("NOT")
      expect_kw("INDEXED")
      t.not_indexed = true
    end
  end

  -- A name's catalog, given as text (the standard's F651): there is one, flatql.
  local function in_catalog(cat, t)
    if cat:lower() ~= "flatql" then
      fail_at(t, "ERROR", 'cross-database references are not implemented: "%s"', cat)
    end
  end

  -- [catalog.][schema.]name; then the name's token and the schema's (where ALTER TABLE ...
  -- RENAME finds them).
  -- one: in one text, "c" or "db.c", as a collation's is kept (catalog.lua type_parts).
  ---@param one boolean?
  ---@return any, any, any, any
  local function qualified(one)
    local a, _, ta = name(true)
    if accept_op(".") then
      local b, _, tb = name(true)
      if is_op(".") and is_name(1, true) then
        i = i + 1
        in_catalog(a, ta)
        local c, _, tc = name(true)
        if one then
          return b .. "." .. c, tb
        end
        return b, c, tc, tb
      end
      if one then
        return a .. "." .. b, ta
      end
      return a, b, tb, ta
    end
    if one then
      return a, ta
    end
    return nil, a, ta, nil
  end

  -- [catalog.]schema, of CREATE and DROP SCHEMA.
  local function schema_name()
    local cat, s, _, t = qualified()
    if cat then
      in_catalog(cat, t)
    end
    return s
  end

  local parse_expr, parse_select, type_name, order_terms, group_by

  -- Whether a predicate's rest is next: a simple CASE's WHEN < 3, IS NULL, NOT IN (...).
  local CASE_CMP = { ["="] = true, ["=="] = true, ["<>"] = true, ["!="] = true }
  local function case_predicate()
    local t = peek()
    if t.type == "op" then
      local b = BINARY[t.value]
      return b ~= nil and (b[1] == PREC.CMP or CASE_CMP[t.value] == true)
    elseif t.type == "keyword" then
      local v = t.value
      if v == "NOT" then
        local n = peek(1)
        return n.type == "keyword"
            and (n.value == "IN" or n.value == "BETWEEN" or LIKE_KW[n.value] == true)
          or is_word("SIMILAR", 1)
          or is_word("LIKE_REGEX", 1)
      end
      return v == "IS"
        or v == "IN"
        or v == "BETWEEN"
        or v == "ISNULL"
        or v == "NOTNULL"
        or LIKE_KW[v] == true
    end
    return (is_word("SIMILAR") and is_kw("TO", 1)) or is_word("LIKE_REGEX")
  end

  -- A number (9075-2 5.3): with an exponent a REAL, else exact: an INTEGER, or a decimal when it
  -- has a point or is beyond the integers.
  local function literal_number(t)
    local text = t.value
    if t.type == "float" then
      return not text:find("[eE]") and T.decimal(text) or T.real(assert(tonumber(text)))
    end
    local base = ({ ["0x"] = 16, ["0o"] = 8, ["0b"] = 2 })[text:sub(1, 2):lower()]
    if base then
      -- (0o and 0b: the standard's T661, PostgreSQL's)
      local digits = text:sub(3):gsub("^0+", "")
      local v = tonumber(digits ~= "" and digits or "0", base)
      if #digits > 56 or v > T.MAXINT then
        local what = base == 16 and "hex" or base == 8 and "octal" or "binary"
        fail_at(t, "SYNTAX", "%s literal too big: %s", what, text) -- expr.c codeInteger
      end
      return v
    end
    local digits = text:gsub("^0+", "")
    local v = tonumber(digits ~= "" and digits or "0")
    if #digits > 16 or v > T.MAXINT then
      return assert(T.decimal(digits))
    end
    return v
  end

  local function variable(t)
    local z = t.value
    if t.bad then
      fail_at(t, "SYNTAX", "unrecognized token: %s", t.bad)
    end
    local index
    if z == "?" then
      nvar = nvar + 1
      index = nvar
    elseif z:sub(1, 1) == "?" then
      index = tonumber(z:sub(2))
      if not index or index < 1 or index > 32766 then
        fail_at(t, "RANGE", "variable number must be between ?1 and ?32766")
      end
      ---@cast index integer
      if index > nvar then
        nvar = index
      end
    else
      index = varnames[z]
      if not index then
        nvar = nvar + 1
        index = nvar
        varnames[z] = index
      end
    end
    return { kind = "param", name = z, index = index }
  end

  local function expr_list(stop)
    local list = {}
    if is_op(stop) then
      return list
    end
    repeat
      list[#list + 1] = parse_expr()
    until not accept_op(",")
    return list
  end

  local later_parsers -- below

  local built = {} -- the later parsers, by kind; tables: arguments may be tables

  -- The arguments of a routine's call: expr, ..., then the named ones (the standard's
  -- T521, T524), name => expr, ...; and their names, { [place] = name }, or nil. One may be
  -- x AS t, x as a value of the structured type t (S023, 10.4).
  -- tables: a function's in FROM, which may be tables (parseptf.lua).
  local function arguments(tables)
    local list, names, seen = {}, nil, {}
    local around = built.tables -- (a call may be a table argument: its own may be tables)
    tables = tables or around
    if is_op(")") then
      return list, nil
    end
    built.tables = tables
    repeat
      local t, eq = peek(), peek(1)
      if is_name() and is_op("=", 1) and is_op(">", 2) and peek(2).pos == eq.pos + 1 then
        local n = name(true)
        if seen[n:lower()] then
          fail_at(t, "ERROR", 'argument name "%s" used more than once', n) -- parse_func.c
        end
        i = i + 2
        seen[n:lower()], names = true, names or {}
        names[#list + 1] = n
      elseif names then
        fail_at(t, "ERROR", "positional argument cannot follow named argument")
      end
      local x = tables
          and (is_kw("TABLE") or is_word("DESCRIPTOR"))
          and later_parsers("ptf").argument()
        or parse_expr()
      if tables and x.kind == "call" and not is_op(",") and not is_op(")") then
        x = later_parsers("ptf").after(x, t)
      end
      list[#list + 1] = is_kw("AS") and later_parsers("type").as_type(x, t) or x
    until not accept_op(",")
    if tables and is_word("COPARTITION") and later_parsers("ptf").copartition_next() then
      list.copartition = later_parsers("ptf").copartition()
    end
    built.tables = around
    return list, names
  end

  -- The standard's <drop behavior>: CASCADE (true) or RESTRICT, the default (nil).
  local function drop_behavior()
    if accept_kw("CASCADE") then
      return true
    end
    accept_kw("RESTRICT")
    return nil
  end

  -- NULLS [NOT] DISTINCT (the standard's F292, <unique null treatment>) of a UNIQUE: true
  -- when NOT, nil when DISTINCT (the default) or not written.
  local function null_treatment()
    if is_kw("NULLS") and (is_kw("DISTINCT", 1) or is_kw("NOT", 1)) then
      i = i + 1
      local nulls = accept_kw("NOT") or nil
      expect_kw("DISTINCT")
      return nulls
    end
    return nil
  end

  -- Whether a query starts at offset k: SELECT, VALUES, WITH, or TABLE name (F661).
  local function query_start(k)
    return is_kw("SELECT", k)
      or is_kw("VALUES", k)
      or is_kw("WITH", k)
      or is_kw("TABLE", k) and not is_op("(", (k or 0) + 1) -- (TABLE(SELECT ...): a value)
  end

  -- Whether <XML lexically scoped options> (9075-14 11.3) start at offset k: XMLNAMESPACES('uri'
  -- ... or XMLBINARY HEX, not a table of WITH of that name.
  local function xml_options(k)
    if is_word("XMLBINARY", k) then
      return is_kw("USING", k + 1) or is_word("HEX", k + 1) or is_word("BASE64", k + 1)
    end
    return is_word("XMLNAMESPACES", k)
      and is_op("(", k + 1)
      and (
        peek(k + 2).type == "string"
        or is_kw("DEFAULT", k + 2)
        or (is_kw("NO", k + 2) or is_word("NO", k + 2)) and is_kw("DEFAULT", k + 3)
      )
  end

  -- An expression, WITH <XML lexically scoped options> before it perhaps (CHECK, GENERATED).
  local function xml_expr()
    if is_kw("WITH") and xml_options(1) then
      return later_parsers("xml").scoped(parse_expr)
    end
    return parse_expr()
  end

  -- A query that a WITH [NO] DATA may follow (CREATE TABLE / MATERIALIZED VIEW ... AS): the
  -- trailing WITH hidden while it is read, where SQLite would take WITH for an alias
  -- (parse.y %fallback ID). The query and its first token.
  local function query_before_data()
    local e = i
    while toks[e].type ~= "eof" and not (toks[e].type == "op" and toks[e].value == ";") do
      e = e + 1
    end
    local w = e - 2
    if toks[w] and toks[w].type == "keyword" and toks[w].value == "NO" then
      w = w - 1
    end
    local hidden
    if w > i and is_kw("WITH", w - i) and is_word("DATA", e - 1 - i) then
      hidden = toks[w]
      toks[w] = {
        type = "eof",
        value = "",
        pos = hidden.pos,
        stop = hidden.stop,
        line = hidden.line,
        col = hidden.col,
      }
    end
    local from = peek()
    local ok, sel = pcall(parse_select)
    if hidden then
      toks[w] = hidden
    end
    if not ok then
      error(sel, 0)
    end
    return sel, from
  end

  -- Whether the tokens from offset k are "(" ... "(" before SELECT, VALUES or WITH: a query
  -- in parentheses, or an expression or a FROM term starting with one.
  local function paren_query(k)
    while is_op("(", k) do
      k = k + 1
    end
    return k > 0 and query_start(k)
  end

  -- Where the parser is: the token and the parameters' numbering; what restores it, for tokens
  -- that are read again.
  local function bookmark()
    local at, n, names = i, nvar, {}
    for k, v in pairs(varnames) do
      names[k] = v
    end
    return function()
      i, nvar, varnames = at, n, names
    end
  end

  -- At "(": a query in parentheses, read as one when it is and ")" follows, else nil and
  -- nothing read (an expression or a FROM term in parentheses that starts with a query).
  -- A place tried in vain is not tried again, so that nesting stays linear.
  local not_query = {}
  local function try_paren_query()
    if not paren_query(0) or not_query[i] then
      return nil
    end
    local from, back = i, bookmark()
    local ok, q = pcall(function()
      expect_op("(")
      local q = parse_select()
      expect_op(")")
      return q
    end)
    if ok then
      return q
    end
    back()
    not_query[from] = true
    return nil
  end

  -- An INSERT's VALUES item or a SET's value: an expression, or DEFAULT, the column's
  -- default (the standard's <contextually typed value specification>, F221), when it is
  -- the whole item.
  local function value_or_default()
    if is_kw("DEFAULT") then
      local t = peek()
      i = i + 1
      if
        not (peek().type == "eof" or is_op(",") or is_op(")") or is_op(";") or is_kw("WHERE"))
        and not (
          is_kw("FROM")
          or is_kw("RETURNING")
          or is_kw("ORDER")
          or is_kw("LIMIT")
          or is_kw("WHEN")
        )
      then
        syntax(t) -- DEFAULT in an expression
      end
      return { kind = "default" }
    end
    local e = parse_expr()
    e.assigned = true -- (an ARRAY[] here is of its column's type: planner.lua)
    return e
  end

  local function values_list(stop)
    local list = {}
    if is_op(stop) then
      return list
    end
    repeat
      list[#list + 1] = value_or_default()
    until not accept_op(",")
    return list
  end

  -- A frame boundary (parse.y frame_bound_s, frame_bound_e): UNBOUNDED PRECEDING (a start)
  -- or FOLLOWING (an end), CURRENT ROW, expr PRECEDING | FOLLOWING.
  local function frame_bound(start)
    if is_kw("UNBOUNDED") then
      i = i + 1
      expect_kw(start and "PRECEDING" or "FOLLOWING")
      return { kind = "unbounded" }
    elseif is_kw("CURRENT") and is_kw("ROW", 1) then
      i = i + 2
      return { kind = "current" }
    end
    local e = parse_expr()
    if accept_kw("PRECEDING") then
      return { kind = "preceding", expr = e }
    end
    expect_kw("FOLLOWING")
    return { kind = "following", expr = e }
  end

  -- A window (parse.y window): [base] [PARTITION BY exprs] [ORDER BY terms] [frame]. A
  -- frame is ROWS | RANGE | GROUPS, a start or BETWEEN start AND end (the end CURRENT ROW
  -- by default), [EXCLUDE NO OTHERS | CURRENT ROW | GROUP | TIES]; without one, the frame
  -- is RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW (implicit: a window based on this
  -- one may give its own). With [MEASURES ...] before the frame and a row pattern after it, the
  -- standard's R020 (parsepattern.lua).
  local function window_frame()
    local t = peek()
    if t.type ~= "keyword" or not FRAME[t.value] then
      return nil
    end
    i = i + 1
    local f = { type = FRAME[t.value] }
    if accept_kw("BETWEEN") then
      f.start = frame_bound(true)
      expect_kw("AND")
      f.finish = frame_bound(false)
    else
      f.start = frame_bound(true)
      f.finish = { kind = "current" }
    end
    if accept_kw("EXCLUDE") then
      if accept_kw("NO") then
        expect_kw("OTHERS")
        f.exclude = "no others"
      elseif accept_kw("CURRENT") then
        expect_kw("ROW")
        f.exclude = "current row"
      elseif accept_kw("GROUP") then
        f.exclude = "group"
      else
        expect_kw("TIES")
        f.exclude = "ties"
      end
    end
    -- A start may not come after the end in UNBOUNDED PRECEDING, n PRECEDING, CURRENT
    -- ROW, n FOLLOWING, UNBOUNDED FOLLOWING (window.c sqlite3WindowAlloc).
    local s, e = f.start.kind, f.finish.kind
    if
      (s == "current" and e == "preceding")
      or (s == "following" and (e == "preceding" or e == "current"))
    then
      fail_at(t, "ERROR", "unsupported frame specification")
    end
    return f
  end

  local function window_spec()
    local w = {}
    local t = peek()
    local measures = is_word("MEASURES")
      and not (is_op(")", 1) or is_kw("PARTITION", 1) or is_kw("ORDER", 1))
      and not (peek(1).type == "keyword" and FRAME[peek(1).value])
    if
      is_name()
      and not measures
      and not (t.type == "keyword" and (t.value == "PARTITION" or FRAME[t.value]))
    then
      w.base = (name())
    end
    if accept_kw("PARTITION") then
      expect_kw("BY")
      w.partition = {}
      repeat
        w.partition[#w.partition + 1] = parse_expr()
      until not accept_op(",")
    end
    if accept_kw("ORDER") then
      expect_kw("BY")
      w.order_by = order_terms()
    end
    local frame = window_frame
    if is_word("MEASURES") then
      w.match, w.frame = later_parsers("pattern").window(frame)
      return w
    end
    w.frame = frame()
    if w.frame and is_name() then
      w.match = later_parsers("pattern").window(function()
        return w.frame
      end)
    end
    return w
  end

  -- Functions made at a parse's first use of them, not at every parse (each parse makes the
  -- closures of M.parse again, each finding its upvalues): SQL/MED's statements' (no kind),
  -- the standard's string forms' ("std"), MERGE's ("merge"), typed literals' ("typed").
  -- Below.
  local parse_statement -- (a routine's BEGIN ATOMIC body has statements)

  -- A function call after its name: f(args), f(DISTINCT x), count(*), then FILTER (WHERE
  -- e) and OVER (window) | OVER name.
  local function call(fname, t, schema)
    expect_op("(")
    if schema then
      local node = { kind = "call", schema = schema, name = fname, tok = t }
      node.args, node.arg_names = arguments()
      node.distinct, node.star = false, false
      expect_op(")")
      return node
    elseif STD_NAMES[fname:lower()] then
      local std = later_parsers("std")(fname, t)
      if std then
        return std
      end
    end
    local node = { kind = "call", name = fname, args = {}, distinct = false, star = false }
    node.tok = t
    local made, returning, tytok
    local sort = JSON_NAMES[fname:lower()]
    if sort then
      sort = sort == "xml" and sort or "json"
      made, returning, tytok = later_parsers(sort).call(fname, t)
      if made and not returning then
        return made
      end
    end
    if made then
      node = made
      node.tok = t.semantics and t or nil
      i = i - 1 -- its ")", read below
    elseif accept_op("*") then
      node.star = true
    else
      if accept_kw("DISTINCT") then
        node.distinct = true
      else
        accept_kw("ALL")
      end
      node.args, node.arg_names = arguments()
      if fname:lower() == "listagg" and is_kw("ON") and is_word("OVERFLOW", 1) then
        -- LISTAGG's ON OVERFLOW ERROR (T625): no length limit to overflow.
        local o = peek()
        i = i + 2
        if not accept_word("ERROR") then
          unsupported(o, "ON OVERFLOW TRUNCATE")
        end
      end
      if accept_kw("ORDER") then
        expect_kw("BY")
        node.order_by = order_terms()
      end
      if fname:lower() == "xmlagg" then
        later_parsers("xml").aggregate_options(node)
      end
    end
    expect_op(")")
    t.plain_call = t.semantics -- (parsepattern.lua: RUNNING, FINAL)
    if fname:lower() == "listagg" and not node.order_by and is_kw("WITHIN") then
      -- LISTAGG(x, sep) WITHIN GROUP (ORDER BY ...) (T625): the aggregate's ORDER BY.
      i = i + 1
      expect_kw("GROUP")
      expect_op("(")
      expect_kw("ORDER")
      expect_kw("BY")
      node.order_by = order_terms()
      expect_op(")")
    elseif not node.star and not node.order_by and is_kw("WITHIN") then
      -- f(P) WITHIN GROUP (ORDER BY y) is f(y, P) (parse.y, SQLite's
      -- SQLITE_ENABLE_ORDERED_SET_AGGREGATES sqlite3ExprAddOrderedsetFunction), for the
      -- aggregates that order their values themselves (SQLITE_SELFORDER1). DESC (the
      -- standard's, T612) is an option of theirs; NULLS FIRST / LAST change nothing, since
      -- they skip NULLs.
      local w = peek()
      i = i + 1
      expect_kw("GROUP")
      expect_op("(")
      expect_kw("ORDER")
      expect_kw("BY")
      local terms = order_terms()
      expect_op(")")
      local hypothetical = require("flatql.hypothetical")
      local ranks = hypothetical.has(fname:lower())
      if ranks then
        if node.distinct then
          fail_at(w, "ERROR", "DISTINCT is not allowed in %s()", fname:upper())
        elseif #node.args ~= #terms then
          fail_at(w, "ERROR", "%s() WITHIN GROUP takes a value for each ORDER BY term", fname)
        end
        node.name = fname .. hypothetical.SUFFIX
        node.opts = { terms = {} }
        for k, term in ipairs(terms) do
          node.args[#terms + k] = term.expr
          node.opts.terms[k] = { desc = term.desc == true, nulls = term.nulls }
        end
      elseif not ORDERED_SET[fname:lower()] then
        fail_at(w, "ERROR", "%s() is not an ordered-set aggregate", fname)
      elseif node.distinct then
        fail_at(w, "ERROR", "DISTINCT not allowed on ordered-set aggregate %s()", fname)
      elseif #terms > 1 then
        fail_at(w, "ERROR", "%s() takes one ORDER BY term", fname)
      end
      if not ranks then
        table.insert(node.args, 1, terms[1].expr)
        node.opts = terms[1].desc and { desc = true } or nil
      end
    end
    if accept_kw("FILTER") then
      expect_op("(")
      expect_kw("WHERE")
      node.filter = parse_expr()
      expect_op(")")
    end
    -- nth_value's FROM FIRST | LAST (T618), a window function's RESPECT | IGNORE NULLS
    -- (T616, T618): before OVER, so that a FROM clause after a call stays one.
    local function then_over(k)
      return is_kw("OVER", k)
        or ((is_word("RESPECT", k) or is_kw("IGNORE", k)) and is_kw("NULLS", k + 1))
    end
    if is_kw("FROM") and (is_kw("FIRST", 1) or is_word("LAST", 1)) and then_over(2) then
      i = i + 1
      node.from_last = word() == "LAST" or nil
      node.from_first = not node.from_last or nil
    end
    if (is_word("RESPECT") or is_kw("IGNORE")) and is_kw("NULLS", 1) and is_kw("OVER", 2) then
      node.ignore_nulls = is_kw("IGNORE") or nil
      node.null_treatment = true
      i = i + 2
    end
    if accept_kw("OVER") then
      if accept_op("(") then
        node.over = window_spec()
        expect_op(")")
      else
        node.over = { name = (name()) }
      end
      -- window.c sqlite3WindowAttach, expr.c sqlite3ExprAddFunctionOrderBy
      if node.order_by then
        fail_at(t, "ERROR", "ORDER BY may not be used with non-aggregate %s()", fname)
      end
    end
    node.line, node.col = t.line, t.col
    if type(returning) == "string" then
      return later_parsers(sort).returned(node, returning, tytok)
    end
    return node
  end

  -- What a [...] token t has in its brackets, read by fn as the parser reads anything else, all
  -- of it; nil when it is not that: then the token is SQLite's [name].
  local function bracketed(t, fn)
    local outer, at = toks, i
    toks, i = lexer.tokenize(sql, file, t), 1
    local ok, r = pcall(fn)
    ok = ok and peek().type == "eof"
    toks, i = outer, at
    return ok and r or nil
  end

  -- Whether [1], [0, 2 to last] or [*] is next: subscripts of the simplified accessor
  -- (t.j.a[1]), which the lexer reads as a name in SQLite's brackets. With of, such a token:
  -- the expression in it, or nil.
  local function subscript(of)
    if of then
      return bracketed(of, parse_expr)
    end
    local t = peek()
    if t.quoted ~= "[" then
      return false
    end
    local rest = t.value:gsub("%a+", { last = "0", to = "," })
    return rest:find("[%d*]") ~= nil and not rest:find("[^%d%s,*+-]")
  end

  -- The elements of ARRAY[...].
  local function array_elements()
    return peek().type == "eof" and {} or expr_list("]")
  end

  local multiset_parsers -- parsemultiset.lua's functions, made at the first use (below)

  -- A primary expression or a prefix operator (parse.y: term, expr ::= ...).
  local function primary()
    local t = peek()
    local array = t.type == "id" and #t.value == 5 and not t.quoted and t.value:upper() == "ARRAY"
    if array and peek(1).quoted == "[" then
      -- ARRAY[x, ...] (the standard's S091, 9075-2 6.38)
      local b = peek(1)
      local list = bracketed(b, array_elements)
      if list then
        b.accessor = true -- (not flagged)
        i = i + 2
        return { kind = "array", list = list, line = t.line, col = t.col }
      end
    elseif array and is_op("(", 1) and paren_query(1) then
      -- ARRAY(SELECT ...) (the standard's S095)
      i = i + 1
      local e = primary()
      if e.kind ~= "subquery" then
        syntax(t)
      end
      e.array, e.line, e.col = true, t.line, t.col
      return e
    elseif
      t.type == "keyword" and (t.value == "SET" or t.value == "TABLE" and is_op("(", 1))
      or t.type == "id" and is_word("MULTISET")
    then
      local e = multiset_parsers().primary()
      if e then
        return e
      end
    end
    if is_word("NEXT") and is_word("VALUE", 1) and is_kw("FOR", 2) then
      -- NEXT VALUE FOR [db.]s (the standard's T176): nextval('[db.]s').
      i = i + 3
      local first = peek()
      qualified()
      return {
        kind = "call",
        name = "nextval",
        args = { { kind = "literal", value = sql:sub(first.pos, toks[i - 1].stop) } },
        distinct = false,
        star = false,
        syntax = "NEXT VALUE FOR",
        line = t.line,
        col = t.col,
      }
    end
    if t.type == "keyword" and t.value == "ROW" and is_op("(", 1) then
      -- ROW (x, ...) (the standard's F641, PostgreSQL's): a row value, of one too.
      i = i + 2
      local list = expr_list(")")
      expect_op(")")
      return { kind = "vector", list = list, line = t.line, col = t.col }
    end
    if t.type == "integer" or t.type == "float" then
      i = i + 1
      return { kind = "literal", value = literal_number(t) }
    elseif t.type == "string" then
      i = i + 1
      -- (names: of the session's character set, SET NAMES)
      return { kind = "literal", value = t.value, names = not t.national or nil }
    elseif t.type == "introducer" then -- _latin1'...' (F461)
      i = i + 2
      return {
        kind = "cast",
        expr = { kind = "literal", value = peek(-1).value },
        type = "text CHARACTER SET " .. t.value,
        introduced = t.value,
        itok = t,
        line = t.line,
        col = t.col,
      }
    elseif t.type == "blob" then
      i = i + 1
      return { kind = "literal", value = T.blob(t.value) }
    elseif t.type == "variable" then
      i = i + 1
      return variable(t)
    elseif t.type == "op" then
      if t.value == "(" then
        local q = is_op("(", 1) and try_paren_query() -- ((SELECT ...) UNION ...)
        if q then
          return { kind = "subquery", select = q, line = t.line, col = t.col }
        end
        i = i + 1
        if query_start() then
          local sub = parse_select()
          expect_op(")")
          return { kind = "subquery", select = sub, line = t.line, col = t.col }
        end
        local e = parse_expr()
        if accept_op(",") then
          -- A row value (parse.y: LP nexprlist COMMA expr RP).
          local list = { e }
          repeat
            list[#list + 1] = parse_expr()
          until not accept_op(",")
          expect_op(")")
          return { kind = "vector", list = list, line = t.line, col = t.col }
        elseif is_kw("AS") then -- (x AS t).m() (S023, 6.17)
          e = later_parsers("type").as_type(e, t)
          expect_op(")")
          if not is_op(".") then
            syntax()
          end
          return e
        end
        expect_op(")")
        local f = peek()
        if f.type == "id" and not f.quoted and INTERVAL_FIELDS[f.value:upper()] then
          return later_parsers("typed")(e) or e
        end
        return e
      elseif t.value == "-" or t.value == "+" then
        i = i + 1
        return { kind = "unary", op = t.value, expr = parse_expr(PREC.UNARY) }
      elseif t.value == "~" then
        i = i + 1
        return { kind = "unary", op = "~", expr = parse_expr(PREC.UNARY) }
      end
      syntax(t)
    elseif t.type == "keyword" then
      local kw = t.value
      if kw == "NULL" then
        i = i + 1
        return { kind = "literal", value = T.NULL }
      elseif kw == "NOT" then
        i = i + 1
        return { kind = "unary", op = "NOT", expr = parse_expr(PREC.NOT) }
      elseif kw == "CASE" then
        -- CASE [base] WHEN x THEN y ... [ELSE z] END (parse.y: CASE case_operand ...).
        i = i + 1
        local node = { kind = "case", whens = {}, line = t.line, col = t.col }
        if not is_kw("WHEN") then
          node.base = parse_expr()
        end
        expect_kw("WHEN")
        local extended = false
        repeat
          local w
          if node.base then
            -- The standard's WHEN operands (SQL:2023 6.12, F262 and F263): a list, each an
            -- expression or a predicate's rest after the CASE operand (< 3, IS NULL, IN ...).
            local ops = {}
            repeat
              if case_predicate() then
                ops[#ops + 1] = parse_expr(PREC.EQ, node.base)
              else
                ops[#ops + 1] =
                  { kind = "binary", op = "=", left = node.base, right = parse_expr() }
                ops[#ops].plain = true
              end
            until not accept_op(",")
            if #ops > 1 or not ops[1].plain then
              extended = true
            end
            w = ops
          else
            w = parse_expr()
          end
          expect_kw("THEN")
          node.whens[#node.whens + 1] = { when = w, ["then"] = parse_expr() }
        until not accept_kw("WHEN")
        if node.base then
          for _, wh in ipairs(node.whens) do
            if not extended then
              wh.when = wh.when[1].right -- CASE x WHEN y: x evaluated once (SQLite's)
            else
              -- the searched CASE it is equivalent to (6.12 SR 2): CO = W1 OR CO < W2 ...
              local c = wh.when[1]
              for k = 2, #wh.when do
                c = { kind = "binary", op = "OR", left = c, right = wh.when[k] }
              end
              wh.when = c
            end
          end
          if extended then
            node.base = nil
          end
        end
        if accept_kw("ELSE") then
          node["else"] = parse_expr()
        end
        expect_kw("END")
        return node
      elseif kw == "CAST" and is_op("(", 1) then
        i = i + 2
        local e = parse_expr()
        expect_kw("AS")
        local t0 = peek()
        local ty = type_name(function()
          return is_word("FORMAT") or is_kw("BY")
        end)
        if not ty then
          syntax(peek())
        end
        -- where the type's name is (a domain's renamed: domain.lua)
        local tytok = { pos = t0.pos, stop = toks[i - 1].stop, quoted = t0.quoted }
        local fmt
        if accept_word("FORMAT") then -- a datetime template (T839), a literal
          fmt = peek().type == "string" and peek().value or syntax()
          i = i + 1
        elseif is_kw("BY") then
          e = later_parsers("xml").passed(e, ty, t)
        end
        expect_op(")")
        local node = { kind = "cast", expr = e, type = ty, tytok = tytok, format = fmt }
        node.line, node.col = t.line, t.col
        return node
      elseif kw == "EXISTS" and is_op("(", 1) then
        i = i + 2
        local sub = parse_select()
        expect_op(")")
        return { kind = "exists", select = sub, line = t.line, col = t.col }
      elseif kw == "UNIQUE" and (is_op("(", 1) and query_start(2) or is_kw("NULLS", 1)) then
        -- UNIQUE [NULLS [NOT] DISTINCT] (query) (the standard's F291, F292): EXISTS's node,
        -- unique set.
        i = i + 1
        local nulls = null_treatment()
        expect_op("(")
        local sub = parse_select()
        expect_op(")")
        return {
          kind = "exists",
          unique = true,
          nulls_not_distinct = nulls,
          select = sub,
          line = t.line,
          col = t.col,
        }
      elseif kw == "RAISE" and is_op("(", 1) then
        -- RAISE(IGNORE) | RAISE(ROLLBACK | ABORT | FAIL, message) (parse.y)
        i = i + 2
        local e = { kind = "raise", line = t.line, col = t.col }
        if accept_kw("IGNORE") then
          e.action = "ignore"
        else
          local a = peek()
          if accept_kw("ROLLBACK") or accept_kw("ABORT") or accept_kw("FAIL") then
            e.action = a.value:lower()
          else
            syntax(a)
          end
          expect_op(",")
          e.message = parse_expr()
        end
        expect_op(")")
        return e
      elseif kw == "CURRENT_DATE" or kw == "CURRENT_TIME" or kw == "CURRENT_TIMESTAMP" then
        -- A call without arguments (parse.y TK_CTIME_KW), and so its column name is the
        -- keyword as written; a time's precision (p) is one (the standard's).
        i = i + 1
        local args = {}
        if kw ~= "CURRENT_DATE" and is_op("(") and peek(1).type == "integer" and is_op(")", 2) then
          args[1] = { kind = "literal", value = tonumber(peek(1).value) }
          i = i + 3
        end
        return { kind = "call", name = kw:lower(), args = args, line = t.line, col = t.col }
      end
    end
    if t.type == "id" and not t.quoted and TYPED[t.value:upper()] then
      local typed = later_parsers("typed")()
      if typed then
        return typed
      end
    end
    if is_word("COLLATION") and not t.quoted and is_kw("FOR", 1) and is_op("(", 2) then
      -- COLLATION FOR (x) (F693, 9075-2 6.4): collation.lua name
      i = i + 3
      local node = { kind = "call", name = "collation_for", args = { parse_expr() } }
      node.distinct, node.star, node.std, node.syntax = false, false, "collation_for", true
      expect_op(")")
      return node
    end
    if is_name(0, false) then
      local n1, q1, t1 = name(false)
      if is_op("(") then
        if #n1 == 5 and not q1 and n1:lower() == "treat" and later_parsers("type").treat_next() then
          return later_parsers("type").treat(t)
        end
        return call(n1, t)
      elseif #n1 == 3 and not q1 and n1:lower() == "new" and is_name(0, false) then
        i = i - 1
        if later_parsers("type").new_next() then
          return later_parsers("type").new_value()
        end
        i = i + 1
      elseif is_op("::") then
        return later_parsers("type").static(n1, t1, t)
      elseif #n1 == 32 and not q1 and n1:lower() == "current_transform_group_for_type" then
        return later_parsers("type").transform_group(t)
      end
      -- tok, ttok, stok: the tokens of the name, the table's and the schema's.
      if accept_op(".") then
        if is_op("*") then
          syntax(peek())
        end
        local n2, q2, t2 = name(true)
        if is_op("(") then
          local c = call(n2, t, n1) -- a function of a database's (sqlpath.lua)
          c.schema_tok = t1 -- or a method of the column's (structured.lua)
          return c
        elseif is_op("::") then
          return later_parsers("type").static(n1 .. "." .. n2, t1, t)
        elseif accept_op(".") then
          if n1:lower() == "flatql" and is_name(0, true) and is_op("(", 1) then
            return call(name(true), t, n2) -- with the catalog's name
          elseif is_op("*") or (is_name(0, true) and is_op("(", 1)) then
            i = i - 1 -- a.b.*, a.b.size(): into the JSON of the column b
            local base = { kind = "column", table = n1, name = n2, quoted = q2 }
            base.tok, base.ttok = t2, t1
            return later_parsers("json").accessor(base)
          end
          local n3, q3, t3 = name(true)
          if
            is_op(".")
            and is_name(1, true)
            and not is_op("(", 2)
            and n1:lower() == "flatql"
            and not (require("flatql.meta").def(n2) or require("flatql.catalog").system_def(n2))
          then
            -- flatql.s.t.c: the catalog's name first (a member of a column of flatql.t else)
            i = i + 1
            n1, t1, n2, t2 = n2, t2, n3, t3
            n3, q3, t3 = name(true)
          end
          local c = {
            kind = "column",
            schema = n1,
            table = n2,
            name = n3,
            quoted = q3,
            tok = t3,
            ttok = t2,
            stok = t1,
          }
          return (is_op(".") or subscript()) and later_parsers("json").accessor(c) or c
        end
        local c = { kind = "column", table = n1, name = n2, quoted = q2, tok = t2, ttok = t1 }
        return subscript() and later_parsers("json").accessor(c) or c
      end
      if is_word("OVER") and (is_op("(", 1) or is_name(1) and not is_kw("WINDOW", 1)) then
        -- m OVER w: a measure of the window's row pattern (R020)
        i = i + 1
        local m =
          { kind = "call", name = n1, std = "measure", args = {}, line = t.line, col = t.col }
        m.distinct, m.star = false, false
        if accept_op("(") then
          m.over = window_spec()
          expect_op(")")
        else
          m.over = { name = (name()) }
        end
        return m
      end
      return { kind = "column", name = n1, quoted = q1, line = t.line, col = t.col, tok = t1 }
    end
    syntax(t)
  end

  -- A primary expression and its subscripts: x[1], x[i + 1][2] (the standard's S091, 9075-2
  -- 6.24). SQLite's x [name] is x with an alias, which it stays when x is no array
  -- (planner.lua subscripted). And its fields: (x).a, f(x).a (T051, 6.15); its methods, (x).a()
  -- (S023, 6.17).
  local function prefix()
    local e = primary()
    while M.SUBSCRIPTED[e.kind] do
      local t = peek()
      while is_op(".") and is_name(1, true) do
        i = i + 1
        local n = name(true)
        if is_op("(") then
          e = later_parsers("type").method(e, n, t)
        else
          e = { kind = "field", expr = e, name = n, line = t.line, col = t.col }
        end
        t = peek()
      end
      if t.quoted ~= "[" then
        break
      end
      local index = bracketed(t, parse_expr)
      if not index then
        break
      end
      i = i + 1
      e = { kind = "element", expr = e, index = index, line = t.line, col = t.col }
      t.accessor, t.subscript = true, e
    end
    return e
  end

  -- Whether an expression is at the k-th token on, where a word before it may be an alias
  -- (SELECT a like_regex FROM t).
  local function operand(k)
    local t = peek(k)
    local ty = t.type
    if ty == "op" then
      return t.value == "("
    elseif ty == "keyword" then
      return t.value == "CASE"
        or t.value == "CAST"
        or t.value == "NULL"
        or t.value == "TABLE" and is_op("(", k + 1)
    end
    return ty == "string" or ty == "id" or ty == "variable"
  end

  local multiset_built
  function multiset_parsers()
    multiset_built = multiset_built
      or require("flatql.parsemultiset").new({
        peek = peek,
        is_kw = is_kw,
        is_word = is_word,
        is_op = is_op,
        expect_op = expect_op,
        parse_expr = parse_expr,
        bracketed = bracketed,
        array_elements = array_elements,
        operand = operand,
        query_start = query_start,
        paren_query = paren_query,
        primary = primary,
        syntax = syntax,
        fail_at = fail_at,
        PREC = PREC,
        advance = function(n)
          i = i + n
        end,
      })
    return multiset_built
  end

  -- x [NOT] IN ( list ) | ( select ) | [schema.]table
  local function in_list(left, negated)
    if not is_op("(") then
      local schema, tname, ntok, stok = qualified()
      if accept_op("(") then
        -- x IN f(args): x IN (SELECT * FROM f(args)) (parse.y, sqlite3SrcListFuncArgs)
        local args = is_op(")") and {} or expr_list(")")
        expect_op(")")
        local item = { schema = schema, name = tname, ntok = ntok, stok = stok, args = args }
        local sub = { kind = "select", distinct = false, columns = { { star = true } } }
        sub.from = { item }
        return { kind = "inlist", expr = left, select = sub, negated = negated }
      end
      return {
        kind = "inlist",
        expr = left,
        table = { schema = schema, name = tname, ntok = ntok, stok = stok },
        negated = negated,
      }
    end
    local q = is_op("(", 1) and try_paren_query() -- IN ((SELECT ...) UNION ...)
    if q then
      return { kind = "inlist", expr = left, select = q, negated = negated }
    end
    i = i + 1
    if query_start() then
      local sub = parse_select()
      expect_op(")")
      return { kind = "inlist", expr = left, select = sub, negated = negated }
    end
    local list = expr_list(")")
    expect_op(")")
    return { kind = "inlist", expr = left, list = list, negated = negated }
  end

  -- Infix and postfix operators of precedence >= min (Pratt); after left when it is given
  -- (a simple CASE's operand, before a WHEN's predicate).
  function parse_expr(min, left)
    min = min or 0
    left = left or prefix()
    while true do
      local t = peek()
      local v = t.value
      if t.type == "op" and BINARY[v] then
        local p, op = BINARY[v][1], BINARY[v][2]
        if p < min then
          break
        end
        i = i + 1
        local q = peek()
        if
          (p == PREC.EQ or p == PREC.CMP)
          and (is_kw("ALL") or is_word("ANY") or is_word("SOME"))
          and is_op("(", 1)
          and query_start(2)
        then
          -- x op ANY | SOME | ALL (subquery) (SQL-92 quantified comparison; PostgreSQL
          -- gram.y sub_type).
          i = i + 2
          local sub = parse_select()
          expect_op(")")
          left = {
            kind = "quantified",
            op = op,
            all = q.value:upper() == "ALL",
            left = left,
            select = sub,
            line = q.line,
            col = q.col,
          }
        else
          left = { kind = "binary", op = op, left = left, right = parse_expr(p + 1) }
        end
      elseif t.type == "op" and BITWISE[v] then
        if PREC.BIT < min then
          break
        end
        i = i + 1
        left = { kind = "binary", op = v, left = left, right = parse_expr(PREC.BIT + 1) }
      elseif
        t.type == "id"
        and not t.quoted
        and v:upper() == "AT"
        and ((is_word("TIME", 1) and is_word("ZONE", 2)) or is_word("LOCAL", 1))
      then
        -- x AT TIME ZONE zone, x AT LOCAL (PostgreSQL gram.y: timezone(zone, x)), binding
        -- below COLLATE and above every binary operator.
        if PREC.COLLATE < min then
          break
        end
        local args = { left }
        if is_word("LOCAL", 1) then
          i = i + 2
        else
          i = i + 3
          args[2] = parse_expr(PREC.COLLATE + 1)
        end
        left = {
          kind = "call",
          name = "timezone",
          args = args,
          distinct = false,
          star = false,
          std = "timezone",
          line = t.line,
          col = t.col,
        }
      elseif
        t.type == "id"
        and not t.quoted
        and v:upper() == "OVERLAPS"
        and left.kind == "vector"
        and is_op("(", 1)
      then
        -- (s1, e1) OVERLAPS (s2, e2) (F053; PostgreSQL gram.y: overlaps(s1, e1, s2, e2)), a
        -- predicate as IS binds.
        if PREC.EQ < min then
          break
        end
        i = i + 1
        local right = parse_expr(PREC.EQ + 1)
        if #left.list ~= 2 or right.kind ~= "vector" or #right.list ~= 2 then
          fail_at(t, "ERROR", "OVERLAPS takes two rows of two values each")
        end
        left = {
          kind = "call",
          name = "overlaps",
          args = { left.list[1], left.list[2], right.list[1], right.list[2] },
          distinct = false,
          star = false,
          std = "overlaps",
          line = t.line,
          col = t.col,
        }
      elseif
        (t.type == "id" and not t.quoted and v:upper() == "SIMILAR" and is_kw("TO", 1))
        or (t.type == "keyword" and v == "NOT" and is_word("SIMILAR", 1) and is_kw("TO", 2))
      then
        -- x [NOT] SIMILAR TO pattern [ESCAPE e] (PostgreSQL's: pattern.lua similar), as LIKE
        -- binds.
        if PREC.EQ < min then
          break
        end
        local negated = t.type == "keyword"
        i = i + (negated and 3 or 2)
        local pattern = parse_expr(PREC.EQ + 1)
        local escape
        if accept_kw("ESCAPE") then
          escape = parse_expr(PREC.ESCAPE)
        end
        left = {
          kind = "like",
          op = "SIMILAR",
          expr = left,
          pattern = pattern,
          escape = escape,
          negated = negated,
        }
      elseif
        (t.type == "id" and not t.quoted and v:upper() == "LIKE_REGEX" and operand(1))
        or (t.type == "keyword" and v == "NOT" and is_word("LIKE_REGEX", 1))
      then
        -- x [NOT] LIKE_REGEX pattern [FLAG f] (F841: regex.lua), as LIKE binds.
        if PREC.EQ < min then
          break
        end
        local negated = t.type == "keyword"
        i = i + (negated and 2 or 1)
        local pattern = parse_expr(PREC.EQ + 1)
        local flag
        if is_word("FLAG") and operand(1) then
          i = i + 1
          flag = parse_expr(PREC.EQ + 1)
        end
        left = {
          kind = "like",
          op = "LIKE_REGEX",
          expr = left,
          pattern = pattern,
          escape = flag,
          negated = negated,
        }
      elseif t.type == "id" and not t.quoted and require("flatql.period").WORDS[v:upper()] then
        local e = require("flatql.period").infix(multiset_parsers().helpers, left, min)
        if not e then
          break
        end
        left = e
      elseif
        t.type == "id" and not t.quoted and M.MULTISET_WORDS[v:upper()]
        or t.type == "keyword"
          and v == "NOT"
          and (is_word("MEMBER", 1) or is_word("SUBMULTISET", 1))
      then
        local e = multiset_parsers().infix(left, min)
        if not e then
          break
        end
        left = e
      elseif t.type == "keyword" then
        local kw = v
        if kw == "OR" or kw == "AND" then
          local p = PREC[kw]
          if p < min then
            break
          end
          i = i + 1
          left = { kind = "binary", op = kw, left = left, right = parse_expr(p + 1) }
        elseif kw == "COLLATE" then
          if PREC.COLLATE < min then
            break
          end
          i = i + 1
          left = { kind = "collate", expr = left }
          left.collation, left.ctok = qualified(true)
        elseif PREC.EQ < min then
          break
        elseif kw == "IS" then
          i = i + 1
          local negated = accept_kw("NOT")
          local distinct = false
          if accept_kw("DISTINCT") then
            expect_kw("FROM")
            distinct = true
          end
          local right, is_json, is_set
          local normal = not distinct and not peek().quoted and normal_form()
          if normal then
            is_set = true -- (no operand after it)
          elseif
            not distinct
            and peek().type == "id"
            and not peek().quoted
            and peek().value:upper() == "UNKNOWN"
          then
            -- x IS [NOT] UNKNOWN (F571): a boolean's unknown is NULL.
            i = i + 1
            right = { kind = "literal", value = T.NULL }
          elseif not distinct and is_word("JSON") and not (is_op("(", 1) or is_op(".", 1)) then
            is_json = true
          elseif not distinct and later_parsers("xml").is_next() then
            is_set = later_parsers("xml").is(left, negated)
          elseif not distinct and is_word("A") and is_kw("SET", 1) then
            i = i + 2 -- (S271: multiset.lua)
            is_set = true
          elseif not distinct and is_kw("OF") and is_op("(", 1) then
            is_set = later_parsers("type").is_of(left, negated) -- (S151)
          else
            right = parse_expr(PREC.EQ + 1)
          end
          if
            not (is_json or is_set)
            and not distinct
            and not (right.kind == "literal" and right.value == T.NULL)
            and not (
              right.kind == "column"
              and not right.quoted
              and not right.table
              and BOOL_NAMES[right.name:lower()]
            )
          then
            nonstd("IS (as IS NOT DISTINCT FROM)")
          end
          if normal then
            -- x IS [NOT] [form] NORMALIZED (T061; stdfunctions.lua)
            left = {
              kind = "call",
              name = "is_normalized",
              args = { left, { kind = "literal", value = normal } },
              distinct = false,
              star = false,
              std = "is_normalized",
              syntax = true,
            }
            left = negated and { kind = "unary", op = "NOT", expr = left } or left
          elseif is_json then
            left = later_parsers("json").is_json(left, negated)
          elseif type(is_set) == "table" then
            left = is_set
          elseif is_set then
            left = { kind = "multiset", op = "isset", args = { left }, negated = negated }
          else
            left = {
              kind = "is",
              left = left,
              right = right,
              negated = negated,
              distinct_from = distinct,
            }
          end
        elseif kw == "ISNULL" or kw == "NOTNULL" then
          i = i + 1
          left = { kind = "isnull", expr = left, negated = kw == "NOTNULL" }
        elseif kw == "NOT" and is_kw("NULL", 1) then
          nonstd("NOT NULL (as IS NOT NULL)")
          i = i + 2
          left = { kind = "isnull", expr = left, negated = true }
        elseif kw == "NOT" or kw == "IN" or kw == "BETWEEN" or LIKE_KW[kw] then
          local negated = false
          if kw == "NOT" then
            local nxt = peek(1)
            if
              not (
                nxt.type == "keyword"
                and (nxt.value == "IN" or nxt.value == "BETWEEN" or LIKE_KW[nxt.value])
              )
            then
              break
            end
            i, negated, kw = i + 1, true, nxt.value
          end
          i = i + 1
          if kw == "IN" then
            left = in_list(left, negated)
          elseif kw == "BETWEEN" then
            -- [ASYMMETRIC | SYMMETRIC] (T461): SYMMETRIC is either order of the bounds.
            local symmetric = false
            if is_word("SYMMETRIC") then
              i, symmetric = i + 1, true
            elseif is_word("ASYMMETRIC") then
              i = i + 1
            end
            local low = parse_expr(PREC.EQ + 1)
            expect_kw("AND")
            local high = parse_expr(PREC.EQ + 1)
            left = {
              kind = "between",
              expr = left,
              low = low,
              high = high,
              negated = negated,
              symmetric = symmetric or nil,
            }
          else
            local pattern = parse_expr(PREC.EQ + 1)
            local escape
            if accept_kw("ESCAPE") then
              escape = parse_expr(PREC.ESCAPE)
            end
            left = {
              kind = "like",
              op = kw,
              expr = left,
              pattern = pattern,
              escape = escape,
              negated = negated,
            }
          end
        else
          break
        end
      else
        break
      end
    end
    return left
  end

  -- ORDER BY's terms: expr [ASC | DESC] [NULLS FIRST | LAST], ...
  function order_terms()
    local terms = {}
    repeat
      local term = { expr = parse_expr() }
      if accept_kw("ASC") then
        term.desc = false
      elseif accept_kw("DESC") then
        term.desc = true
      end
      if accept_kw("NULLS") then
        if accept_kw("FIRST") then
          term.nulls = "first"
        else
          expect_kw("LAST")
          term.nulls = "last"
        end
      end
      terms[#terms + 1] = term
    until not accept_op(",")
    return terms
  end

  -- parse.y joinop's keywords to a join type (select.c sqlite3JoinType): NATURAL, LEFT,
  -- RIGHT, FULL, INNER, CROSS, OUTER (only with LEFT, RIGHT or FULL).
  local JOIN_BITS = {
    natural = { natural = true },
    left = { left = true, outer = true },
    outer = { outer = true },
    right = { right = true, outer = true },
    full = { left = true, right = true, outer = true },
    inner = { inner = true },
    cross = { inner = true, cross = true },
  }
  local function join_type(words)
    local bits, bad = {}, false
    for _, w in ipairs(words) do
      local b = JOIN_BITS[w:lower()]
      if not b then
        bad = true
        break
      end
      for k in pairs(b) do
        bits[k] = true
      end
    end
    if bad or (bits.inner and bits.outer) or (bits.outer and not bits.left and not bits.right) then
      return nil
    end
    local kind = bits.left and bits.right and "full"
      or bits.left and "left"
      or bits.right and "right"
      or bits.cross and "cross"
      or "inner"
    return kind, bits.natural or false
  end

  -- Whether the name at the cursor starts a SELECT's OFFSET or FETCH clause rather than
  -- being an alias without AS: OFFSET before what can start an expression, FETCH before
  -- FIRST or NEXT; or a view's WITH [LOCAL | CASCADED] CHECK OPTION. SQLite reads none as
  -- an alias it could use (what follows would be a syntax error), so no statement it runs
  -- changes.
  local function limit_word()
    local t, nx = peek(), peek(1)
    if t.type == "keyword" and t.value == "WITH" then
      return is_kw("CHECK", 1) or is_word("LOCAL", 1) or is_word("CASCADED", 1)
    elseif t.type == "keyword" and t.value == "FOR" then
      return is_word("READ", 1) or is_kw("UPDATE", 1) -- a cursor's (DECLARE)
    end
    if t.type == "keyword" and t.value == "OFFSET" then
      if nx.type == "op" then
        return nx.value == "(" or nx.value == "-" or nx.value == "+" or nx.value == "~"
      end
      return nx.type ~= "eof" and nx.type ~= "keyword" or nx.value == "NULL"
    end
    return is_word("FETCH") and (is_kw("FIRST", 1) or is_word("NEXT", 1))
  end

  -- t PARTITION BY (columns), before or after an outer join (the standard's F403, 9075-2
  -- 7.7): before one it is the first of its joins (those up to a comma), which are then one
  -- term when others come before them (nest: an UPDATE's target does).
  local function partitioned(list, nest)
    local out, first = {}, 1
    for k, item in ipairs(list) do
      local starts = item.join == nil or item.join == ","
      local nx = list[k + 1]
      if starts then
        first = k
      end
      local kind = item.join
      if starts then
        kind = nx and nx.join
      end
      local p = item.partition
      if p and not (kind == "full" or kind == (starts and "right" or "left")) then
        fail_at(
          p.tok,
          "SYNTAX",
          starts and "a table with PARTITION BY before a join needs a RIGHT or FULL JOIN"
            or "a table with PARTITION BY after a join needs a LEFT or FULL JOIN"
        )
      end
      if list[first].partition and (nest or first > 1) then
        if starts then
          out[#out + 1] = {
            join = item.join,
            select = {
              kind = "select",
              distinct = false,
              columns = { { star = true } },
              from = {},
              nested = true,
            },
          }
          item.join = nil
        end
        local from = out[#out].select.from
        from[#from + 1] = item
      else
        out[#out + 1] = item
      end
    end
    return out
  end

  -- FOR SYSTEM_TIME AS OF t | BETWEEN [ASYMMETRIC | SYMMETRIC] t AND u | FROM t TO u after a
  -- system-versioned table's name (9075-2 7.6): { from, to, op, symmetric }.
  local function versions_clause()
    local v = { line = peek().line, col = peek().col }
    i = i + 2
    if accept_kw("AS") then
      if not accept_word("OF") then
        syntax()
      end
      v.op, v.from = "as of", parse_expr(PREC.EQ + 1)
    elseif accept_kw("BETWEEN") then
      v.op = "between"
      v.symmetric = accept_word("SYMMETRIC") or nil
      if not v.symmetric then
        accept_word("ASYMMETRIC")
      end
      v.from = parse_expr(PREC.EQ + 1)
      expect_kw("AND")
      v.to = parse_expr(PREC.EQ + 1)
    else
      expect_kw("FROM")
      v.op = "from"
      in_portion = true
      v.from = parse_expr(PREC.EQ + 1)
      in_portion = false
      expect_kw("TO")
      v.to = parse_expr(PREC.EQ + 1)
    end
    return v
  end

  -- FROM's list of tables (parse.y seltablist): table [AS alias], then joinop table
  -- [AS alias] [ON expr | USING (names)] ... nest: see partitioned.
  local function from_list(nest)
    local list = {}
    local join, natural, jt = nil, false, nil
    while true do
      local schema, tname, sub, ntok, stok, inner, args, ordinality
      local json_table -- the standard's, or XMLTABLE: what parsejson.lua, parsexml.lua read
      local arg_names -- a table function's (routine.lua)
      local only -- (S111)
      local delta -- FINAL | NEW | OLD TABLE (a change): delta.lua
      -- LATERAL (subquery) and LATERAL f(args) (PostgreSQL gram.y table_ref; SQL:1999):
      -- a word, so that a table named lateral stays one.
      local lateral = is_word("LATERAL")
        and (
          (is_op("(", 1) and query_start(2))
          or (is_name(1) and (is_op("(", 2) or (is_op(".", 2) and is_name(3) and is_op("(", 4))))
        )
      if lateral then
        i = i + 1
      end
      local q = is_op("(") and is_op("(", 1) and try_paren_query() -- ((SELECT ...) UNION ...)
      if q then
        sub = q
      elseif accept_op("(") then
        if query_start() then
          sub = parse_select()
        else
          inner = from_list() -- (seltablist), parse.y:777
        end
        expect_op(")")
      elseif
        is_kw("TABLE", 1)
        and is_op("(", 2)
        and (is_word("FINAL") or is_word("NEW") or is_word("OLD"))
      then
        local rt, option = peek(), peek().value:lower()
        i = i + 3
        local change = parse_statement(true) or {}
        local kind = change.kind
        if
          change.ctes
          or not (kind == "insert" or kind == "update" or kind == "delete" or kind == "merge")
        then
          syntax(rt)
        elseif change.returning then
          fail_at(rt, "SYNTAX", "the change in %s TABLE has no RETURNING", option:upper())
        end
        local gives = { new = kind == "insert" or kind == "update" }
        gives.old = kind == "delete" or kind == "update"
        for _, c in ipairs(kind == "merge" and change.clauses or {}) do
          gives.new = gives.new or c.action == "insert" or c.action == "update"
          gives.old = gives.old or c.action == "delete" or c.action == "update"
        end
        if not gives[option == "old" and "old" or "new"] then
          fail_at(rt, "SYNTAX", "%s TABLE of %s has no rows", option:upper(), kind:upper())
        end
        change.delta = option
        delta = change
        expect_op(")")
      elseif is_kw("TABLE") and is_op("(", 1) then
        -- TABLE (f(args)) (the standard's <table function derived table>)
        i = i + 2
        schema, tname, ntok, stok = qualified()
        expect_op("(")
        args, arg_names = arguments(true)
        expect_op(")")
        expect_op(")")
      elseif is_word("JSON_TABLE") and is_op("(", 1) then
        tname, ntok = peek().value, peek()
        i = i + 2
        args, json_table = later_parsers("json").json_table()
      elseif is_word("XMLTABLE") and is_op("(", 1) then
        tname, ntok = peek().value, peek()
        i = i + 2
        args, json_table = later_parsers("xml").xml_table()
      else
        if is_word("ONLY") then
          schema, tname, ntok, stok, only = later_parsers("type").only()
        else
          schema, tname, ntok, stok = qualified()
        end
        if not only and accept_op("(") then
          -- A table-valued function (parse.y seltablist's nm dbnm LP exprlist RP).
          args, arg_names = arguments(true)
          expect_op(")")
          -- WITH ORDINALITY: a last column numbering its rows (gram.y opt_ordinality).
          if is_kw("WITH") and is_word("ORDINALITY", 1) then
            i = i + 2
            ordinality = true
          end
        end
      end
      local system_time
      if is_kw("FOR") and is_word("SYSTEM_TIME", 1) then
        if not tname or args then
          syntax()
        end
        system_time = versions_clause()
      end
      local alias
      local function sample_next()
        return is_word("TABLESAMPLE") and is_name(1) and is_op("(", 2)
      end
      -- MATCH_RECOGNIZE (the clause), not an alias of that name with its columns
      local function match_next()
        return is_word("MATCH_RECOGNIZE") and later_parsers("pattern").starts()
      end
      local function partition_next()
        return is_kw("PARTITION") and is_kw("BY", 1) and is_op("(", 2)
      end
      if accept_kw("AS") then
        alias = name(true)
      elseif
        is_name(0, true)
        and not JOIN_KW[peek().value]
        and not limit_word()
        and not sample_next()
        and not partition_next()
        and not match_next()
      then
        alias = name(true)
      end
      local columns
      -- AS alias (columns): the term's columns renamed (SQL-92 derived column list;
      -- PostgreSQL gram.y alias_clause).
      local function alias_columns()
        columns = nil
        if alias and accept_op("(") then
          columns = {}
          repeat
            columns[#columns + 1] = (name(true))
          until not accept_op(",")
          expect_op(")")
        end
      end
      alias_columns()
      local item = { schema = schema, name = tname, select = sub, alias = alias, join = join }
      item.ntok, item.stok, item.args, item.columns = ntok, stok, args, columns
      item.system_time, item.one_table = system_time, only
      if sample_next() then
        -- TABLESAMPLE method (percent) [REPEATABLE (seed)] (the standard's T613,
        -- PostgreSQL's gram.y tablesample_clause): of a table (planner from_scope).
        local st = peek()
        if not tname or args or inner then
          syntax(st)
        end
        i = i + 1
        local mt = peek()
        local method = name(true)
        expect_op("(")
        local percent = parse_expr()
        expect_op(")")
        item.tablesample = { method = method, percent = percent, line = mt.line, col = mt.col }
        if accept_word("REPEATABLE") then
          expect_op("(")
          item.tablesample.seed = parse_expr()
          expect_op(")")
        end
      end
      item.lateral, item.ordinality, item.json_table = lateral or nil, ordinality, json_table
      item.arg_names = arg_names
      item.delta = delta
      if match_next() then
        -- t MATCH_RECOGNIZE (...) [[AS] alias [(columns)]] (the standard's R010): a query of t.
        local mt = peek()
        if inner then
          fail_at(mt, "SYNTAX", "MATCH_RECOGNIZE takes a table or a query, not a join")
        elseif lateral or delta or item.tablesample then
          syntax()
        end
        item.join = nil
        item = later_parsers("pattern").term(item)
        item.join, alias = join, nil
        if
          accept_kw("AS") or is_name(0, true) and not JOIN_KW[peek().value] and not limit_word()
        then
          alias = name(true)
        end
        alias_columns()
        item.alias, item.columns = alias, columns
      end
      if inner and #inner == 1 then
        -- One term in parentheses is that term (parse.y:780), with the alias given here.
        item = inner[1]
        item.join, item.natural = join, nil
        item.alias = alias or item.alias
        item.columns = columns or item.columns
        item.partition = nil -- (its own needs a join, in the parentheses)
      elseif inner then
        -- Joins in parentheses: the first term of FROM without an alias or a constraint is
        -- those terms (parse.y:778); else a subquery SELECT * of them whose columns keep
        -- their tables' names (SF_NestedFrom).
        item.select = {
          kind = "select",
          distinct = false,
          columns = { { star = true } },
          from = inner,
          nested = true,
        }
      end
      indexed(item)
      if partition_next() then
        item.partition = { tok = peek() }
        i = i + 3
        repeat
          local ct = peek()
          local e = parse_expr()
          if e.kind ~= "column" then
            fail_at(ct, "SYNTAX", "PARTITION BY of a joined table takes its columns")
          end
          item.partition[#item.partition + 1] = e
        until not accept_op(",")
        expect_op(")")
      end
      local t = peek()
      if accept_kw("ON") then
        item.on = parse_expr()
      elseif accept_kw("USING") then
        expect_op("(")
        item.using, item.using_toks = {}, {} -- (the names' tokens: ALTER TABLE ... RENAME)
        repeat
          local n, _, tok = name()
          item.using[#item.using + 1] = n
          item.using_toks[#item.using_toks + 1] = tok
        until not accept_op(",")
        expect_op(")")
        if accept_kw("AS") then
          -- USING (x) AS j (the standard's F404, PostgreSQL's join_using_alias): j.x is the
          -- join's x, as the unqualified x is.
          item.using_alias = (name(true))
        end
      end
      if (item.on or item.using) and not join then
        -- build.c sqlite3SrcListAppendFromTerm, when the parser reduces the term: a token
        -- that cannot follow it is a syntax error first (INSERT ... SELECT ... FROM t ON
        -- CONFLICT DO, parse.y's upsert ambiguity).
        local nx = peek()
        if
          not (
            nx.type == "eof"
            or (nx.type == "op" and (nx.value == "," or nx.value == ")" or nx.value == ";"))
          ) and not (nx.type == "keyword" and FROM_FOLLOW[nx.value])
        then
          syntax(nx)
        end
        fail_at(t, "ERROR", "a JOIN clause is required before %s", item.on and "ON" or "USING")
      end
      if natural then
        item.natural = true
        if item.on or item.using then
          fail_at(jt, "ERROR", "a NATURAL join may not have an ON or USING clause")
        end
      end
      if
        inner
        and #inner > 1
        and #list == 0
        and not (alias or item.on or item.using or item.partition)
      then
        for _, it in ipairs(inner) do
          list[#list + 1] = it
        end
      else
        list[#list + 1] = item
      end
      -- joinop: , | JOIN | JOIN_KW JOIN | JOIN_KW nm JOIN | JOIN_KW nm nm JOIN
      jt = peek()
      if accept_op(",") then
        join, natural = ",", false
      elseif accept_kw("JOIN") then
        join, natural = "inner", false
      elseif jt.type == "keyword" and JOIN_KW[jt.value] then
        local words = { sql:sub(jt.pos, jt.stop) }
        i = i + 1
        while not is_kw("JOIN") do
          if #words == 3 or not is_name() then
            syntax()
          end
          local w = peek()
          words[#words + 1] = sql:sub(w.pos, w.stop)
          i = i + 1
        end
        i = i + 1
        local kind, nat = join_type(words)
        if not kind then
          fail_at(jt, "ERROR", "unknown join type: %s", table.concat(words, " "))
        end
        join, natural = kind, nat == true
      else
        for _, it in ipairs(list) do
          if it.partition then
            return partitioned(list, nest)
          end
        end
        return list
      end
    end
  end

  -- Result columns (parse.y selcollist): *, table.*, expr [[AS] alias], ...; a column's
  -- text is its name without an alias.
  local function result_columns()
    local cols = {}
    -- s.t.*, flatql.s.t.*: how many tokens are before the *, else nil.
    local function schema_star()
      for n = 4, 6, 2 do
        if not (is_name(n - 2) and is_op(".", n - 1)) then
          return nil
        elseif is_op("*", n) then
          return n
        end
      end
    end
    -- After x.*: AS (name, ...), the names of its columns (9075-2 7.12), or nil.
    local function all_names()
      if not (is_kw("AS") and is_op("(", 1)) then
        return nil
      end
      i = i + 2
      local names = {}
      repeat
        names[#names + 1] = name()
      until not accept_op(",")
      expect_op(")")
      return names
    end
    repeat
      if accept_op("*") then
        cols[#cols + 1] = { star = true }
      elseif is_name() and is_op(".", 1) and is_op("*", 2) then
        local tname, _, tt = name()
        i = i + 2
        cols[#cols + 1] = { star = true, table = tname, ttok = tt, names = all_names() }
      elseif is_word("FLATQL") and is_op(".", 1) and schema_star() == 6 then
        i = i + 2
        local sname, _, st = name()
        i = i + 1
        local tname, _, tt = name()
        i = i + 2
        cols[#cols + 1] = { star = true, schema = sname, table = tname, ttok = tt, stok = st }
        cols[#cols].names = all_names()
      else
        local from = peek()
        local all = is_name() and is_op(".", 1) and schema_star()
        if is_kw("WITH") then
          nonstd("WITH before an expression of SELECT") -- (a CHECK's text is read so again)
        end
        local e = xml_expr()
        local spread, names -- (e).*, t.a.*: a row's fields
        if M.SUBSCRIPTED[e.kind] and is_op(".") and is_op("*", 1) then
          i, spread = i + 2, e
        elseif e.accessor and toks[i - 1].type == "op" and toks[i - 1].value == "*" then
          spread = later_parsers("json").before_star(e)
        end
        local last = toks[i - 1]
        local text = sql:sub(from.pos, last.stop)
        local alias, accessor
        names = spread and all_names()
        if names or spread == e then
          alias = nil
        elseif accept_kw("AS") then
          alias = name(true)
        elseif is_name(0, true) and not is_kw("FROM") and not limit_word() then
          alias = name(true)
        elseif last.subscript then
          -- t.c [1]: a subscript when c is JSON or an array, else SQLite's alias (planner.lua).
          accessor = { expr = e, text = text, node = last.subscript }
          e = later_parsers("json").without(e, last.subscript)
          alias, text = last.value, sql:sub(from.pos, toks[i - 2].stop)
        end
        cols[#cols + 1] = { expr = e, alias = alias, text = text, accessor = accessor }
        cols[#cols].all, cols[#cols].names = not alias and spread or nil, names
        if all == 4 and last.value == "*" and not alias and e.accessor and toks[i - 5] == from then
          -- s.t.*: the columns of a table, or the members of the JSON column t (planner.lua)
          local t = toks[i - 3]
          cols[#cols].star_of =
            { star = true, schema = from.value, table = t.value, ttok = t, stok = from }
          cols[#cols].star_of.names = names
        end
      end
    until not accept_op(",")
    return cols
  end

  -- ROW | ROWS, the standard's noise words after OFFSET's and FETCH's counts.
  local function row_or_rows()
    return accept_kw("ROW") or accept_kw("ROWS")
  end

  -- FETCH FIRST | NEXT [n [PERCENT]] ROW | ROWS ONLY | WITH TIES (SQL:2008, F866's PERCENT;
  -- PostgreSQL gram.y limit_clause): the count (1 when left out), whether ties come too,
  -- whether the count is a percentage.
  local function fetch_clause()
    i = i + 1 -- FETCH
    if not (accept_kw("FIRST") or accept_word("NEXT")) then
      syntax(peek())
    end
    local n, percent
    if row_or_rows() then
      n = { kind = "literal", value = 1 }
    else
      n = parse_expr()
      percent = accept_word("PERCENT")
      if not row_or_rows() then
        syntax(peek())
      end
    end
    if accept_word("ONLY") then
      return n, false, percent
    end
    local w = peek()
    expect_kw("WITH")
    expect_kw("TIES")
    if percent then
      unsupported(w, "FETCH ... PERCENT ROWS WITH TIES")
    end
    return n, true
  end

  -- [ORDER BY terms] [LIMIT n [OFFSET m | , m]] (parse.y orderby_opt limit_opt): of a
  -- SELECT, and of an UPDATE or DELETE (SQLITE_ENABLE_UPDATE_DELETE_LIMIT). A SELECT (select
  -- true) also takes the standard's forms, as PostgreSQL's gram.y select_limit: a LIMIT n
  -- or a FETCH clause and an OFFSET m [ROW | ROWS], in either order; LIMIT ALL is no limit.
  local function order_limit(s, select)
    if accept_kw("ORDER") then
      expect_kw("BY")
      s.order_by = order_terms()
    end
    if not select then
      if accept_kw("LIMIT") then
        local a = parse_expr()
        if accept_kw("OFFSET") then
          s.limit, s.offset = a, parse_expr()
        elseif accept_op(",") then
          s.offset, s.limit = a, parse_expr() -- LIMIT x, y is LIMIT y OFFSET x
        else
          s.limit = a
        end
      end
      return
    end
    local counted, offset = false, false
    while true do
      local t = peek()
      if not counted and accept_kw("LIMIT") then
        counted = true
        if not accept_kw("ALL") then
          s.limit = parse_expr()
        end
        if not offset and accept_op(",") then
          s.offset, s.limit, offset = s.limit, parse_expr(), true
        end
      elseif not counted and is_word("FETCH") and (is_kw("FIRST", 1) or is_word("NEXT", 1)) then
        counted = true
        local percent
        s.limit, s.with_ties, percent = fetch_clause()
        if percent then
          s.limit_percent, s.limit = s.limit, nil
        end
        s.ties_tok = s.with_ties and t or nil
      elseif not offset and accept_kw("OFFSET") then
        offset = true
        s.offset = parse_expr()
        row_or_rows()
      else
        break
      end
    end
    if s.with_ties and not s.order_by then
      -- PostgreSQL analyze.c transformLimitClause
      fail_at(s.ties_tok, "ERROR", "WITH TIES cannot be specified without ORDER BY clause")
    end
    s.ties_tok = nil
  end

  -- GROUP BY [ALL | DISTINCT] element, ... into s.group_by, and s.grouping_sets when an
  -- element is the standard's (PostgreSQL gram.y group_by_list, parse_agg.c
  -- expand_grouping_sets): an expression; () (no term); ROLLUP (units), each unit an
  -- expression or (expressions), giving its prefixes, the longest first; CUBE (units),
  -- its subsets (GROUPING SETS ((a, b), (a), (b), ())); GROUPING SETS (elements), their
  -- sets one after the other. Elements side by side multiply: every combination of their
  -- sets. s.group_by is then the distinct terms (by their text), s.grouping_sets each
  -- set's term numbers, a set's repeated terms once; DISTINCT drops a set seen before.
  local MAX_SETS = 4096 -- PostgreSQL parse_agg.c
  -- A unit of ROLLUP, CUBE or GROUPING SETS: () none, (a, b) those terms (a row value's),
  -- else one expression.
  local function grouping_unit()
    if is_op("(") and is_op(")", 1) then
      i = i + 2
      return {}
    end
    local e = parse_expr()
    if e.kind == "vector" then
      return e.list
    end
    return { e }
  end
  local function units_list()
    expect_op("(")
    local units = {}
    repeat
      units[#units + 1] = grouping_unit()
    until not accept_op(",")
    expect_op(")")
    return units
  end
  local function grouping_word()
    return is_word("ROLLUP") and is_op("(", 1)
      or is_word("CUBE") and is_op("(", 1)
      or is_word("GROUPING") and is_word("SETS", 1) and is_op("(", 2)
  end
  -- An element's sets, each a list of expressions, and whether it is the standard's.
  local function grouping_element()
    local t = peek()
    if is_op("(") and is_op(")", 1) then
      i = i + 2
      return { {} }, true
    elseif not grouping_word() then
      return { { parse_expr() } }, false
    elseif is_word("ROLLUP") then
      i = i + 1
      local units = units_list()
      local sets = {}
      for n = #units, 0, -1 do
        local set = {}
        for k = 1, n do
          for _, e in ipairs(units[k]) do
            set[#set + 1] = e
          end
        end
        sets[#sets + 1] = set
      end
      return sets, true
    elseif is_word("CUBE") then
      i = i + 1
      local units = units_list()
      if 2 ^ #units > MAX_SETS then
        fail_at(t, "ERROR", "too many grouping sets present (maximum %d)", MAX_SETS)
      end
      -- Every subset, as binary numbers from all down to none, the first unit the
      -- highest bit: CUBE (a, b) is (a, b), (a), (b), ().
      local sets = {}
      for mask = 2 ^ #units - 1, 0, -1 do
        local set, m, bits = {}, mask, {}
        for k = #units, 1, -1 do
          bits[k] = m % 2 == 1
          m = math.floor(m / 2)
        end
        for k = 1, #units do
          if bits[k] then
            for _, e in ipairs(units[k]) do
              set[#set + 1] = e
            end
          end
        end
        sets[#sets + 1] = set
      end
      return sets, true
    end
    i = i + 3 -- GROUPING SETS (
    local sets = {}
    repeat
      local u = peek()
      local sub
      if grouping_word() then
        sub = grouping_element()
      else
        sub = { grouping_unit() }
      end
      for _, set in ipairs(sub) do
        sets[#sets + 1] = set
      end
      if #sets > MAX_SETS then
        fail_at(u, "ERROR", "too many grouping sets present (maximum %d)", MAX_SETS)
      end
    until not accept_op(",")
    expect_op(")")
    return sets, true
  end

  function group_by(s)
    local t = peek()
    local distinct = false
    if accept_kw("DISTINCT") then
      distinct = true
    else
      accept_kw("ALL")
    end
    local product, standard = { {} }, false
    repeat
      local sets, std = grouping_element()
      standard = standard or std
      local next_product = {}
      for _, a in ipairs(product) do
        for _, b in ipairs(sets) do
          local set = {}
          for _, e in ipairs(a) do
            set[#set + 1] = e
          end
          for _, e in ipairs(b) do
            set[#set + 1] = e
          end
          next_product[#next_product + 1] = set
        end
      end
      product = next_product
      if #product > MAX_SETS then
        fail_at(t, "ERROR", "too many grouping sets present (maximum %d)", MAX_SETS)
      end
    until not accept_op(",")
    s.group_by = {}
    if not standard then
      s.group_by = product[1]
      return
    end
    -- The distinct terms, by their text (dump_expr), numbered.
    local index, n = {}, 0
    local function term(e)
      local ok, key = pcall(M.dump_expr, e)
      key = ok and key or e
      if not index[key] then
        n = n + 1
        index[key] = n
        s.group_by[n] = e
      end
      return index[key]
    end
    s.grouping_sets = {}
    local seen = {}
    for _, set in ipairs(product) do
      local nums, has = {}, {}
      for _, e in ipairs(set) do
        local k = term(e)
        if not has[k] then
          has[k] = true
          nums[#nums + 1] = k
        end
      end
      local sorted = {}
      for k, v in ipairs(nums) do
        sorted[k] = v
      end
      table.sort(sorted)
      local key = table.concat(sorted, ",")
      if not (distinct and seen[key]) then
        seen[key] = true
        s.grouping_sets[#s.grouping_sets + 1] = nums
      end
    end
  end

  -- A SELECT without ORDER BY and LIMIT (parse.y oneselect), or VALUES (...), (...).
  local function select_core()
    local start = peek()
    if is_op("(") and paren_query(0) then
      -- ( query ): an operand that is a whole query, its WITH, compound, ORDER BY and
      -- limits its own (the standard's <query primary>, E071, F855): SELECT * FROM it.
      i = i + 1
      local inner = parse_select()
      expect_op(")")
      return {
        kind = "select",
        distinct = false,
        columns = { { star = true } },
        from = { { select = inner } },
        line = start.line,
        col = start.col,
      }
    end
    if accept_kw("TABLE") then
      -- TABLE name: SELECT * FROM name (the standard's F661).
      local schema, tname, ntok, stok = qualified()
      local item = { schema = schema, name = tname, ntok = ntok, stok = stok }
      return {
        kind = "select",
        distinct = false,
        columns = { { star = true } },
        from = { item },
        line = start.line,
        col = start.col,
      }
    end
    if accept_kw("VALUES") then
      local s = { kind = "select", values = {}, line = start.line, col = start.col }
      repeat
        local t = peek()
        expect_op("(")
        local row = expr_list(")")
        expect_op(")")
        if #s.values > 0 and #row ~= #s.values[1] then
          fail_at(t, "ERROR", "all VALUES must have the same number of terms")
        end
        s.values[#s.values + 1] = row
      until not accept_op(",")
      return s
    end
    expect_kw("SELECT")
    local s = { kind = "select", distinct = false, columns = {} }
    if accept_kw("DISTINCT") then
      s.distinct = true
    else
      accept_kw("ALL")
    end
    s.columns = result_columns()
    if accept_kw("FROM") then
      s.from = from_list()
    else
      nonstd("SELECT without FROM")
    end
    if accept_kw("WHERE") then
      s.where = parse_expr()
    end
    if accept_kw("GROUP") then
      expect_kw("BY")
      group_by(s)
      if accept_kw("HAVING") then
        s.having = parse_expr()
      end
    elseif accept_kw("HAVING") then
      s.having = parse_expr()
    end
    if accept_kw("WINDOW") then
      -- WINDOW name AS (window), ... (parse.y window_clause)
      s.windows = {}
      repeat
        local w = { name = (name()) }
        expect_kw("AS")
        expect_op("(")
        w.spec = window_spec()
        expect_op(")")
        s.windows[#s.windows + 1] = w
      until not accept_op(",")
    end
    s.line, s.col = start.line, start.col
    return s
  end

  -- WITH [RECURSIVE] name [(columns)] AS [[NOT] MATERIALIZED] (select), ... (parse.y with,
  -- wqlist). A name twice is an error (build.c sqlite3WithAdd). RECURSIVE changes nothing:
  -- a CTE is recursive when its query names it (select.c resolveFromTermToCte).
  -- after: WITH and the options of XML are read already; then nil when there are no queries.
  local function with_clause(after)
    if after then
      if not accept_op(",") and not is_kw("RECURSIVE") then
        if not (is_name() and (is_kw("AS", 1) or is_op("(", 1))) then
          return nil
        end
      end
    else
      expect_kw("WITH")
    end
    local w = { recursive = accept_kw("RECURSIVE"), list = {} }
    local seen = {}
    repeat
      local t = peek()
      local c = { name = (name(true)) }
      if accept_op("(") then
        c.columns = {}
        repeat
          c.columns[#c.columns + 1] = (name(true))
        until not accept_op(",")
        expect_op(")")
      end
      expect_kw("AS")
      if accept_kw("MATERIALIZED") then
        c.materialized = true
      elseif is_kw("NOT") and is_kw("MATERIALIZED", 1) then
        i = i + 2
        c.materialized = false
      end
      expect_op("(")
      c.select = parse_select()
      expect_op(")")
      -- SEARCH DEPTH | BREADTH FIRST BY columns SET name, CYCLE columns SET name [TO v
      -- DEFAULT d] USING name (the standard's T131-T133; PostgreSQL's gram.y
      -- opt_search_clause, opt_cycle_clause): planner search_cycle.
      local function columns()
        local list = {}
        repeat
          list[#list + 1] = (name(true))
        until not accept_op(",")
        return list
      end
      if is_word("SEARCH") and (is_word("DEPTH", 1) or is_word("BREADTH", 1)) then
        local st = peek()
        i = i + 1
        local depth = word() == "DEPTH"
        expect_kw("FIRST")
        expect_kw("BY")
        c.search = { depth = depth, by = columns(), line = st.line, col = st.col }
        expect_kw("SET")
        c.search.set = (name(true))
      end
      if is_word("CYCLE") and is_name(1) then
        local ct = peek()
        i = i + 1
        c.cycle = { by = columns(), line = ct.line, col = ct.col }
        expect_kw("SET")
        c.cycle.set = (name(true))
        if accept_kw("TO") then
          c.cycle.mark = parse_expr()
          expect_kw("DEFAULT")
          c.cycle.default = parse_expr()
        end
        expect_kw("USING")
        c.cycle.using = (name(true))
      end
      if (c.search or c.cycle) and not w.recursive then
        fail_at(t, "ERROR", "WITH query %s must be recursive for a SEARCH or CYCLE clause", c.name)
      end
      if seen[c.name:lower()] then
        fail_at(t, "ERROR", "duplicate WITH table name: %s", c.name)
      end
      seen[c.name:lower()] = true
      w.list[#w.list + 1] = c
    until not accept_op(",")
    return w
  end

  -- [WITH ...] SELECT ... [UNION [ALL] | INTERSECT | EXCEPT SELECT ...]... [ORDER BY]
  -- [LIMIT]; with: a WITH clause already read (a statement's).
  function parse_select(with)
    local start = peek()
    if with == nil and is_kw("WITH") then
      if xml_options(1) then
        return later_parsers("xml").scoped(function()
          return parse_select(with_clause(true) or false)
        end)
      end
      with = with_clause()
    end
    local s = select_core()
    s.ctes = with or nil
    while true do
      local op
      -- [ALL | DISTINCT] after each: INTERSECT ALL and EXCEPT ALL are the standard's
      -- (PostgreSQL gram.y set_quantifier); DISTINCT is the operator alone.
      local t = peek()
      if accept_kw("UNION") or accept_kw("INTERSECT") or accept_kw("EXCEPT") then
        op = t.value:lower()
        if accept_kw("ALL") then
          op = op .. " all"
        else
          accept_kw("DISTINCT")
        end
      else
        break
      end
      -- CORRESPONDING [BY (columns)] (the standard's F301): the columns of both
      -- sides by name (planner corresponding).
      local corr, by
      if accept_word("CORRESPONDING") then
        corr = true
        if accept_kw("BY") then
          expect_op("(")
          by = {}
          repeat
            by[#by + 1] = (name(true))
          until not accept_op(",")
          expect_op(")")
        end
      end
      s.compound = s.compound or {}
      s.compound[#s.compound + 1] =
        { op = op, select = select_core(), corresponding = corr, by = by }
    end
    -- ORDER BY and LIMIT belong to the last SELECT (parse.y oneselect), so not after VALUES,
    -- and apply to the whole compound.
    local last = s.compound and s.compound[#s.compound].select or s
    if last.values then
      return s
    end
    order_limit(s, true)
    local t = peek()
    if is_kw("UNION") or is_kw("INTERSECT") or is_kw("EXCEPT") then
      local op = t.value .. (t.value == "UNION" and is_kw("ALL", 1) and " ALL" or "")
      fail_at(
        t,
        "ERROR",
        "%s clause should come after %s not before",
        s.order_by and "ORDER BY" or "LIMIT",
        op
      )
    end
    s.line, s.col = start.line, start.col
    return s
  end

  local function conflict_algorithm()
    local t = peek()
    if t.type == "keyword" and ALGORITHMS[t.value] then
      i = i + 1
      return t.value:lower()
    end
    syntax(t)
  end

  -- SET column = expr | (columns) = (exprs) | (columns) = (SELECT ...), ... (UPDATE and an
  -- upsert's DO UPDATE); a column may be column[i], an element of an array (the standard's S097,
  -- 9075-2 14.15): the column with that element assigned. target: the table's name in the
  -- statement.
  local function set_list(target)
    local set = {}
    -- A column assigned: its name, token and subscript.
    local function column()
      local n, _, tok = name(true)
      local path
      while accept_op(".") do -- a.x, a field of a row (PostgreSQL's)
        path = path or {}
        path[#path + 1] = (name(true))
      end
      if path then
        return { column = n, tok = tok, path = path }
      end
      local t = peek()
      local index = t.quoted == "[" and bracketed(t, parse_expr) or nil
      if index then
        t.accessor = true -- (not flagged)
        i = i + 1
      end
      return { column = n, tok = tok, index = index }
    end
    local function assign(c, e)
      if c.index and e.kind == "default" then
        fail_at(e.line and e or c.tok, "ERROR", "cannot set an array element to DEFAULT")
      elseif c.index then
        local of = { kind = "column", table = target, name = c.column }
        e = { kind = "assign_element", of = of, index = c.index, expr = e }
        e.line, e.col = c.tok.line, c.tok.col
      elseif c.path and e.kind == "default" then
        fail_at(e.line and e or c.tok, "ERROR", "cannot set a field of a row to DEFAULT")
      elseif c.path then
        -- the fields of one column together: SET a.x = 1, a.y = 2
        for _, other in ipairs(set) do
          local o = other.expr
          if o.kind == "assign_field" and other.column:lower() == c.column:lower() then
            for _, x in ipairs(o.sets) do
              for k = 1, math.min(#x.path, #c.path) do
                if x.path[k]:lower() ~= c.path[k]:lower() then
                  break
                elseif k == math.min(#x.path, #c.path) then
                  local shown = c.column .. "." .. table.concat(c.path, ".")
                  fail_at(c.tok, "ERROR", 'multiple assignments to same field "%s"', shown)
                end
              end
            end
            o.sets[#o.sets + 1] = { path = c.path, expr = e }
            return
          end
        end
        local of = { kind = "column", table = target, name = c.column }
        e = { kind = "assign_field", of = of, sets = { { path = c.path, expr = e } } }
        e.line, e.col = c.tok.line, c.tok.col
      end
      set[#set + 1] = { column = c.column, expr = e, tok = c.tok }
    end
    repeat
      if accept_op("(") then
        -- (a, b) = (x, y) | (SELECT ...): a column each (expr.c:2235
        -- sqlite3ExprListAppendVector); a subquery's size is checked when planned.
        local columns = {}
        repeat
          columns[#columns + 1] = column()
        until not accept_op(",")
        expect_op(")")
        expect_op("=")
        local t = peek()
        local e
        if is_op("(") and not (is_kw("SELECT", 1) or is_kw("VALUES", 1) or is_kw("WITH", 1)) then
          -- (a, b) = (x, DEFAULT): a row of values, DEFAULT among them; without one, read
          -- again as an expression
          local back = bookmark()
          i = i + 1
          local list = values_list(")")
          expect_op(")")
          local any = false
          for _, x in ipairs(list) do
            any = any or x.kind == "default"
          end
          if any then
            e = #list == 1 and list[1]
              or { kind = "vector", list = list, line = t.line, col = t.col }
          else
            back()
          end
        end
        -- (a) = x: a row of one value may be the value alone (9075-2 7.1)
        e = e or #columns == 1 and value_or_default() or parse_expr()
        local n = e.kind == "vector" and #e.list or 1
        if e.kind ~= "subquery" and n ~= #columns then
          fail_at(t, "ERROR", "%d columns assigned %d values", #columns, n)
        end
        for k, c in ipairs(columns) do
          assign(
            c,
            e.kind == "vector" and e.list[k]
              or e.kind ~= "subquery" and e
              or { kind = "select_column", sub = e, index = k, size = #columns }
          )
        end
      else
        local c = column()
        expect_op("=")
        assign(c, value_or_default())
      end
    until not accept_op(",")
    return set
  end

  -- parse.y upsert: ON CONFLICT [(target) [WHERE e]] DO NOTHING | DO UPDATE SET ... [WHERE
  -- e], ...; a clause without a target ends the list.
  local function upsert_clauses(target)
    local list = {}
    while is_kw("ON") do
      local t = peek()
      i = i + 1
      expect_kw("CONFLICT")
      local c = { line = t.line, col = t.col }
      if accept_op("(") then
        c.target = order_terms()
        expect_op(")")
        if accept_kw("WHERE") then
          c.target_where = parse_expr()
        end
      end
      expect_kw("DO")
      if not accept_kw("NOTHING") then
        expect_kw("UPDATE")
        expect_kw("SET")
        c.set = set_list(target)
        if accept_kw("WHERE") then
          c.where = parse_expr()
        end
      end
      list[#list + 1] = c
      if not c.target then
        break
      end
    end
    return list
  end

  -- RETURNING columns, which a trigger's statement may not have (build.c:1537).
  local function returning_clause(s)
    local t = peek()
    if accept_kw("RETURNING") then
      if in_trigger then
        fail_at(t, "ERROR", "cannot use RETURNING in a trigger")
      end
      s.returning = result_columns()
    end
  end

  -- INDEXED BY / NOT INDEXED, which an UPDATE or a DELETE of a trigger may not have
  -- (parse.y tridxby).
  local function trigger_indexed(s)
    local t = peek()
    indexed(s)
    if in_trigger and (s.indexed_by or s.not_indexed) then
      fail_at(
        t,
        "ERROR",
        "the %s clause is not allowed on UPDATE or DELETE statements within triggers",
        s.indexed_by and "INDEXED BY" or "NOT INDEXED"
      )
    end
  end

  local function parse_insert(replace)
    local s
    if replace then
      expect_kw("REPLACE")
      s = { kind = "insert", alg = "replace" }
    else
      expect_kw("INSERT")
      s = { kind = "insert" }
      if accept_kw("OR") then
        s.alg = conflict_algorithm()
      end
    end
    expect_kw("INTO")
    s.schema, s.table, s.ttok, s.stok = qualified()
    if accept_kw("AS") then
      s.alias = name(true)
    end
    if is_op("(") and not paren_query(0) and accept_op("(") then
      s.columns, s.column_toks = {}, {}
      repeat
        local n, _, tok = name(true)
        local k = #s.columns + 1
        s.columns[k], s.column_toks[k] = n, tok
      until not accept_op(",")
      expect_op(")")
    end
    if is_word("OVERRIDING") then
      -- OVERRIDING SYSTEM | USER VALUE (PostgreSQL's gram.y insert_rest)
      i = i + 1
      if accept_word("SYSTEM") then
        s.overriding = "system"
      else
        expect_word("USER")
        s.overriding = "user"
      end
      expect_word("VALUE")
    end
    -- (not in SQLite's triggers: parse.y trigger_cmd)
    local default_values = in_trigger ~= true and accept_kw("DEFAULT")
    if default_values then
      expect_kw("VALUES")
      s.default_values = true
    elseif is_kw("VALUES") then
      local from = i
      i = i + 1
      s.rows = {}
      repeat
        expect_op("(")
        s.rows[#s.rows + 1] = values_list(")")
        expect_op(")")
      until not accept_op(",")
      if
        is_kw("UNION")
        or is_kw("INTERSECT")
        or is_kw("EXCEPT")
        or is_kw("ORDER")
        or is_kw("LIMIT")
      then
        -- VALUES (...) UNION SELECT ...: a query (parse.y select)
        i, s.rows = from, nil
        s.select = parse_select()
      end
    elseif is_kw("SELECT") or is_kw("WITH") or is_kw("TABLE") or is_op("(") and paren_query(0) then
      s.select = parse_select() -- INSERT ... (query) too
    else
      syntax()
    end
    if is_kw("ON") and not default_values then -- parse.y: no upsert after DEFAULT VALUES
      s.upsert = upsert_clauses(s.alias or s.table)
    end
    returning_clause(s)
    return s
  end

  -- WHERE CURRENT OF cursor (the standard's positioned UPDATE and DELETE, E121-06/07).
  local function current_of()
    if is_kw("CURRENT") and is_kw("OF", 1) and (is_name(2) or DYNAMIC_NAME[peek(2).type]) then
      local t = peek()
      i = i + 2
      return later_parsers("dynamic").current_of(t, dynamic)
    end
    return nil
  end

  -- FOR PORTION OF p FROM x TO y (9075-2 14.9, 14.14, T181) after a statement's table, and its
  -- correlation name, whose AS may be left out here (after AS alone elsewhere: parse.y).
  local function portion(s)
    if is_kw("FOR") and is_word("PORTION", 1) then
      i = i + 2
      expect_kw("OF")
      local t = peek()
      s.portion = { name = name(true), line = t.line, col = t.col }
      expect_kw("FROM")
      in_portion = true
      s.portion.from = parse_expr()
      in_portion = false
      expect_kw("TO")
      s.portion.to = parse_expr()
      if not is_kw("AS") and is_name() then
        s.alias = name(true)
      end
    end
    if not s.alias and accept_kw("AS") then
      s.alias = name(true)
    end
  end

  -- WHERE's condition of a statement: CURRENT OF, but with FOR PORTION OF.
  local function rows_of(s)
    local t = peek()
    local current = current_of()
    if current and s.portion then
      syntax(t)
    end
    return current or parse_expr()
  end

  local function parse_update()
    expect_kw("UPDATE")
    local alg = accept_kw("OR") and conflict_algorithm() or nil
    local schema, tname, ttok, stok, only
    if not (dynamic and is_kw("SET")) then -- (its cursor's table: dynamic.lua)
      if is_word("ONLY") then
        schema, tname, ttok, stok, only = later_parsers("type").only()
      else
        schema, tname, ttok, stok = qualified()
      end
    end
    local s = { kind = "update", one_table = only, schema = schema, table = tname, alg = alg }
    s.ttok, s.stok = ttok, stok
    portion(s)
    trigger_indexed(s)
    expect_kw("SET")
    s.set = set_list(s.alias or s.table or "")
    if accept_kw("FROM") then
      nonstd("UPDATE ... FROM")
      s.from = from_list(true)
    end
    if accept_kw("WHERE") then
      s.where = rows_of(s)
    end
    returning_clause(s)
    if not in_trigger then
      order_limit(s)
    end
    return positioned(s, syntax)
  end

  local function parse_delete()
    expect_kw("DELETE")
    local schema, tname, ttok, stok, only
    if not (dynamic and is_kw("WHERE")) then
      expect_kw("FROM")
      if is_word("ONLY") then
        schema, tname, ttok, stok, only = later_parsers("type").only()
      else
        schema, tname, ttok, stok = qualified()
      end
    end
    local s = { kind = "delete", one_table = only, schema = schema, table = tname }
    s.ttok, s.stok = ttok, stok
    portion(s)
    trigger_indexed(s)
    if accept_kw("WHERE") then
      s.where = rows_of(s)
    end
    returning_clause(s)
    if not in_trigger then
      order_limit(s)
    end
    return positioned(s, syntax)
  end

  -- The standard's type constructors flatql has not: as words of a type's name they would
  -- make an ordinary (numeric) type, so they are refused.
  local CONSTRUCTORS = { ARRAY = true, MULTISET = true, REF = true, ROW = true, DATALINK = true }

  -- What makes a type's name an array type's (9075-2 6.1 <array type>; PostgreSQL's int[3] and
  -- int[]) or a multiset type's, as many as there are: how each is written, "" without any. The
  -- type name itself is before the cursor.
  local function array_suffix()
    local text = ""
    while true do
      while is_word("MULTISET") do
        text = text .. " " .. peek().value
        i = i + 1
        if peek().quoted == "[" then
          syntax()
        end
      end
      local mark = is_word("ARRAY") and not peek().quoted and " " .. peek().value or ""
      local b = peek(mark ~= "" and 1 or 0)
      local bound = b.quoted == "[" and b.value:match("^%s*(%d*)%s*$")
      if bound and not (mark ~= "" and bound == "") then
        b.accessor = true -- (not flagged)
        i = i + (mark ~= "" and 2 or 1)
        text = text .. mark .. "[" .. bound .. "]"
      elseif mark ~= "" then
        i = i + 1
        text = text .. mark
      else
        return text
      end
    end
  end

  -- An INTERVAL's fields: YEAR | MONTH | DAY | HOUR | MINUTE | SECOND [(p)] [TO ...]
  -- (gram.y opt_interval), as a type's name has them (" DAY TO SECOND(3)"), or "".
  local function interval_fields()
    local text = ""
    local function field(first)
      local t = peek()
      local n = t.type == "id" and not t.quoted and INTERVAL_FIELDS[t.value:upper()]
      if not n then
        return nil, t
      end
      i = i + 1
      text = text .. " " .. t.value
      -- (p): the most digits of the first field, or SECOND's fraction (PostgreSQL's; the
      -- standard's SECOND(p) is the former); SECOND(l, p) both.
      if (first or n == INTERVAL_FIELDS.SECOND) and accept_op("(") then
        local p = peek()
        if p.type ~= "integer" or n ~= INTERVAL_FIELDS.SECOND and tonumber(p.value) == 0 then
          syntax(p)
        end
        i = i + 1
        text = text .. "(" .. p.value
        if first and n == INTERVAL_FIELDS.SECOND and accept_op(",") then
          if tonumber(p.value) == 0 or peek().type ~= "integer" then
            syntax(peek())
          end
          text = text .. "," .. peek().value
          i = i + 1
        end
        text = text .. ")"
        expect_op(")")
      end
      return n, t
    end
    local from = field(true)
    -- (FOR PORTION OF p FROM x + INTERVAL '1' DAY TO y: the TO is not the interval's)
    local after = peek(1)
    local ends = in_portion and not (after.type == "id" and INTERVAL_FIELDS[after.value:upper()])
    if from and from < INTERVAL_FIELDS.SECOND and is_kw("TO") and not ends then
      text = text .. " " .. sql:sub(peek().pos, peek().stop)
      i = i + 1
      local to, t = field()
      -- the pairs gram.y takes: a larger field to a smaller one, MONTH only after YEAR
      if not to or to <= from or from == 2 or (from == 1) ~= (to == 2) then
        syntax(t)
      end
    end
    return text
  end

  -- ROW (name type, ...) (the standard's T051, 9075-2 6.1 <row type>), after ROW: its name.
  local function row_type()
    local names, types, seen = {}, {}, {}
    expect_op("(")
    repeat
      local n, _, t = name(true)
      if seen[n:lower()] then
        fail_at(t, "ERROR", 'field "%s" specified more than once', n)
      end
      seen[n:lower()], names[#names + 1] = true, n
      types[#types + 1] = type_name() or syntax()
    until not accept_op(",")
    expect_op(")")
    return T.make_row_type(names, types).name
  end

  -- A type but for what makes it an array's (type_name).
  local function base_type(ends, foreign)
    local words = {}
    if is_kw("ROW") and is_op("(", 1) then
      i = i + 1
      return row_type()
    elseif is_word("REF") and is_op("(", 1) then
      return later_parsers("type").ref_type()
    end
    while
      is_name(0, true)
      and not (ends and words[1] and ends())
      and not (is_kw("GENERATED") and (is_kw("ALWAYS", 1) or is_kw("BY", 1)))
      and not (foreign and is_word("OPTIONS") and is_op("(", 1)) -- a column's OPTIONS
    do
      local t = peek()
      if
        #words > 0
        and (
          t.quoted == "[" and t.value:match("^%s*%d*%s*$")
          or is_word("ARRAY")
          or is_word("MULTISET")
          or is_word("CHARACTER") and is_kw("SET", 1)
        )
      then
        break -- int[3]: SQLite's [...] is a name (array_suffix)
      elseif not t.quoted and CONSTRUCTORS[t.value:upper()] then
        unsupported(t, "the type " .. t.value:upper())
      end
      words[#words + 1] = (name(true))
      if #words == 1 and is_op(".") and is_name(1, true) then -- a type's of a database
        i = i + 1
        return words[1] .. "." .. name(true)
      end
      if #words == 1 and not t.quoted and t.value:upper() == "INTERVAL" then
        local fields = interval_fields()
        if fields ~= "" then
          return words[1] .. fields
        end
      end
    end
    if #words == 0 then
      return nil
    end
    local text = table.concat(words, " ")
    if #words == 1 and text:upper() == "XML" and not peek(-1).quoted and accept_op("(") then
      text = text .. "(" .. later_parsers("xml").modifier() .. ")"
      expect_op(")")
    elseif accept_op("(") then
      local args = {}
      repeat
        local sign = ""
        if accept_op("-") then
          sign = "-"
        else
          accept_op("+")
        end
        local t = peek()
        if t.type ~= "integer" and t.type ~= "float" and not is_name() then
          syntax(t)
        end
        i = i + 1
        args[#args + 1] = sign .. t.value
        if #args == 1 and sign == "" and t.type == "integer" and peek().type == "id" then
          local n = T.length_end(toks, i, text)
          for k = i, n - 1 do
            args[1] = args[1] .. (#toks[k].value == 1 and "" or " ") .. toks[k].value
          end
          i = n
        end
      until not accept_op(",")
      expect_op(")")
      text = text .. "(" .. table.concat(args, ",") .. ")"
      -- TIME(p) / TIMESTAMP(p) WITH | WITHOUT TIME ZONE (gram.y ConstDatetime)
      if (is_kw("WITH") or is_kw("WITHOUT")) and is_word("TIME", 1) and is_word("ZONE", 2) then
        local w = peek().value:upper()
        i = i + 3
        text = text .. " " .. w .. " TIME ZONE"
      end
    end
    return text
  end

  -- A column's type: words (DOUBLE PRECISION) and an optional (n) or (n, m) (parse.y
  -- typetoken), then what makes it an array's.
  -- (ends: whether the token at the cursor ends the name begun; foreign: a foreign table's
  -- column)
  function type_name(ends, foreign)
    local text = base_type(ends, foreign)
    if text and is_word("CHARACTER") and is_kw("SET", 1) then
      -- (9075-2 6.1) CHARACTER SET [db.]name
      i = i + 2
      local at = peek().pos
      qualified()
      text = text .. " CHARACTER SET " .. sql:sub(at, toks[i - 1].stop)
      require("flatql.charset").split(text)
    end
    return text and text .. array_suffix()
  end

  -- An indexed-column list: ( name [COLLATE c] [ASC|DESC], ... ) (parse.y sortlist), and the
  -- period of a key's last element, p WITHOUT OVERLAPS (the standard's T181).
  local function key_columns()
    local open = peek()
    expect_op("(")
    local cols, period = {}, nil
    repeat
      local c = { name = (name(true)) }
      if is_kw("WITHOUT") and is_word("OVERLAPS", 1) then
        if not cols[1] then
          fail_at(open, "SYNTAX", "a constraint using WITHOUT OVERLAPS needs a column too")
        end
        i, period = i + 2, c.name
        break
      end
      if accept_kw("COLLATE") then
        c.collate = (qualified(true))
      end
      if accept_kw("ASC") then
        c.desc = false
      elseif accept_kw("DESC") then
        c.desc = true
      end
      cols[#cols + 1] = c
    until not accept_op(",")
    if is_kw("AUTOINCREMENT") then
      unsupported(peek(), "AUTOINCREMENT in a table constraint")
    end
    expect_op(")")
    return cols, period
  end

  -- PERIOD FOR p (start, end) (the standard's <table period definition>, T181).
  local function is_period()
    return is_word("PERIOD") and is_kw("FOR", 1)
  end

  local function period_def()
    local t = peek()
    i = i + 2
    local system = is_word("SYSTEM_TIME") or nil -- the system's (T180)
    local per = { line = t.line, col = t.col, system = system, name = name(true) }
    per.name = system and "SYSTEM_TIME" or per.name
    expect_op("(")
    per.from = name(true)
    expect_op(",")
    per.to = name(true)
    expect_op(")")
    return per
  end

  -- PERIOD p, the last of a FOREIGN KEY's columns or of those it references: p, or nil.
  local function key_period()
    local n = peek(1)
    if is_word("PERIOD") and (n.type == "id" or n.type == "keyword") then
      i = i + 1
      return name(true)
    end
    return nil
  end

  -- A constraint's ON CONFLICT alg (parse.y onconf), or nil.
  local function conflict_clause()
    if is_kw("ON") and is_kw("CONFLICT", 1) then
      i = i + 2
      return conflict_algorithm()
    end
    return nil
  end

  -- CHECK (expr): the expression, its text (inside the parentheses, trimmed: the name of
  -- an unnamed constraint, build.c sqlite3AddCheckConstraint) and the constraint's name.
  -- DEFAULT's value (parse.y ccons ::= DEFAULT ...): (expr), a signed literal, a literal,
  -- or a name as a string; and its text.
  local function default_value()
    local from = peek()
    local e
    if accept_op("(") then
      e = parse_expr()
      expect_op(")")
    elseif is_op("-") or is_op("+") then
      local sign = peek().value
      i = i + 1
      local lit = prefix()
      if lit.kind ~= "literal" then
        syntax(from)
      end
      e = sign == "-" and { kind = "unary", op = "-", expr = lit } or lit
    elseif (is_word("ARRAY") or is_word("MULTISET")) and peek(1).quoted == "[" then
      e = prefix()
      e.assigned = true
    elseif (is_word("LOCALTIME") or is_word("LOCALTIMESTAMP")) and not peek().quoted then
      -- the standard's values, as CURRENT_TIMESTAMP (PostgreSQL's)
      e = prefix()
    elseif is_name() and not is_op("(", 1) then
      -- DEFAULT name: the name as a string (parse.y ccons ::= DEFAULT scantok id)
      local v = name()
      e = { kind = "literal", value = v, bare = true }
    else
      e = prefix()
      if e.kind ~= "literal" and from.type ~= "introducer" then
        syntax(from)
      end
    end
    return e, sql:sub(from.pos, toks[i - 1].stop)
  end

  local function check_constraint(s, cname)
    expect_kw("CHECK")
    local open = peek()
    expect_op("(")
    local e = xml_expr()
    local close = peek()
    expect_op(")")
    local text = sql:sub(open.stop + 1, close.pos - 1):gsub("^%s+", ""):gsub("%s+$", "")
    s.checks[#s.checks + 1] = { expr = e, sql = text, name = cname }
  end

  -- REFERENCES t [(columns)] [ON DELETE | UPDATE action | MATCH name]... of the child
  -- columns cols (names) into s.foreign_keys (parse.y refargs; build.c
  -- sqlite3CreateForeignKey). An action is "set null", "set default", "cascade",
  -- "restrict" or "no action" (nil when none is said: NO ACTION); MATCH FULL is fk.match
  -- "full". column: a column's constraint (one parent column at most).
  local function references(s, cols, cname, column)
    local t = peek()
    expect_kw("REFERENCES")
    local fk = { name = cname, columns = cols, column = column, line = t.line, col = t.col }
    fk.table = name(true)
    if accept_op("(") then
      fk.ref_columns = {}
      repeat
        fk.ref_period = fk.ref_columns[1] and key_period()
        if fk.ref_period then
          break
        end
        fk.ref_columns[#fk.ref_columns + 1] = name(true)
      until not accept_op(",")
      expect_op(")")
    end
    if fk.ref_columns and column and #fk.ref_columns ~= 1 then
      fail_at(
        t,
        "ERROR",
        "foreign key on %s should reference only one column of table %s",
        cols[1],
        fk.table
      )
    elseif fk.ref_columns and #fk.ref_columns ~= #cols then
      fail_at(
        t,
        "ERROR",
        "number of columns in foreign key does not match the number of columns in the "
          .. "referenced table"
      )
    end
    while true do
      if accept_kw("ON") then
        local which
        if accept_kw("DELETE") then
          which = "on_delete"
        elseif accept_kw("UPDATE") then
          which = "on_update"
        else
          syntax()
        end
        local action
        if accept_kw("SET") then
          if accept_kw("NULL") then
            action = "set null"
          else
            expect_kw("DEFAULT")
            action = "set default"
          end
        elseif accept_kw("CASCADE") then
          action = "cascade"
        elseif accept_kw("RESTRICT") then
          action = "restrict"
        else
          expect_kw("NO")
          expect_kw("ACTION")
          action = "no action"
        end
        fk[which] = action ~= "no action" and action or nil
      elseif is_kw("MATCH") then
        -- MATCH SIMPLE (the default) | FULL (a key all NULL or none) | PARTIAL (its values
        -- not NULL are a parent row's; not PostgreSQL's): the standard's MATCH, not flagged
        peek().named = true
        local m = peek(1)
        local w = (m.type == "id" or m.type == "keyword") and not m.quoted and m.value:upper()
        if w == "FULL" then
          fk.match = "full"
        elseif w == "PARTIAL" then
          fk.match = "partial"
        elseif w ~= "SIMPLE" then
          syntax(m)
        end
        i = i + 2
      else
        break
      end
    end
    s.foreign_keys = s.foreign_keys or {}
    s.foreign_keys[#s.foreign_keys + 1] = fk
    return fk
  end

  -- INITIALLY DEFERRED | IMMEDIATE, when it is next: whether DEFERRED; nil without one.
  local function check_time()
    if not accept_kw("INITIALLY") then
      return nil
    elseif accept_kw("DEFERRED") then
      return true
    end
    expect_kw("IMMEDIATE")
    return false
  end

  local function is_deferral()
    return is_kw("DEFERRABLE")
      or (is_kw("NOT") and is_kw("DEFERRABLE", 1))
      or (is_kw("INITIALLY") and (is_kw("DEFERRED", 1) or is_kw("IMMEDIATE", 1)))
  end

  -- [NOT] DEFERRABLE and INITIALLY DEFERRED | IMMEDIATE, either first or alone (the
  -- standard's <constraint characteristics>, 9075-2 10.8; parse.y defer_subclause has the
  -- first order only): whether a constraint is deferred (nil when none follows), and
  -- whether it is deferrable, as INITIALLY DEFERRED alone says. NOT DEFERRABLE INITIALLY
  -- DEFERRED is not deferrable (SQLite's; the other way round is refused, as PostgreSQL
  -- and the standard do).
  local function defer_clause()
    local t = peek()
    local late = check_time()
    local first = late ~= nil
    if is_kw("NOT") and is_kw("DEFERRABLE", 1) then
      if late then
        fail_at(t, "SYNTAX", "constraint declared INITIALLY DEFERRED must be DEFERRABLE")
      end
      i = i + 2
      if not first then
        check_time()
      end
      return false, false
    elseif accept_kw("DEFERRABLE") then
      if not first then
        late = check_time()
      end
      return late or false, true
    end
    return late, late or false
  end

  -- [NOT] ENFORCED (the standard's <constraint enforcement>, F492; PostgreSQL's) after a
  -- CHECK or a FOREIGN KEY c (c.enforced, nil when none follows). kind: what a constraint
  -- that is always enforced is called, which refuses it.
  local function enforcement(c, kind)
    local t = peek()
    local on = is_word("ENFORCED")
    if not on and not (is_kw("NOT") and is_word("ENFORCED", 1)) then
      return false
    end
    if kind then
      local mark = on and "ENFORCED" or "NOT ENFORCED"
      fail_at(t, "UNSUPPORTED", "%s constraints cannot be marked %s", kind, mark)
    end
    i = i + (on and 1 or 2)
    c.enforced = on
    return true
  end

  -- CREATE ASSERTION [db.]name CHECK (condition) [characteristics], DROP ASSERTION [db.]name
  -- [CASCADE | RESTRICT] (the standard's F521, 9075-2 11.47, 11.48), after ASSERTION.
  local function parse_assertion(w)
    local s = { kind = w .. "_assertion" }
    s.schema, s.name = qualified()
    if w == "drop" then
      if accept_kw("CASCADE") then
        s.cascade = true
      else
        accept_kw("RESTRICT")
      end
      return s
    end
    local tmp = { checks = {} }
    check_constraint(tmp)
    s.expr, s.check = tmp.checks[1].expr, tmp.checks[1].sql
    s.deferred, s.deferrable = defer_clause()
    enforcement(s, "ASSERTION")
    return s
  end

  -- A PRIMARY KEY's or UNIQUE's deferral (u.deferrable): "deferred" (INITIALLY DEFERRED:
  -- checked at COMMIT), "immediate" (checked at the statement's end), nil (NOT DEFERRABLE,
  -- the default: checked at each row). PostgreSQL's, not SQLite's (which has none).
  local function key_deferral(u)
    local deferred, deferrable = defer_clause()
    u.deferrable = deferrable and (deferred and "deferred" or "immediate") or nil
  end

  -- A column definition (parse.y columnname carglist) into s: its constraints go to
  -- s.primary_key, s.unique and s.checks as a table's would.
  -- SQL/MED's OPTIONS (...), or nil.
  local function generic_options(alter)
    if not is_word("OPTIONS") then
      return nil
    end
    return later_parsers().generic(alter)
  end

  local function column_def(s)
    local c = { notnull = false, unique = false, autoincrement = false }
    local nt
    c.name, c.quoted, nt = name(true)
    c.line, c.col = nt.line, nt.col
    local t0 = peek()
    if s.of then -- name [WITH OPTIONS] ... (S051)
      if accept_kw("WITH") then
        expect_word("OPTIONS")
      end
      c.scope = later_parsers("type").scope()
    else
      c.type = type_name(nil, s.foreign)
    end
    c.tytok = c.type and { pos = t0.pos, stop = toks[i - 1].stop, quoted = t0.quoted } or nil
    local ccname -- holds for the column's next constraints too (build.c sqlite3AddColumn)
    local kname -- the CONSTRAINT name right before a PRIMARY KEY or UNIQUE: theirs
    local last -- the constraint just read: a PRIMARY KEY's or UNIQUE's table, or "check"
    local able -- the CHECK or FOREIGN KEY just read, [NOT] ENFORCED's
    while true do
      local t = peek()
      local prev = last
      local key_name = kname
      local enforceable = able
      last, kname, able = nil, nil, nil
      if accept_kw("CONSTRAINT") then
        ccname = name(true)
        kname = ccname
      elseif is_word("ENFORCED") or (is_kw("NOT") and is_word("ENFORCED", 1)) then
        if enforceable then
          enforcement(enforceable)
        else -- parse_utilcmd.c transformConstraintAttrs
          local mark = is_kw("NOT") and "NOT ENFORCED" or "ENFORCED"
          fail_at(t, "SYNTAX", "misplaced %s clause", mark)
        end
      elseif is_kw("NOT") and not is_kw("DEFERRABLE", 1) then
        i = i + 1
        expect_kw("NULL")
        c.notnull = true
        c.notnull_conflict = conflict_clause() -- the last one's (build.c sqlite3AddNotNull)
      elseif accept_kw("NULL") then
        conflict_clause() -- does nothing (parse.y ccons ::= NULL onconf)
      elseif accept_kw("PRIMARY") then
        expect_kw("KEY")
        if c.pk or s.primary_key then
          fail_at(t, "ERROR", 'table "%s" has more than one primary key', s.name)
        elseif c.generated then
          fail_at(t, "ERROR", "generated columns cannot be part of the PRIMARY KEY")
        end
        c.pk = {}
        if accept_kw("ASC") then
          c.pk.order = "ASC"
        elseif accept_kw("DESC") then
          c.pk.order = "DESC"
        end
        local conflict = conflict_clause()
        if accept_kw("AUTOINCREMENT") then
          c.autoincrement = true
        end
        s.primary_key = {
          columns = { { name = c.name, desc = c.pk.order == "DESC" } },
          conflict = conflict,
          name = key_name,
        }
        last = s.primary_key
      elseif accept_kw("UNIQUE") then
        c.unique = true
        s.unique[#s.unique + 1] = {
          columns = { { name = c.name } },
          nulls_not_distinct = null_treatment(),
          conflict = conflict_clause(),
          name = key_name,
        }
        last = s.unique[#s.unique]
      elseif accept_kw("DEFAULT") then
        if c.generated then
          fail_at(t, "ERROR", "cannot use DEFAULT on a generated column")
        elseif c.identity then
          -- parse_utilcmd.c transformColumnDefinition
          fail_at(
            t,
            "ERROR",
            'both default and identity specified for column "%s" of table "%s"',
            c.name,
            s.name
          )
        end
        c.default, c.default_sql = default_value()
      elseif accept_kw("COLLATE") then
        c.collate = (qualified(true))
      elseif is_kw("CHECK") then
        check_constraint(s, ccname)
        s.checks[#s.checks].column = c -- dropped with it (ALTER TABLE ... DROP COLUMN)
        last, able = "check", s.checks[#s.checks]
      elseif is_kw("REFERENCES") then
        able = references(s, { c.name }, ccname, true)
      elseif is_deferral() and prev then
        -- right after PRIMARY KEY or UNIQUE: theirs (PostgreSQL's); a CHECK is never
        -- deferrable (PostgreSQL refuses it too)
        if prev == "check" then
          unsupported(t, "a deferrable CHECK constraint")
        end
        key_deferral(prev)
      elseif is_deferral() then
        -- the table's latest foreign key's (build.c sqlite3DeferForeignKey); INITIALLY, not
        -- SQLite's, only right after it (parse_utilcmd.c transformConstraintAttrs)
        if is_kw("INITIALLY") and not (enforceable and enforceable.deferred == nil) then
          fail_at(t, "SYNTAX", "misplaced INITIALLY %s clause", peek(1).value:upper())
        end
        local d, deferrable = defer_clause()
        local fks = s.foreign_keys
        if fks and fks[#fks] then
          fks[#fks].deferred, fks[#fks].deferrable = d, deferrable
          able = enforceable -- [NOT] ENFORCED comes after it
        end
      elseif s.foreign and is_word("OPTIONS") then
        -- A foreign table column's OPTIONS (gram.y columnDef: after the type, PG's place;
        -- taken among the constraints too).
        if c.fdw_options then
          syntax()
        end
        c.fdw_options = generic_options()
      elseif
        is_kw("GENERATED")
        and (is_kw("BY", 1) or (is_kw("ALWAYS", 1) and is_kw("AS", 2) and is_word("IDENTITY", 3)))
      then
        -- GENERATED ALWAYS | BY DEFAULT AS IDENTITY [(options)] (PostgreSQL's gram.y
        -- ColConstraintElem; parse_utilcmd.c transformColumnDefinition's checks)
        i = i + 1
        local when = "always"
        if accept_kw("BY") then
          expect_kw("DEFAULT")
          when = "by default"
        else
          expect_kw("ALWAYS")
        end
        expect_kw("AS")
        expect_word("IDENTITY")
        local options = {}
        if accept_op("(") then
          options = later_parsers().seq_options(true)
          expect_op(")")
        end
        local why = c.identity and 'multiple identity specifications for column "%s" of table "%s"'
          or c.default and 'both default and identity specified for column "%s" of table "%s"'
          or c.generated
            and 'both identity and generation expression specified for column "%s" of table "%s"'
        if why then
          fail_at(t, "ERROR", why, c.name, s.name)
        end
        c.identity = { when = when, options = options }
      elseif is_kw("GENERATED") and is_kw("ALWAYS", 1) and is_kw("AS", 2) and is_kw("ROW", 3) then
        -- GENERATED ALWAYS AS ROW START | ROW END (T180, 9075-2 11.4): NOT NULL too
        i = i + 4
        if c.system or c.default or c.identity or c.generated then
          fail_at(t, "ERROR", 'column "%s" has two ways to get its value', c.name)
        end
        if accept_word("START") then
          c.system = "start"
        else
          expect_kw("END")
          c.system = "end"
        end
        c.notnull = true
      elseif is_kw("GENERATED") or is_kw("AS") then
        -- [GENERATED ALWAYS] AS (expr) [VIRTUAL | STORED] (parse.y generated, build.c:2075
        -- sqlite3AddGenerated)
        if accept_kw("GENERATED") then
          expect_kw("ALWAYS")
        end
        expect_kw("AS")
        if c.identity then
          fail_at(
            t,
            "ERROR",
            'both identity and generation expression specified for column "%s" of table "%s"',
            c.name,
            s.name
          )
        elseif c.default then
          fail_at(t, "ERROR", "cannot use DEFAULT on a generated column")
        elseif c.generated then
          fail_at(t, "ERROR", 'error in generated column "%s"', c.name)
        end
        expect_op("(")
        local from = peek()
        local e = xml_expr()
        local text = sql:sub(from.pos, toks[i - 1].stop)
        expect_op(")")
        local stored = false
        if is_name() and peek().value:upper() == "STORED" then
          i, stored = i + 1, true
        elseif is_name() and peek().value:upper() == "VIRTUAL" then
          i = i + 1
        end
        c.generated = { expr = e, sql = text, stored = stored }
        if c.pk then
          fail_at(t, "ERROR", "generated columns cannot be part of the PRIMARY KEY")
        end
      else
        break
      end
    end
    s.columns[#s.columns + 1] = c
    return c
  end

  -- A table's PRIMARY KEY (...) or UNIQUE (...) named cname, into s.primary_key or s.unique.
  local function table_key(s, cname)
    local t = peek()
    local k = { name = cname }
    if accept_kw("PRIMARY") then
      expect_kw("KEY")
      if s.primary_key then
        fail_at(t, "ERROR", 'table "%s" has more than one primary key', s.name)
      end
      s.primary_key = k
    else
      expect_kw("UNIQUE")
      s.unique[#s.unique + 1] = k
      k.nulls_not_distinct = null_treatment()
    end
    local v = peek(1)
    k.columns, k.period = key_columns()
    if k ~= s.primary_key and v.type == "id" and not v.quoted and v.value:upper() == "VALUE" then
      -- UNIQUE (VALUE): the entire row, unless a column is named so (catalog.entire_key)
      local c = k.columns[1]
      k.value = #k.columns == 1 and not c.collate and c.desc == nil or nil
    end
    if k.period and is_kw("ON") then
      unsupported(peek(), "ON CONFLICT of a constraint WITHOUT OVERLAPS")
    end
    k.conflict = conflict_clause()
    key_deferral(k)
    enforcement(k, k == s.primary_key and "PRIMARY KEY" or "UNIQUE")
    return k
  end

  -- A table's FOREIGN KEY (...) REFERENCES ... named cname, into s.foreign_keys. Its
  -- columns are s.columns', or any (they are known when it is run).
  local function table_foreign_key(s, cname, any)
    local t = peek()
    expect_kw("FOREIGN")
    expect_kw("KEY")
    expect_op("(")
    local cols = {}
    local period ---@type string?
    repeat
      period = cols[1] and key_period() or nil
      if period then
        break
      end
      local n = name(true)
      local found = any
      for _, c in ipairs(s.columns) do
        found = found or c.name:lower() == n:lower()
      end
      if not found then
        fail_at(t, "ERROR", 'unknown column "%s" in foreign key definition', n)
      end
      cols[#cols + 1] = n
    until not accept_op(",")
    expect_op(")")
    local fk = references(s, cols, cname, false)
    fk.period = period
    if (fk.period == nil) ~= (fk.ref_period == nil) then
      -- 11.8 SR 2 a (parse.y and tablecmds.c ATAddForeignKeyConstraint say so too)
      fail_at(
        t,
        "ERROR",
        "foreign key uses PERIOD on the %s table but not the %s table",
        fk.period and "referencing" or "referenced",
        fk.period and "referenced" or "referencing"
      )
    end
    for _, on in ipairs(fk.period and { "on_delete", "on_update" } or {}) do
      if fk[on] and fk[on] ~= "restrict" then -- SR 2 b
        fail_at(
          t,
          "ERROR",
          "unsupported %s action for foreign key constraint using PERIOD",
          on:gsub("_", " "):upper()
        )
      end
    end
    fk.deferred, fk.deferrable = defer_clause()
    enforcement(fk)
    return fk
  end

  -- ALTER TABLE [db.]t ... (parse.y:1892, SQLite 3.54): RENAME TO, RENAME [COLUMN],
  -- ADD [COLUMN], DROP [COLUMN], ADD [CONSTRAINT name] CHECK, DROP CONSTRAINT,
  -- the standard's ADD [CONSTRAINT name] PRIMARY KEY | UNIQUE | FOREIGN KEY and ALTER
  -- CONSTRAINT name [NOT] ENFORCED,
  -- ALTER [COLUMN] c SET / DROP NOT NULL.
  local function parse_alter_table(start, foreign, matview)
    local s = { kind = "alter_table", line = start.line, col = start.col, foreign = foreign }
    if (foreign or matview) and accept_kw("IF") then
      expect_kw("EXISTS")
      s.if_exists = true
    end
    s.schema, s.table = qualified()
    if matview then
      -- ALTER MATERIALIZED VIEW [IF EXISTS] [db.]v RENAME [COLUMN] a TO b | RENAME TO n
      -- (gram.y RenameStmt); its other forms are PostgreSQL's storage's.
      s.matview = true
      if not is_kw("RENAME") then
        unsupported(peek(), "ALTER MATERIALIZED VIEW other than RENAME")
      end
    end
    local function check_def(cname)
      local tmp = { checks = {} }
      check_constraint(tmp, cname)
      s.action, s.check = "add_check", tmp.checks[1]
      conflict_clause() -- does nothing, as a table CHECK's
      enforcement(s.check)
    end
    if is_word("OPTIONS") then
      -- A foreign table's OPTIONS (gram.y alter_table_cmd: alter_generic_options).
      s.action, s.options = "options", generic_options(true)
    elseif accept_kw("RENAME") then
      if accept_kw("TO") then
        s.action = "rename_table"
        s.new, s.new_quoted = name(true)
      else
        accept_kw("COLUMN")
        s.action = "rename_column"
        s.column = name(true)
        expect_kw("TO")
        s.new, s.new_quoted = name(true)
      end
    elseif accept_kw("ADD") then
      local cname
      if accept_kw("CONSTRAINT") then
        cname = name(true)
      end
      if is_kw("PRIMARY") or is_kw("UNIQUE") then
        local tmp = { name = s.table, unique = {} }
        s.action, s.key = "add_key", table_key(tmp, cname)
        s.key.origin = tmp.primary_key and "pk" or "u"
      elseif is_kw("FOREIGN") then
        s.action = "add_foreign_key"
        s.foreign_key = table_foreign_key({ name = s.table, columns = {} }, cname, true)
      elseif cname or is_kw("CHECK") then
        check_def(cname)
      elseif is_word("SYSTEM") and is_word("VERSIONING", 1) then -- not a column "system"
        i = i + 2
        s.action = "add_versioning"
      elseif is_period() then
        s.action, s.period = "add_period", period_def()
        -- PERIOD FOR SYSTEM_TIME (s, e) ADD [COLUMN] s ... ADD [COLUMN] e ... (11.27)
        while s.period.system and #(s.adds or {}) < 2 and accept_kw("ADD") do
          accept_kw("COLUMN")
          local tmp = { columns = {}, unique = {}, checks = {}, name = s.table }
          tmp.def = column_def(tmp)
          s.adds = s.adds or {}
          s.adds[#s.adds + 1] = tmp
        end
      else
        accept_kw("COLUMN")
        local tmp = { columns = {}, unique = {}, checks = {}, name = s.table, foreign = foreign }
        local c = column_def(tmp)
        s.action, s.def = "add_column", c
        s.primary_key, s.unique, s.checks = tmp.primary_key, tmp.unique, tmp.checks
        s.foreign_keys = tmp.foreign_keys
      end
    elseif accept_kw("DROP") then
      if accept_kw("CONSTRAINT") then
        s.action = "drop_constraint"
        s.name = name(true)
        s.cascade = drop_behavior()
      elseif is_word("SYSTEM") and is_word("VERSIONING", 1) then
        i = i + 2
        s.action = "drop_versioning"
        s.cascade = drop_behavior()
      elseif is_period() then
        i = i + 2
        s.action, s.name = "drop_period", name(true)
        s.cascade = drop_behavior()
      else
        accept_kw("COLUMN")
        s.action = "drop_column"
        s.column = name(true)
        s.cascade = drop_behavior()
      end
    elseif is_kw("ALTER") and is_kw("CONSTRAINT", 1) then
      i = i + 2
      s.action = "alter_constraint"
      s.name = name(true)
      if not enforcement(s) then
        if is_kw("DEFERRABLE") or is_kw("NOT") or is_kw("INITIALLY") then
          unsupported(peek(), "ALTER CONSTRAINT ... DEFERRABLE")
        end
        syntax()
      end
    elseif accept_kw("ALTER") then
      accept_kw("COLUMN")
      s.column = name(true)
      -- [SET DATA] TYPE t [COLLATE c] [USING expr] (gram.y alter_table_cmd: ALTER
      -- opt_column ColId opt_set_data TYPE_P Typename opt_collate_clause alter_using).
      local function set_type()
        s.action = "set_type"
        local t0 = peek()
        s.type = type_name()
        s.tytok = { pos = t0.pos, stop = toks[i - 1].stop, quoted = t0.quoted }
        if not s.type then
          syntax()
        end
        if accept_kw("COLLATE") then
          s.collate = (qualified(true))
        end
        if accept_kw("USING") then
          local from = peek()
          s.using = parse_expr()
          s.using_sql = sql:sub(from.pos, toks[i - 1].stop)
        end
      end
      if is_word("OPTIONS") then
        s.action, s.options = "column_options", generic_options(true)
      elseif is_word("TYPE") then
        i = i + 1
        set_type()
      elseif is_kw("ADD") and is_kw("GENERATED", 1) then
        -- ADD GENERATED ALWAYS | BY DEFAULT AS IDENTITY [(options)] (gram.y alter_table_cmd)
        i = i + 2
        local when = "always"
        if accept_kw("BY") then
          expect_kw("DEFAULT")
          when = "by default"
        else
          expect_kw("ALWAYS")
        end
        expect_kw("AS")
        expect_word("IDENTITY")
        local options = {}
        if accept_op("(") then
          options = later_parsers().seq_options(true)
          expect_op(")")
        end
        s.action, s.identity = "add_identity", { when = when, options = options }
      elseif
        is_word("RESTART")
        or (
          is_kw("SET")
          and not (is_kw("DEFAULT", 1) or is_kw("NOT", 1) or is_word("DATA", 1))
          and not is_word("TYPE", 1)
        )
      then
        -- RESTART [[WITH] n] | SET GENERATED ALWAYS | BY DEFAULT | SET option, ...
        -- (gram.y alter_identity_column_option_list)
        s.action, s.identity = "set_identity", { options = {} }
        local o = s.identity.options
        while true do
          local t = peek()
          if is_word("RESTART") then
            later_parsers().seq_option(o)
          elseif accept_kw("SET") then
            if accept_kw("GENERATED") then
              if o.generated then
                fail_at(t, "ERROR", "conflicting or redundant options") -- tablecmds.c:9082
              end
              if accept_kw("BY") then
                expect_kw("DEFAULT")
                o.generated = "by default"
              else
                expect_kw("ALWAYS")
                o.generated = "always"
              end
            else
              local at = peek()
              local w = at.value and tostring(at.value):lower()
              if not later_parsers().seq_option(o) then
                syntax(at)
              elseif w == "as" or w == "restart" or w == "owned" or w == "sequence" then
                local opt = (w == "owned" and "owned_by")
                  or (w == "sequence" and "sequence_name")
                  or w
                fail_at(at, "ERROR", 'sequence option "%s" not supported here', opt)
              end
            end
          else
            break
          end
        end
      elseif is_kw("ADD") and is_word("SCOPE", 1) then
        i = i + 1
        s.action, s.scope = "add_scope", later_parsers("type").scope() or syntax(peek(1))
      elseif accept_kw("DROP") then
        if accept_word("SCOPE") then
          s.action, s.cascade = "drop_scope", drop_behavior()
        elseif accept_word("IDENTITY") then
          s.action = "drop_identity"
          if accept_kw("IF") then
            expect_kw("EXISTS")
            s.if_exists = true
          end
        elseif accept_kw("DEFAULT") then
          s.action = "drop_default"
        elseif accept_word("EXPRESSION") then
          -- DROP EXPRESSION [IF EXISTS] (the standard's F385, PostgreSQL's)
          s.action = "drop_expression"
          if accept_kw("IF") then
            expect_kw("EXISTS")
            s.if_exists = true
          end
        else
          expect_kw("NOT")
          expect_kw("NULL")
          s.action = "drop_not_null"
        end
      else
        expect_kw("SET")
        if accept_kw("DEFAULT") then
          -- PostgreSQL's a_expr, kept in parentheses unless a literal (CREATE TABLE's
          -- DEFAULT takes no more).
          local from = peek()
          s.action, s.default = "set_default", parse_expr()
          s.default.assigned = true
          s.default_sql = sql:sub(from.pos, toks[i - 1].stop)
        elseif accept_word("DATA") then
          if not is_word("TYPE") then
            syntax()
          end
          i = i + 1
          set_type()
        else
          expect_kw("NOT")
          expect_kw("NULL")
          s.action = "set_not_null"
          s.conflict = conflict_clause()
        end
      end
    else
      syntax()
    end
    return s
  end

  local table_options
  local function parse_create_table(start, temp, foreign)
    local s = {
      kind = "create_table",
      temp = temp,
      foreign = foreign,
      columns = {},
      unique = {},
      checks = {},
      with = {},
    }
    if accept_kw("IF") then
      expect_kw("NOT")
      expect_kw("EXISTS")
      s.if_not_exists = true
    end
    s.schema, s.name = qualified()
    if not foreign and is_word("OF") and is_name(1) then
      s.of = later_parsers("type").of_type()
    end
    if foreign and not is_op("(") then
      syntax()
    elseif s.of and not is_op("(") then
      table_options(s)
      s.line, s.col = start.line, start.col
      return s
    elseif not is_op("(") then
      -- CREATE TABLE t [USING fmt [WITH (...)]] AS SELECT ... (parse.y create_table_args;
      -- USING and WITH are flatql's, as after a column list)
      table_options(s)
      expect_kw("AS")
      s.as_select = query_before_data()
      if accept_kw("WITH") then
        -- WITH [NO] DATA (the standard's T172): NO DATA makes the table only.
        s.no_data = accept_kw("NO") or nil
        expect_word("DATA")
      end
      s.line, s.col = start.line, start.col
      return s
    end
    expect_op("(")
    local in_tcons = false
    repeat
      local cname -- a table constraint's name: CHECK's is recorded (parse.y tcons)
      if accept_kw("CONSTRAINT") then
        cname = name(true)
      end
      if is_kw("PRIMARY") or is_kw("UNIQUE") or is_kw("CHECK") or is_kw("FOREIGN") then
        in_tcons = true
        if is_kw("PRIMARY") or is_kw("UNIQUE") then
          table_key(s, cname)
        elseif is_kw("CHECK") then
          check_constraint(s, cname)
          -- parse.y tcons: a table CHECK takes ON CONFLICT, which does nothing (a CHECK
          -- that fails is resolved by the statement's algorithm).
          conflict_clause()
          if is_deferral() then
            unsupported(peek(), "a deferrable CHECK constraint")
          end
          enforcement(s.checks[#s.checks])
        else
          -- a LIKE's columns, and a type's, are known when it is run
          table_foreign_key(s, cname, s.likes ~= nil or s.of ~= nil)
        end
      elseif not s.of and is_period() then
        s.periods = s.periods or {}
        s.periods[#s.periods + 1] = period_def()
      elseif in_tcons and not s.of then
        syntax()
      elseif is_kw("LIKE") and not s.of then
        -- LIKE t [INCLUDING | EXCLUDING DEFAULTS | IDENTITY | GENERATED]... (the standard's
        -- <like clause>, T171 and T173; gram.y TableLikeClause): t's columns, put here by
        -- the executor (a column named like is written "like").
        local t = peek()
        if foreign then
          unsupported(t, "LIKE in CREATE FOREIGN TABLE")
        end
        i = i + 1
        local like = { position = #s.columns, include = {}, line = t.line, col = t.col }
        like.schema, like.name = qualified()
        while is_word("INCLUDING") or is_word("EXCLUDING") do
          local on = peek().value:upper() == "INCLUDING"
          i = i + 1
          local o = peek()
          local w = (o.type == "id" or o.type == "keyword") and not o.quoted and o.value:upper()
          if w == "DEFAULTS" or w == "IDENTITY" or w == "GENERATED" then
            like.include[w:lower()] = on
            i = i + 1
          elseif o.type == "id" or o.type == "keyword" then
            unsupported(o, "LIKE ... INCLUDING " .. o.value:upper())
          else
            syntax(o)
          end
        end
        s.likes = s.likes or {}
        s.likes[#s.likes + 1] = like
      else
        if not (s.of and later_parsers("type").ref_is(s)) then
          column_def(s)
        end
      end
      -- table constraints need no comma between them (parse.y tconscomma)
      local next_tcons = in_tcons
        and (
          is_kw("CONSTRAINT")
          or is_kw("PRIMARY")
          or is_kw("UNIQUE")
          or is_kw("CHECK")
          or is_kw("FOREIGN")
        )
    until not (accept_op(",") or next_tcons)
    expect_op(")")
    if foreign then
      -- CREATE FOREIGN TABLE ... SERVER s [OPTIONS (...)] (gram.y CreateForeignTableStmt);
      -- keys are refused as parse_utilcmd.c:923 refuses them.
      local what = s.primary_key and "primary key"
        or #s.unique > 0 and "unique"
        or s.foreign_keys and #s.foreign_keys > 0 and "foreign key"
      if what then
        fail_at(start, "ERROR", "%s constraints are not supported on foreign tables", what)
      end
      if not accept_word("SERVER") then
        syntax()
      end
      s.server = (name(true))
      s.options = generic_options()
    else
      table_options(s)
    end
    s.line, s.col = start.line, start.col
    return s
  end

  -- A name as written: in its quotes when quoted.
  local function option_text(t)
    if t.quoted then
      local q = t.quoted
      local close = q == "[" and "]" or q
      return q .. t.value:gsub(close, close .. close) .. close
    end
    return t.value
  end

  -- Table options: SQLite's (STRICT, WITHOUT ROWID) and flatql's (USING, WITH).
  function table_options(s)
    -- SQLite's options are separated by commas (parse.y table_option_set); flatql's need
    -- none. A comma is followed by an option.
    local first, comma = true, false
    while true do
      local sqlite_option = is_kw("WITHOUT")
        or is_name() and not is_kw("USING") and not is_kw("WITH")
      if sqlite_option and not (first or comma) then
        syntax(peek())
      end
      first = false
      if is_kw("ON") and is_kw("COMMIT", 1) then
        -- ON COMMIT PRESERVE ROWS | DELETE ROWS | DROP (the standard's F531, PostgreSQL's
        -- DROP): of a temporary table.
        local t = peek()
        i = i + 2
        if not s.temp then
          fail_at(t, "ERROR", "ON COMMIT can only be used on temporary tables")
        elseif accept_kw("DROP") then
          s.on_commit = "drop"
        else
          if accept_word("PRESERVE") then
            s.on_commit = "preserve"
          else
            expect_kw("DELETE")
            s.on_commit = "delete"
          end
          expect_kw("ROWS")
        end
      elseif accept_kw("USING") then
        nonstd("USING (a table's format)")
        s.using = name(true)
      elseif is_kw("WITH") and is_word("SYSTEM", 1) and is_word("VERSIONING", 2) then
        if s.as_select or s.versioning then
          syntax(peek(1))
        end
        i = i + 3
        s.versioning = true -- (the standard's T180)
      elseif accept_kw("WITH") then
        nonstd("WITH (a table's options)")
        expect_op("(")
        repeat
          local k = name(true)
          expect_op("=")
          local t = peek()
          local v
          if t.type == "string" or t.type == "integer" or t.type == "float" then
            i = i + 1
            v = t.value
          elseif is_name() then
            v = name()
          else
            syntax(t)
          end
          s.with[#s.with + 1] = { key = k, value = v }
        until not accept_op(",")
        expect_op(")")
      elseif is_kw("WITHOUT") then
        -- WITHOUT ROWID (parse.y table_option: WITHOUT nm, compared as written).
        local t = peek(1)
        if not is_name(1) then
          syntax(t)
        elseif t.quoted or t.value:upper() ~= "ROWID" then
          fail_at(t, "ERROR", "unknown table option: %s", option_text(t))
        end
        i = i + 2
        s.without_rowid = true
        nonstd("WITHOUT ROWID")
      elseif is_name() and not peek().quoted and peek().value:upper() == "STRICT" then
        nonstd("STRICT")
        i = i + 1 -- declared tables are always strict in flatql
      elseif is_name() then
        fail_at(peek(), "ERROR", "unknown table option: %s", option_text(peek()))
      else
        if comma then
          syntax(peek())
        end
        break
      end
      comma = accept_op(",")
    end
  end

  -- CREATE [TEMP] TRIGGER [IF NOT EXISTS] [db.]name [BEFORE | AFTER | INSTEAD OF]
  -- DELETE | INSERT | UPDATE [OF columns] ON table [FOR EACH ROW] [WHEN expr] BEGIN
  -- statement; ... END (parse.y trigger_decl, trigger_cmd_list). s.trigger_sql is the
  -- text kept, "CREATE TRIGGER " and what follows TRIGGER [IF NOT EXISTS], as SQLite keeps
  -- it (trigger.c sqlite3FinishTrigger). Its statements are SELECT, INSERT, UPDATE and DELETE
  -- (without WITH, DEFAULT VALUES, RETURNING, INDEXED BY, ORDER BY or LIMIT).
  local function parse_create_trigger(start, temp)
    local s = { kind = "create_trigger", temp = temp }
    if accept_kw("IF") then
      expect_kw("NOT")
      expect_kw("EXISTS")
      s.if_not_exists = true
    end
    local from = peek()
    local ntok
    s.schema, s.name, ntok = qualified()
    s.name_text = sql:sub(ntok.pos, ntok.stop) -- as written (trigger.c's %T)
    local rest = peek() -- what follows the name
    if accept_kw("BEFORE") then
      s.timing = "before"
    elseif accept_kw("AFTER") then
      s.timing = "after"
    elseif accept_kw("INSTEAD") then
      expect_kw("OF")
      s.timing = "instead"
    else
      s.timing = "before" -- parse.y trigger_time: BEFORE when none is said
    end
    if accept_kw("DELETE") then
      s.event = "delete"
    elseif accept_kw("INSERT") then
      s.event = "insert"
    elseif accept_kw("UPDATE") then
      s.event = "update"
      if accept_kw("OF") then
        s.columns, s.column_toks = {}, {}
        repeat
          local n, _, tok = name(true)
          s.columns[#s.columns + 1] = n
          s.column_toks[#s.column_toks + 1] = tok
        until not accept_op(",")
      end
    else
      syntax()
    end
    expect_kw("ON")
    s.table_schema, s.table, s.ttok, s.tstok = qualified()
    local std_at -- what only the standard's form has
    if is_word("REFERENCING") then
      -- REFERENCING {OLD | NEW} [ROW | TABLE] [AS] name ...
      std_at = peek()
      i = i + 1
      s.refs = {}
      repeat
        local r = { which = peek().value:lower(), line = peek().line, col = peek().col }
        if not (accept_word("OLD") or accept_word("NEW")) then
          syntax()
        end
        r.table = accept_kw("TABLE") or nil
        if not r.table then
          accept_kw("ROW")
        end
        accept_kw("AS")
        r.name = name(true)
        s.refs[#s.refs + 1] = r
      until not (is_word("OLD") or is_word("NEW"))
    end
    if accept_kw("FOR") then
      expect_kw("EACH")
      if is_word("STATEMENT") then
        std_at = std_at or peek()
        i = i + 1
        s.each = "statement"
      else
        expect_kw("ROW")
        s.each = "row"
      end
    end
    if accept_kw("WHEN") then
      local at = peek()
      s.when = parse_expr()
      s.when_sql = sql:sub(at.pos, toks[i - 1].stop)
    end
    local begin = peek()
    local nv = nvar
    s.body = {}
    if not is_kw("BEGIN") or is_word("ATOMIC", 1) then
      -- The standard's triggered statement: one, or BEGIN ATOMIC statement; ... END.
      local many = is_kw("BEGIN")
      s.std, s.each = true, s.each or "statement"
      in_trigger = "standard"
      i = i + (many and 2 or 0)
      if many and is_kw("END") then
        syntax()
      end
      repeat
        local u = peek()
        local st = parse_statement()
        if not st then
          syntax(u)
        elseif not TRIGGERED[st.kind] then
          local what = st.kind:gsub("_", " "):upper()
          fail_at(u, "ERROR", "%s is not allowed in a trigger's body", what)
        end
        ---@cast st table
        st.line, st.col = st.line or u.line, st.col or u.col
        s.body[#s.body + 1] = st
        if many then
          expect_op(";")
        end
      until not many or is_kw("END")
      i = i - (many and 0 or 1)
    else
      if std_at and std_at.value:upper() == "STATEMENT" then
        syntax(std_at) -- SQLite's
      elseif std_at then
        local m =
          "REFERENCING needs the standard's trigger body: a statement or BEGIN ATOMIC ... END"
        fail_at(std_at, "ERROR", m)
      end
      nonstd("a trigger's BEGIN without ATOMIC")
      i = i + 1
    end
    in_trigger = in_trigger or true
    while not s.std do
      local u = peek()
      local st
      if is_kw("SELECT") or is_kw("VALUES") or is_kw("WITH") then
        st = parse_select()
      elseif is_kw("INSERT") then
        st = parse_insert()
      elseif is_kw("REPLACE") then
        st = parse_insert(true)
      elseif is_kw("UPDATE") then
        st = parse_update()
      elseif is_kw("DELETE") then
        st = parse_delete()
      else
        syntax(u)
      end
      st.line, st.col = u.line, u.col
      s.body[#s.body + 1] = st
      expect_op(";")
      if is_kw("END") then
        break
      end
    end
    in_trigger = false
    local stop = peek()
    i = i + 1
    if nvar > nv then
      fail_at(start, "ERROR", "trigger cannot use variables") -- attach.c:487
    end
    s.body_sql = sql:sub(begin.pos, stop.stop)
    s.trigger_sql = "CREATE TRIGGER " .. sql:sub(from.pos, stop.stop)
    s.trigger_rest = sql:sub(rest.pos, stop.stop)
    s.line, s.col = start.line, start.col
    return s
  end

  -- Functions made at their first use (later_parsers): SQL/MED's (gram.y), the standard's
  -- string forms', MERGE's, typed literals', dynamic SQL's. They are one closure, as each parse
  -- makes it anew.

  -- A ":" after a key of JSON_OBJECT (T814), which the lexer may have read as a parameter's
  -- (:x, :1, :f(x)): that token is then the ":" and the tokens of the rest.
  local function accept_colon()
    local t = peek()
    if t.type == "colon" then
      i = i + 1
      return true
    elseif t.type ~= "variable" or t.value:sub(1, 1) ~= ":" then
      return false
    end
    local stop, n = t.stop, peek(1)
    local drop = 1
    if t.value:find("^:%d+$") and n.type == "float" and n.pos == stop + 1 then
      stop, drop = n.stop, 2 -- :1.5 is :1 and .5
    end
    local rest = lexer.tokenize(sql:sub(t.pos + 1, stop), file)
    for _ = 1, drop do
      table.remove(toks, i)
    end
    for k, r in ipairs(rest) do
      if r.type ~= "eof" then
        r.pos, r.stop = r.pos + t.pos, r.stop + t.pos
        r.line, r.col = t.line, t.col + r.col
        table.insert(toks, i + k - 1, r)
      end
    end
    return true
  end

  later_parsers = function(kind)
    if kind == "dynamic" then -- cursors' and dynamic SQL's
      built.dynamic = built.dynamic
        or require("flatql.parsedynamic").new({
          mechanism = function()
            return is_kw("BY") and later_parsers("xml").mechanism() or nil
          end,
          peek = peek,
          is_kw = is_kw,
          is_word = is_word,
          is_op = is_op,
          is_name = is_name,
          accept_kw = accept_kw,
          accept_word = accept_word,
          accept_op = accept_op,
          expect_kw = expect_kw,
          expect_op = expect_op,
          syntax = syntax,
          fail_at = fail_at,
          nonstd = nonstd,
          name = name,
          qualified = qualified,
          word = word,
          expect_word = expect_word,
          parse_expr = parse_expr,
          parse_select = parse_select,
          query_start = query_start,
          expr_list = expr_list,
          file = function()
            return file
          end,
          signature = function()
            return later_parsers("routine").signature()
          end,
          advance = function(n)
            i = i + n
          end,
          -- A statement with parameters of its own.
          statement = function()
            local n, names = nvar, varnames
            nvar, varnames = 0, {}
            local s = parse_statement()
            s.nparams = nvar
            nvar, varnames = n, names
            return s
          end,
        })
      return built.dynamic
    end
    if kind == "pattern" then
      built.pattern = built.pattern
        or require("flatql.parsepattern").new({
          peek = peek,
          is_kw = is_kw,
          is_word = is_word,
          is_op = is_op,
          is_name = is_name,
          accept_kw = accept_kw,
          accept_word = accept_word,
          accept_op = accept_op,
          expect_kw = expect_kw,
          expect_word = expect_word,
          expect_op = expect_op,
          syntax = syntax,
          fail_at = fail_at,
          word = word,
          name = name,
          parse_expr = parse_expr,
          order_terms = order_terms,
          advance = function(n)
            i = i + n
          end,
          -- n tokens taken out, from the kth after the cursor on
          remove = function(k, n)
            for _ = 1, n do
              table.remove(toks, i + k)
            end
          end,
        })
      return built.pattern
    end
    if kind == "charset" then
      built.charset = built.charset
        or require("flatql.parsecharset").new({
          peek = peek,
          is_kw = is_kw,
          is_word = is_word,
          accept_kw = accept_kw,
          accept_word = accept_word,
          expect_kw = expect_kw,
          syntax = syntax,
          nonstd = nonstd,
          qualified = qualified,
          fail_at = fail_at,
          signature = function()
            return later_parsers("routine").signature()
          end,
          text = function(from)
            return sql:sub(from, toks[i - 1].stop)
          end,
        })
      return built.charset
    end
    if kind == "ptf" then
      built.ptf = built.ptf
        or require("flatql.parseptf").new({
          peek = peek,
          is_kw = is_kw,
          is_word = is_word,
          is_op = is_op,
          is_name = is_name,
          accept_kw = accept_kw,
          accept_word = accept_word,
          accept_op = accept_op,
          expect_word = expect_word,
          expect_op = expect_op,
          fail_at = fail_at,
          name = name,
          qualified = qualified,
          query_start = query_start,
          parse_expr = parse_expr,
          parse_select = parse_select,
          type_name = type_name,
          expect_kw = expect_kw,
          parameters = function(s)
            return later_parsers("routine").parameters(s)
          end,
          signature = function()
            return later_parsers("routine").signature()
          end,
          from_arguments = function()
            return arguments(true)
          end,
          advance = function(n)
            i = i + n
          end,
        })
      return built.ptf
    end
    if kind == "json" or kind == "xml" then
      built[kind] = built[kind]
        or require("flatql.parse" .. kind).new({
          peek = peek,
          is_kw = is_kw,
          is_word = is_word,
          is_op = is_op,
          accept_kw = accept_kw,
          accept_word = accept_word,
          accept_op = accept_op,
          accept_colon = accept_colon,
          expect_kw = expect_kw,
          expect_op = expect_op,
          expect_word = expect_word,
          syntax = syntax,
          fail_at = fail_at,
          nonstd = nonstd,
          parse_expr = parse_expr,
          parse_select = parse_select,
          query_start = query_start,
          xml_options = xml_options,
          put_back = function(t)
            i = i - 1
            toks[i] = t
          end,
          type_name = type_name,
          name = name,
          qualified = qualified,
          subscript = subscript,
          arguments = function()
            return later_parsers("type").arguments()
          end,
          source = function(t)
            return sql:sub(t.pos, t.stop)
          end,
          order_terms = order_terms,
          advance = function(n)
            i = i + n
          end,
          -- The cursor and the parameters' numbering, and back to them.
          save = function()
            local names = {}
            for k, v in pairs(varnames) do
              names[k] = v
            end
            return { i, nvar, names }
          end,
          restore = function(at)
            i, nvar, varnames = at[1], at[2], at[3]
          end,
        })
      return built[kind]
    end
    if kind == "type" then
      built.type = built.type
        or require("flatql.parsetype").new({
          peek = peek,
          is_kw = is_kw,
          is_word = is_word,
          is_op = is_op,
          is_name = is_name,
          accept_kw = accept_kw,
          accept_word = accept_word,
          accept_op = accept_op,
          expect_kw = expect_kw,
          expect_word = expect_word,
          expect_op = expect_op,
          syntax = syntax,
          fail_at = fail_at,
          unsupported = unsupported,
          name = name,
          qualified = qualified,
          type_name = type_name,
          default_value = default_value,
          drop_behavior = drop_behavior,
          method_at = M.method_at,
          nonstd = nonstd,
          expr_list = expr_list,
          parse_expr = parse_expr,
          join_word = function(k)
            return JOIN_KW[peek(k).value] ~= nil
          end,
          collation_name = function()
            return (qualified(true))
          end,
          routine = function()
            return later_parsers("routine")
          end,
          advance = function(n)
            i = i + n
          end,
        })
      return built.type
    end
    if kind == "typed" then
      if not built.typed then
        -- A typed literal: DATE '...', TIME [(p)] [WITH[OUT] TIME ZONE] '...', TIMESTAMP ...,
        -- TIMETZ '...', TIMESTAMPTZ '...', INTERVAL [(p)] '...' [fields] (gram.y AexprConst:
        -- ConstDatetime Sconst, ConstInterval Sconst opt_interval): a CAST of the text, or nil
        -- when the tokens are not one.
        local function typed_literal()
          local t = peek()
          if t.type ~= "id" or t.quoted or not TYPED[t.value:upper()] then
            return nil
          end
          local tyword = t.value:upper()
          local k = 1
          local text = tyword
          if tyword ~= "DATE" and tyword ~= "XML" and not tyword:find("TZ$") and is_op("(", 1) then
            local p = peek(2)
            if p.type ~= "integer" or not is_op(")", 3) then
              return nil
            end
            text, k = text .. "(" .. p.value .. ")", 4
          end
          if
            (tyword == "TIME" or tyword == "TIMESTAMP")
            and (is_kw("WITH", k) or is_kw("WITHOUT", k))
            and is_word("TIME", k + 1)
            and is_word("ZONE", k + 2)
          then
            text, k = text .. " " .. peek(k).value:upper() .. " TIME ZONE", k + 3
          end
          if peek(k).type ~= "string" then
            return nil
          end
          local str = peek(k)
          i = i + k + 1
          local e = {
            kind = "cast",
            expr = { kind = "literal", value = str.value, line = str.line, col = str.col },
            type = text,
            line = t.line,
            col = t.col,
          }
          if tyword == "XML" then
            nonstd("XML before a text") -- (PostgreSQL's)
          elseif tyword == "INTERVAL" then
            e.type = text .. interval_fields()
          end
          return e
        end

        -- (x) DAY TO SECOND, (a - b) HOUR (the standard's F052): x as an INTERVAL with these
        -- fields; nil when the word is an alias, as after (x) in a select list (after a
        -- difference it never is: the standard reserves these words).
        local ALIAS_ENDS = {
          FROM = true,
          WHERE = true,
          GROUP = true,
          HAVING = true,
          WINDOW = true,
          ORDER = true,
          LIMIT = true,
          UNION = true,
          EXCEPT = true,
          INTERSECT = true,
          INTO = true,
        }
        local function interval_primary(x)
          local t, nx = peek(), peek(1)
          local minus = x.kind == "binary" and x.op == "-"
          if
            not minus
            and (
              nx.type == "eof"
              or nx.type == "op" and (nx.value == "," or nx.value == ")" or nx.value == ";")
              or nx.type == "keyword" and ALIAS_ENDS[nx.value]
              or is_word("FETCH", 1)
              or is_word("OFFSET", 1)
            )
          then
            return nil
          end
          local fields = "INTERVAL" .. interval_fields()
          if minus then
            return {
              kind = "call",
              name = "interval_difference",
              args = { x.left, x.right, { kind = "literal", value = fields } },
              distinct = false,
              star = false,
              std = "interval_difference",
              syntax = true,
              line = t.line,
              col = t.col,
            }
          end
          return { kind = "cast", expr = x, type = fields, line = t.line, col = t.col }
        end

        built.typed = function(x)
          if x then
            return interval_primary(x)
          end
          return typed_literal()
        end
      end
      return built.typed
    elseif kind == "std" then
      if not built.std then
        -- The standard's forms of SUBSTRING, TRIM, POSITION and OVERLAY (PostgreSQL gram.y
        -- func_expr_common_subexpr), after the "(": a call node, or nil (the cursor where it
        -- was) for an ordinary call of a function of that name.
        local function std_call(fname, t)
          local l = fname:lower()
          if is_op("*") or is_op(")") or is_kw("DISTINCT") or is_kw("ALL") then
            return nil
          end
          -- Where it was, its parameters' numbering too (a ? parsed again must keep its number).
          local start, nv, names = i, nvar, {}
          for k, v in pairs(varnames) do
            names[k] = v
          end
          local function done(fn, args, std)
            expect_op(")")
            return {
              kind = "call",
              name = fn,
              args = args,
              distinct = false,
              star = false,
              std = std,
              syntax = true, -- the standard's syntax (not flagged as the function it calls)
              line = t.line,
              col = t.col,
            }
          end
          -- [USING CHARACTERS | OCTETS]: whether octets are counted.
          local function octets()
            if not accept_kw("USING") then
              return false
            elseif accept_word("OCTETS") then
              return true
            elseif not accept_word("CHARACTERS") then
              syntax()
            end
            return false
          end
          if REGEX_NAMES[l] then
            -- f([START | AFTER] pattern [FLAG f] IN s [WITH r] [FROM n] [USING CHARACTERS |
            -- OCTETS] [OCCURRENCE n | ALL] [GROUP n]), the clauses in this order: opts says
            -- which argument each is (stdfunctions.lua).
            local may, opts = REGEX_NAMES[l], {}
            if l == "position_regex" and (operand(1) or is_name(1)) then
              if accept_word("AFTER") then
                opts.after = true
              else
                accept_word("START")
              end
            end
            local args = { parse_expr(PREC.EQ + 1) }
            local function clause(what)
              args[#args + 1] = parse_expr(PREC.EQ + 1)
              opts[what] = #args
            end
            if accept_word("FLAG") then
              clause("flag")
            end
            if not accept_kw("IN") then
              i, nvar, varnames = start, nv, names
              return nil -- an ordinary call: no such function
            end
            clause("text")
            if may.WITH and accept_kw("WITH") then
              clause("with")
            end
            if accept_kw("FROM") then
              clause("from")
            end
            opts.octets = octets() or nil
            if may.OCCURRENCE and accept_word("OCCURRENCE") then
              if not (may.WITH and accept_kw("ALL")) then
                clause("occurrence")
              end
            end
            if may.GROUP and accept_kw("GROUP") then
              clause("group")
            end
            local node = done(l, args, l)
            node.opts = opts
            return node
          elseif l == "row_number" or l == "value_of" then
            -- ROW_NUMBER(marker) and VALUE_OF(x AT marker [+ | - n] [, default]) (T619): args
            -- are x and the default, offset is n.
            local args = {}
            if l == "value_of" then
              args[1] = parse_expr()
              if not accept_word("AT") then
                i, nvar, varnames = start, nv, names
                return nil
              end
            end
            local m = peek()
            local marker = m.type == "id" and not m.quoted and m.value:upper() or ""
            if not REGEX_NAMES[" markers"][marker] or l == "row_number" and not is_op(")", 1) then
              if l == "value_of" then
                syntax()
              end
              return nil
            end
            i = i + 1
            local minus, offset = is_op("-"), nil
            if l == "value_of" and (accept_op("-") or accept_op("+")) then
              local o = peek()
              offset = parse_expr(PREC.COLLATE + 1)
              local k = offset.kind
              if k ~= "literal" and k ~= "param" and k ~= "column" then
                fail_at(o, "ERROR", "the offset of value_of() must be a number or a parameter")
              end
            end
            if l == "value_of" and accept_op(",") then
              args[2] = parse_expr()
            end
            local node = done(l, args, l)
            node.opts, node.offset = { marker = marker:lower(), minus = minus or nil }, offset
            return node
          elseif l == "char_length" or l == "character_length" then
            -- CHAR_LENGTH(x USING units) (the standard's T062); an ordinary call without USING.
            local x = parse_expr()
            if is_kw("USING") then
              return done(octets() and "octet_length" or l, { x })
            end
          elseif l == "translate" or l == "convert" then
            -- TRANSLATE(x USING t), CONVERT(x USING c) (F695); an ordinary call without USING.
            local x = parse_expr()
            if accept_kw("USING") then
              local forms = later_parsers("charset")
              if l == "translate" then
                return forms.translate(x, done)
              end
              return forms.convert(x, done, t)
            end
          elseif l == "normalize" then
            -- NORMALIZE(x, form [, length]) (F394): the form a word; an ordinary call without.
            local x = parse_expr()
            if accept_op(",") then
              local w = peek()
              local form = word():lower()
              if not require("flatql.normalize").FORMS[form] then
                syntax(w)
              end
              local args = { x, { kind = "literal", value = form } }
              if accept_op(",") then
                w = peek()
                args[3] = { kind = "literal", value = tonumber(w.value) }
                if w.type ~= "integer" or args[3].value < 1 then
                  syntax(w)
                end
                i = i + 1
              end
              return done(l, args, l)
            end
          elseif l == "trim" then
            -- TRIM([LEADING | TRAILING | BOTH] [chars] FROM s) and TRIM(spec s [, chars]): ltrim,
            -- rtrim or trim of s [, chars]. LEADING ... are words where an expression or FROM
            -- follows them (a column named leading stays one).
            local fn
            local w, nx = peek(), peek(1)
            if
              (w.type == "id" and not w.quoted or w.type == "keyword")
              and TRIM_SPEC[w.value:upper()]
              and (
                (nx.type ~= "op" and nx.type ~= "keyword" and nx.type ~= "eof")
                or (nx.type == "op" and nx.value == "(")
                or (
                  nx.type == "keyword"
                  and (
                    nx.value == "FROM"
                    or nx.value == "NULL"
                    or nx.value == "CASE"
                    or nx.value == "CAST"
                  )
                )
              )
            then
              i = i + 1
              fn = TRIM_SPEC[w.value:upper()]
            end
            if accept_kw("FROM") then
              return done(fn or "trim", expr_list(")"))
            end
            local first = parse_expr()
            if accept_kw("FROM") then
              local args = expr_list(")")
              args[#args + 1] = first
              return done(fn or "trim", args)
            elseif fn then
              local args = { first }
              while accept_op(",") do
                args[#args + 1] = parse_expr()
              end
              return done(fn, args)
            end
          elseif l == "extract" then
            -- EXTRACT(field FROM x) (gram.y extract_arg: an identifier, YEAR ... SECOND, or a
            -- string): extract('field', x).
            local f = peek()
            if
              (f.type == "id" or f.type == "keyword" or f.type == "string")
              and is_kw("FROM", 1)
            then
              i = i + 1
              expect_kw("FROM")
              local value = f.value
              if f.type ~= "string" and not f.quoted then
                value = value:lower()
              end
              return done(
                "extract",
                { { kind = "literal", value = value }, parse_expr() },
                "extract"
              )
            end
          elseif l == "position" then
            -- POSITION(a IN b): instr(b, a); a and b above IN's precedence (gram.y b_expr).
            local a = parse_expr(PREC.EQ + 1)
            if accept_kw("IN") then
              local b = parse_expr(PREC.EQ + 1)
              return done("instr", { b, a }, octets() and "position_octets" or nil)
            end
          elseif l == "overlay" then
            -- OVERLAY(s PLACING r FROM a [FOR b]): overlay(s, r, a [, b]).
            local s1 = parse_expr()
            if accept_word("PLACING") then
              local r = parse_expr()
              expect_kw("FROM")
              local args = { s1, r, parse_expr() }
              if accept_kw("FOR") then
                args[4] = parse_expr()
              end
              return done("overlay", args, octets() and "overlay_octets" or nil)
            end
          else
            -- SUBSTRING(s FROM a [FOR b]), (s FOR b [FROM a]): PostgreSQL's meaning, not
            -- substr's (stdfunctions.lua).
            local s1 = parse_expr()
            if accept_word("SIMILAR") then
              local p = parse_expr(PREC.EQ + 1)
              expect_kw("ESCAPE")
              return done("substring", { s1, p, parse_expr() }, "similar_substring")
            end
            if is_kw("FROM") or is_kw("FOR") then
              local from, len
              for _ = 1, 2 do
                if not from and accept_kw("FROM") then
                  from = parse_expr()
                elseif not len and accept_kw("FOR") then
                  len = parse_expr()
                end
              end
              return done(
                "substring",
                { s1, from or { kind = "literal", value = 1 }, len },
                octets() and "substring_octets" or "substring"
              )
            end
          end
          i, nvar, varnames = start, nv, names
          return nil
        end

        built.std = std_call
      end
      return built.std
    elseif kind == "merge" then
      if not built.merge then
        -- MERGE INTO t [[AS] a] USING source [[AS] s [(columns)]] ON cond WHEN ... [RETURNING
        -- ...] (PostgreSQL gram.y MergeStmt, 20devel): the source a table, a table-valued
        -- function or a subquery; each WHEN clause MATCHED, NOT MATCHED BY SOURCE or NOT
        -- MATCHED [BY TARGET], [AND cond], and its action.
        local function parse_merge()
          local s = { kind = "merge" }
          local function action(match)
            local t = peek()
            if accept_kw("DO") then
              if not accept_kw("NOTHING") then
                syntax()
              end
              return { action = "nothing" }
            elseif match ~= "target" and accept_kw("UPDATE") then
              expect_kw("SET")
              return { action = "update", set = set_list(s.alias or s.table) }
            elseif match ~= "target" and accept_kw("DELETE") then
              return { action = "delete" }
            elseif match == "target" and accept_kw("INSERT") then
              local c = { action = "insert" }
              if accept_op("(") then
                c.columns, c.column_toks = {}, {}
                repeat
                  local n, _, tok = name(true)
                  local k = #c.columns + 1
                  c.columns[k], c.column_toks[k] = n, tok
                until not accept_op(",")
                expect_op(")")
              end
              if accept_kw("DEFAULT") then
                expect_kw("VALUES")
                c.default_values = true
              else
                expect_kw("VALUES")
                expect_op("(")
                c.values = values_list(")")
                expect_op(")")
              end
              return c
            end
            syntax(t)
          end
          i = i + 1 -- MERGE
          expect_kw("INTO")
          if is_word("ONLY") then
            s.schema, s.table, s.ttok, s.stok, s.one_table = later_parsers("type").only()
          else
            s.schema, s.table, s.ttok, s.stok = qualified()
          end
          if accept_kw("AS") or (is_name(0, true) and not is_kw("USING")) then
            s.alias = name(true)
          end
          expect_kw("USING")
          local src = {}
          if accept_op("(") then
            src.select = parse_select()
            expect_op(")")
          else
            if is_word("ONLY") then
              src.schema, src.name, src.ntok, src.stok, src.one_table = later_parsers("type").only()
            else
              src.schema, src.name, src.ntok, src.stok = qualified()
            end
            if not src.one_table and accept_op("(") then
              src.args = is_op(")") and {} or expr_list(")")
              expect_op(")")
            elseif is_kw("FOR") and is_word("SYSTEM_TIME", 1) then
              src.system_time = versions_clause()
            end
          end
          for pass = 1, 2 do
            local match = is_word("MATCH_RECOGNIZE") and later_parsers("pattern").starts()
            if match then -- (its input is src with the alias read before)
              src = later_parsers("pattern").term(src)
            elseif pass == 2 then
              break
            end
            if accept_kw("AS") or (is_name(0, true) and not is_kw("ON")) then
              src.alias = name(true)
              if accept_op("(") then
                src.columns = {}
                repeat
                  src.columns[#src.columns + 1] = (name(true))
                until not accept_op(",")
                expect_op(")")
              end
            end
            if match then
              break
            end
          end
          s.source = src
          expect_kw("ON")
          s.on = parse_expr()
          s.clauses = {}
          repeat
            expect_kw("WHEN")
            local match = "matched"
            if accept_kw("NOT") then
              if not accept_word("MATCHED") then
                syntax()
              end
              match = "target"
              if accept_kw("BY") then
                if accept_word("SOURCE") then
                  match = "source"
                elseif not accept_word("TARGET") then
                  syntax()
                end
              end
            elseif not accept_word("MATCHED") then
              syntax()
            end
            local cond = accept_kw("AND") and parse_expr() or nil
            expect_kw("THEN")
            local c = action(match)
            c.match, c.cond = match, cond
            s.clauses[#s.clauses + 1] = c
          until not is_kw("WHEN")
          returning_clause(s)
          return s
        end

        built.merge = parse_merge
      end
      return built.merge
    elseif kind == "routine" then
      if not built.routine then
        -- The words that end a routine's RETURNS type: its characteristics and body.
        local ENDS = {
          LANGUAGE = true,
          DETERMINISTIC = true,
          NOT = true,
          IMMUTABLE = true,
          STABLE = true,
          VOLATILE = true,
          CONTAINS = true,
          READS = true,
          MODIFIES = true,
          NO = true,
          RETURNS = true,
          RETURN = true,
          CALLED = true,
          STRICT = true,
          DYNAMIC = true,
          NEW = true,
          OLD = true,
          SQL = true,
          SPECIFIC = true,
          STATIC = true,
          BEGIN = true,
          AS = true,
          BY = true,
        }
        local function word_in(t, set)
          return ((t.type == "id" and not t.quoted) or t.type == "keyword")
            and set[t.value:upper()] ~= nil
        end
        -- A type's tokens, up to stop(t) outside parentheses (a ',' or ')' there too).
        local function type_toks(stop)
          local list, depth = {}, 0
          while true do
            local t = peek()
            if t.type == "eof" or (t.type == "op" and t.value == ";") then
              break
            elseif t.type == "op" and t.value == "(" then
              depth = depth + 1
            elseif t.type == "op" and t.value == ")" then
              if depth == 0 then
                break
              end
              depth = depth - 1
            elseif depth == 0 and ((t.type == "op" and t.value == ",") or stop(t)) then
              break
            end
            list[#list + 1] = t
            i = i + 1
          end
          if #list == 0 then
            syntax(peek())
          end
          return list
        end
        local function text_of(list, k)
          return sql:sub(list[k].pos, list[#list].stop)
        end

        -- The type names of several words, by their first. A table's column takes any words
        -- (SQLite's typetoken); a routine's types only these, so that a word that is no
        -- part of one (a characteristic misspelt) is a syntax error, as in PostgreSQL.
        local PHRASES = {
          BINARY = { "LARGE OBJECT", "VARYING" },
          BIT = { "VARYING" },
          CHAR = { "LARGE OBJECT", "VARYING" },
          CHARACTER = { "LARGE OBJECT", "VARYING" },
          DOUBLE = { "PRECISION" },
          NATIONAL = {
            "CHARACTER LARGE OBJECT",
            "CHARACTER VARYING",
            "CHAR VARYING",
            "CHARACTER",
            "CHAR",
          },
          NATIVE = { "CHARACTER" }, -- this, UNSIGNED BIG INT, VARYING CHARACTER: SQLite's
          NCHAR = { "LARGE OBJECT", "VARYING" },
          UNSIGNED = { "BIG INT" },
          VARYING = { "CHARACTER" },
        }
        local ZONES = { "WITH TIME ZONE", "WITHOUT TIME ZONE" }
        -- The end (exclusive) of the type name that starts at list[k]; the list's tokens
        -- from there on are no part of it.
        local type_end
        local function base_end(list, k)
          local function word_at(n)
            local t = list[n]
            return t
              and (t.type == "keyword" or t.type == "id" and not t.quoted)
              and t.value:upper()
          end
          local function op_at(n, op)
            local t = list[n]
            return t and t.type == "op" and t.value == op
          end
          -- The first of phrases that is at list[n]: the position after it, else n.
          local function phrase(n, phrases)
            for _, ph in ipairs(phrases or {}) do
              local m = n
              for w in ph:gmatch("%S+") do
                m = m and word_at(m) == w and m + 1 or nil
              end
              if m then
                return m
              end
            end
            return n
          end
          -- (n [, m]): the position after it, else n.
          local function args(n)
            if op_at(n, "(") then
              local first, base = n + 1, {}
              for m = k, n - 1 do
                base[#base + 1] = list[m].value
              end
              repeat
                n = n + 1
                if op_at(n, "+") or op_at(n, "-") then
                  n = n + 1
                end
                local t = list[n]
                if not t or t.type == "op" then
                  syntax(t or peek())
                end
                n = n + 1
                if n == first + 1 and t.type == "integer" and list[n] then
                  n = require("flatql.types").length_end(list, n, table.concat(base, " "))
                end
              until not op_at(n, ",")
              if not op_at(n, ")") then
                syntax(list[n] or peek())
              end
              n = n + 1
            end
            return n
          end
          local t = list[k]
          if t.type ~= "id" and t.type ~= "keyword" then
            syntax(t)
          end
          local first = word_at(k)
          if first == "ROW" and op_at(k + 1, "(") then -- ROW(field type, ...)
            local n = k + 1
            repeat
              local u = list[n + 1]
              if not u or (u.type ~= "id" and u.type ~= "keyword") then
                syntax(u or peek())
              end
              n = type_end(list, n + 2)
            until not op_at(n, ",")
            if not op_at(n, ")") then
              syntax(list[n] or peek())
            end
            return n + 1
          elseif first == "REF" and op_at(k + 1, "(") then -- REF([db.]type) [SCOPE [db.]table]
            local function dotted(n)
              n = op_at(n + 1, ".") and n + 2 or n
              local u = list[n]
              if not u or (u.type ~= "id" and u.type ~= "keyword") then
                syntax(u or peek())
              end
              return n + 1
            end
            local n = dotted(k + 2)
            if not op_at(n, ")") then
              syntax(list[n] or peek())
            end
            return word_at(n + 1) == "SCOPE" and dotted(n + 2) or n + 1
          elseif first == "XML" and op_at(k + 1, "(") then -- XML(DOCUMENT(UNTYPED))
            local after, from = i, i - #list + k + 1
            i = from
            later_parsers("xml").modifier()
            expect_op(")")
            local n = k + 2 + i - from
            i = after
            return n
          elseif CONSTRUCTORS[first] then
            unsupported(t, "the type " .. first)
          end
          local n = k + 1
          if op_at(n, ".") then
            local u = list[n + 1]
            if not u or (u.type ~= "id" and u.type ~= "keyword") then
              syntax(u or peek())
            end
            return args(n + 2)
          end
          n = args(phrase(n, PHRASES[first]))
          if word_at(n) == "CHARACTER" and word_at(n + 1) == "SET" then
            local u = list[n + 2]
            if not u or u.type ~= "id" and u.type ~= "keyword" then
              syntax(u or peek())
            end
            return op_at(n + 3, ".") and n + 5 or n + 3
          end
          if first == "TIME" or first == "TIMESTAMP" then
            n = phrase(n, ZONES)
          elseif first == "INTERVAL" and INTERVAL_FIELDS[word_at(n)] then
            local from = INTERVAL_FIELDS[word_at(n)]
            n = args(n + 1)
            if word_at(n) == "TO" and (INTERVAL_FIELDS[word_at(n + 1)] or 0) > from then
              n = args(n + 2)
            end
          end
          return n
        end
        -- The end of the type name at list[k], with what makes it an array's.
        function type_end(list, k)
          local n = base_end(list, k)
          while true do
            local t = list[n]
            local mark = t and not t.quoted and t.type ~= "op" and t.value:upper()
            local marked = mark == "ARRAY"
            local b = marked and list[n + 1] or t
            if
              b
              and b.quoted == "["
              and b.value:match(marked and "^%s*%d+%s*$" or "^%s*%d*%s*$")
            then
              b.accessor = true -- (not flagged)
              n = n + (marked and 2 or 1)
            elseif marked or mark == "MULTISET" then
              n = n + 1
            else
              return n
            end
          end
        end
        -- The text of the type list[k] on is, whole, and where it is (domain.lua).
        local function type_of(list, k)
          local t = list[type_end(list, k)]
          if t then
            local w = not t.quoted and t.value:upper()
            if CONSTRUCTORS[w] then
              unsupported(t, "the type " .. w)
            end
            syntax(t)
          end
          local first = list[k]
          local text = first.quoted and k == #list and first.value or text_of(list, k)
          local dot = list[k + 1]
          if dot and dot.type == "op" and dot.value == "." then
            -- (a domain's, of a database)
            text = first.value
              .. "."
              .. list[k + 2].value
              .. sql:sub(list[k + 2].stop + 1, list[#list].stop)
          end
          for j = k, #list do
            local xml = not list[j].quoted and list[j].value:upper() == "XML"
            if (list[j].quoted or xml) and #list > k and list[j].type == "id" then
              -- (an array of "a b", ROW(x "a b"): the name without its quotes, as a column's;
              -- XML's modifiers)
              local after = i
              i = i - #list + k - 1
              text = type_name() or text
              i = after
              break
            end
          end
          return text, { pos = first.pos, stop = list[#list].stop, quoted = first.quoted }
        end

        -- $n in a body: the routine's nth parameter (routine_param, read per call) but its
        -- OUT ones, which have no value to read (as in PostgreSQL): inputs, their places.
        local function own_params(node, inputs, t, seen)
          if type(node) ~= "table" or seen[node] then
            return
          end
          seen[node] = true
          if node.kind == "param" then
            local n = tonumber(tostring(node.name):match("^%$(%d+)$"))
            if not n then
              fail_at(t, "ERROR", "a routine's body takes no parameter %s", node.name)
            elseif not inputs[n] then
              fail_at(t, "ERROR", "there is no parameter $%d", n) -- parse_param.c
            end
            node.kind, node.n = "routine_param", inputs[n]
            node.name, node.index = nil, nil
            return
          end
          for _, v in pairs(node) do
            own_params(v, inputs, t, seen)
          end
        end

        -- After RETURN: an expression, or TABLE (query), a table function's rows.
        local function returned(t)
          if is_kw("TABLE") and is_op("(", 1) and query_start(2) then
            i = i + 2
            local q = parse_select()
            expect_op(")")
            q.return_table, q.line, q.col = true, t.line, t.col
            return q
          end
          return { kind = "return", expr = parse_expr(), line = t.line, col = t.col }
        end

        -- A routine's (parameters), into s.params: { mode?, name?, type, tytok, default?,
        -- default_sql? }...
        local function parameters(s)
          expect_op("(")
          local seen_default, names = false, {}
          if not is_op(")") then
            repeat
              local u = peek()
              if is_word("VARIADIC") then
                unsupported(u, "VARIADIC parameters")
              end
              local mode -- out, inout: a procedure's (the standard's); nil: IN
              if accept_word("OUT") then
                mode = "out"
              elseif accept_word("INOUT") then
                mode = "inout"
              elseif accept_kw("IN") and accept_word("OUT") then
                mode = "inout" -- PostgreSQL's IN OUT
              end
              if mode and s.routine ~= "procedure" then
                unsupported(u, "a " .. s.routine .. "'s " .. mode:upper() .. " parameter")
              end
              local generic = is_kw("TABLE", 1) or is_kw("TABLE")
              if generic and s.routine ~= "function" then
                fail_at(u, "SYNTAX", "a table is a parameter of a function only")
              end
              generic = generic or s.routine == "function" and is_word("DESCRIPTOR", 1)
              local list = not generic
                and type_toks(function(t)
                  return (t.type == "op" and t.value == "=")
                    or (t.type == "keyword" and (t.value == "DEFAULT" or t.value == "BY"))
                end)
              local p = { mode = mode }
              if not list then
                p = later_parsers("ptf").parameter() -- a table's, a descriptor's (B200, B206)
                local l = p.name:lower()
                if names[l] then
                  fail_at(u, "ERROR", 'parameter name "%s" used more than once', p.name)
                end
                names[l], s.generic = true, s.generic or u
              elseif
                #list > 1
                and list[2].type ~= "op"
                and (CONSTRUCTORS[list[1].value:upper()] or type_end(list, 1) <= #list)
              then
                p.name = list[1].value
                p.type, p.tytok = type_of(list, 2)
                local l = p.name:lower()
                if names[l] then
                  fail_at(list[1], "ERROR", 'parameter name "%s" used more than once', p.name)
                end
                names[l] = true
              else
                p.type, p.tytok = type_of(list, 1)
              end
              p.by = is_kw("BY") and later_parsers("xml").mechanism(p.type) or nil
              if s.routine == "method" then
                if not p.name then
                  fail_at(u, "SYNTAX", "a method's parameter has a name")
                elseif names.self then
                  fail_at(u, "ERROR", 'parameter name "%s" used more than once', p.name)
                elseif is_kw("DEFAULT") or is_op("=") then
                  fail_at(u, "SYNTAX", "a method's parameter has no default value")
                end
              end
              if mode == "out" and seen_default then
                fail_at(
                  u,
                  "ERROR",
                  "procedure OUT parameters cannot appear after one with a default value"
                )
              elseif mode == "out" and (is_kw("DEFAULT") or is_op("=")) then
                fail_at(u, "ERROR", "only input parameters can have default values")
              elseif accept_kw("DEFAULT") or accept_op("=") then
                local d0 = peek()
                if p.table then
                  fail_at(d0, "SYNTAX", "a table parameter has no default value")
                end
                p.default = p.descriptor and later_parsers("ptf").default() or parse_expr()
                p.default_sql = sql:sub(d0.pos, toks[i - 1].stop)
                seen_default = not s.private
              elseif seen_default then
                fail_at(
                  u,
                  "ERROR",
                  "input parameters after one with a default value must also have defaults"
                )
              end
              s.params[#s.params + 1] = p
            until not accept_op(",")
          end
          expect_op(")")
        end

        -- The characteristics of a routine, in any order, each once.
        local function characteristics(s)
          local done = {}
          local function once(t, key)
            if done[key] then
              fail_at(t, "ERROR", "conflicting or redundant options")
            end
            done[key] = true
          end
          while true do
            local u = peek()
            if accept_word("LANGUAGE") then
              once(u, "language")
              local l = peek()
              local lang = l.type == "string" and l.value or nil
              if lang then
                i = i + 1
              else
                lang = (name(true))
              end
              if lang:lower() ~= "sql" then
                unsupported(l, "LANGUAGE " .. lang)
              end
            elseif accept_word("DETERMINISTIC") or accept_word("IMMUTABLE") then
              once(u, "deterministic")
              s.deterministic = true
            elseif is_kw("NOT") and is_word("DETERMINISTIC", 1) then
              i = i + 2
              once(u, "deterministic")
              s.deterministic = false
            elseif accept_word("STABLE") or accept_word("VOLATILE") then
              once(u, "deterministic")
              s.deterministic = false
            elseif accept_word("CONTAINS") then
              expect_word("SQL")
              once(u, "access")
              s.data_access = "CONTAINS SQL"
            elseif accept_word("READS") or accept_word("MODIFIES") then
              local w = u.value:upper()
              expect_word("SQL")
              expect_word("DATA")
              once(u, "access")
              s.data_access = w .. " SQL DATA"
            elseif is_kw("NO") and is_word("SQL", 1) then
              i = i + 2
              once(u, "access")
              s.data_access = "NO SQL"
            elseif is_word("RETURNS") and is_word("NULL", 1) then
              i = i + 2
              expect_kw("ON")
              expect_kw("NULL")
              expect_word("INPUT")
              once(u, "null_call")
              s.null_call = false
            elseif is_word("SQL") and is_word("SECURITY", 1) and s.kind then
              i = i + 2
              local w = word()
              if w ~= "INVOKER" and w ~= "DEFINER" then
                syntax(peek(-1))
              end
              once(u, "security")
              s.security = w
            elseif (is_word("NEW") or is_word("OLD")) and is_kw("SAVEPOINT", 1) then
              i = i + 2
              expect_word("LEVEL")
              once(u, "savepoint_level")
              s.savepoint_level = u.value:lower()
              if s.routine ~= "procedure" then
                fail_at(u, "ERROR", "SAVEPOINT LEVEL is for procedures only")
              end
            elseif is_word("DYNAMIC") and is_word("RESULT", 1) then
              i = i + 2
              expect_word("SETS")
              once(u, "result_sets")
              local n = peek()
              if n.type ~= "integer" then
                syntax(n)
              end
              i = i + 1
              s.result_sets = tonumber(n.value)
              if s.routine ~= "procedure" then
                fail_at(u, "ERROR", "DYNAMIC RESULT SETS is for procedures only")
              end
            elseif accept_word("STRICT") then
              once(u, "null_call")
              s.null_call = false
            elseif accept_word("CALLED") then
              expect_kw("ON")
              expect_kw("NULL")
              expect_word("INPUT")
              once(u, "null_call")
              s.null_call = true
            elseif accept_word("SPECIFIC") then
              once(u, "specific")
              s.specific = (name(true))
            else
              break
            end
          end
        end

        -- The type after RETURNS; a method's ends before its other words too.
        local METHOD_ENDS = { SELF = true, FOR = true }
        local function result_type(method)
          return type_of(
            type_toks(function(t)
              return word_in(t, ENDS) or method and word_in(t, METHOD_ENDS)
            end),
            1
          )
        end

        -- Variables, SET, IF and WHILE (parsepsm.lua), made at the first use.
        local statements_until
        local function psm()
          built.psm = built.psm
            or require("flatql.parsepsm").new({
              peek = peek,
              is_kw = is_kw,
              is_word = is_word,
              is_op = is_op,
              is_name = is_name,
              accept_kw = accept_kw,
              expect_kw = expect_kw,
              expect_word = expect_word,
              expect_op = expect_op,
              fail_at = fail_at,
              name = name,
              parse_expr = parse_expr,
              statements = function(ends)
                return statements_until({}, { routine = "procedure" }, ends)
              end,
              target = later_parsers("dynamic").target,
              data_type = function()
                return type_of(
                  type_toks(function(t)
                    return t.type == "keyword" and t.value == "DEFAULT"
                  end),
                  1
                )
              end,
              advance = function(n)
                i = i + n
              end,
            })
          return built.psm
        end

        -- A statement of a procedure's body.
        local function body_statement(s)
          return s.routine == "procedure"
              and (is_kw("SET") or is_kw("IF") or is_word("WHILE"))
              and psm().statement()
            or parse_statement()
        end

        -- The statements of a list, each with its semicolon, up to what ends it, into body.
        function statements_until(body, s, ends)
          while not ends() do
            local u = peek()
            local st
            if accept_word("RETURN") then
              st = returned(u)
            else
              st = body_statement(s)
              if not st then
                syntax(u)
              end
            end
            ---@cast st table
            st.line, st.col = st.line or u.line, st.col or u.col
            body[#body + 1] = st
            expect_op(";")
          end
          return body
        end

        -- CREATE [OR REPLACE] FUNCTION | PROCEDURE name ([[IN | OUT | INOUT] [name] type
        -- [DEFAULT expr], ...]) [RETURNS type] [characteristic ...] body (the standard's
        -- <SQL-invoked routine>, PostgreSQL's CREATE FUNCTION). The body: RETURN expr,
        -- BEGIN ATOMIC statement; ... END, or AS 'text' (PostgreSQL's).
        local function create(start)
          expect_kw("CREATE")
          local s = { kind = "create_routine", params = {} }
          if accept_kw("OR") then
            expect_kw("REPLACE")
            s.or_replace = true
          end
          local what = peek()
          local from = peek(1)
          if accept_word("FUNCTION") then
            s.routine = "function"
          elseif M.method_at(peek(), peek(1)) then
            s.routine = "method"
            from = what
          else
            expect_word("PROCEDURE")
            s.routine = "procedure"
          end
          if s.routine ~= "method" then
            s.schema, s.name = qualified()
          end
          if s.routine == "method" then
            later_parsers("type").method_named(s, from)
          else
            parameters(s)
          end
          if is_word("RETURNS") and s.routine ~= "method" then
            local u = peek()
            i = i + 1
            if s.routine == "procedure" then
              fail_at(u, "ERROR", "procedures cannot have a RETURNS clause") -- PostgreSQL's
            elseif is_word("SETOF") then
              unsupported(peek(), "RETURNS SETOF")
            elseif is_word("ONLY") and is_word("PASS", 1) then
              i = i + 2
              expect_word("THROUGH")
              s.returns_table, s.generic = {}, s.generic or u
              s.returns, s.returns_generic = "ONLY PASS THROUGH", "pass through"
            elseif is_kw("TABLE") and not is_op("(", 1) then
              i = i + 1
              s.returns_table, s.generic = {}, s.generic or u
              s.returns, s.returns_generic = "TABLE", "described"
            elseif accept_kw("TABLE") then
              -- RETURNS TABLE (column type, ...) (the standard's T326)
              local from_tok = peek(-1)
              expect_op("(")
              s.returns_table = {}
              repeat
                local ct = peek()
                local c = { name = name(true) }
                for _, n in ipairs({ s.params, s.returns_table }) do
                  for _, p in ipairs(n) do
                    if p.name and p.name:lower() == c.name:lower() then
                      fail_at(ct, "ERROR", 'parameter name "%s" used more than once', c.name)
                    end
                  end
                end
                c.type, c.tytok = type_of(
                  type_toks(function()
                    return false
                  end),
                  1
                )
                s.returns_table[#s.returns_table + 1] = c
              until not accept_op(",")
              expect_op(")")
              s.returns = sql:sub(from_tok.pos, toks[i - 1].stop)
            end
            if s.returns_table then
              what = u -- (read above)
            elseif is_word("NULL") and is_kw("ON", 1) then
              i = i - 1 -- RETURNS NULL ON NULL INPUT: a characteristic
            else
              s.returns, s.returns_tok = result_type()
              s.returns_by = is_kw("BY") and later_parsers("xml").mechanism(s.returns) or nil
            end
          end
          if s.routine == "function" and not s.returns then
            fail_at(what, "ERROR", "function result type must be specified")
          end
          if s.routine ~= "method" then
            characteristics(s)
            if s.routine == "function" and accept_word("STATIC") then
              expect_word("DISPATCH") -- (what a function of structured types has: 11.60 SR 6 r)
            end
          elseif accept_word("SQL") then
            expect_word("SECURITY")
            s.security = word()
            if s.security ~= "INVOKER" and s.security ~= "DEFINER" then
              syntax(peek(-1))
            end
          end
          -- The body: its $n are the routine's parameters, not the statement's.
          local body_at = peek()
          local nv, saved = nvar, {}
          for k, v in pairs(varnames) do
            saved[k] = v
          end
          if s.routine == "function" and later_parsers("ptf").body(s, body_at) then
            s.body = {}
          elseif accept_word("RETURN") then
            if s.routine == "procedure" then
              fail_at(body_at, "ERROR", "RETURN is not allowed in a procedure")
            end
            s.body = { returned(body_at) }
          elseif is_kw("BEGIN") and is_word("ATOMIC", 1) then
            i = i + 2
            s.body, s.atomic = {}, true
            local function statements_of()
              if s.routine == "procedure" and is_word("DECLARE") then
                psm().variables(s.body)
              end
              statements_until(s.body, s, function()
                return is_kw("END")
              end)
            end
            if is_word("DECLARE") and xml_options(1) then
              later_parsers("xml").scoped(function() -- (their scope: the body)
                expect_op(";")
                statements_of()
              end)
            else
              statements_of()
            end
            i = i + 1
          elseif accept_kw("AS") then
            local u = peek()
            if u.type ~= "string" then
              syntax(u)
            end
            i = i + 1
            s.body = M.parse(u.value, file)
            s.text_body, s.body_sql = u, u.value -- (its token: ALTER TABLE ... RENAME)
          elseif
            s.routine == "procedure"
            and not body_at.quoted
            and (
              body_at.type == "keyword"
              or is_word("CALL")
              or is_word("WHILE")
              or is_word("MERGE")
              or is_word("GET")
              or is_word("COPY")
              or is_word("PIPE")
              or is_word("TRUNCATE")
              or is_word("COMMENT")
              or is_word("REFRESH")
              or DYNAMIC[body_at.value:upper()]
            )
          then
            -- <SQL procedure statement>: the body is one statement.
            local st = body_statement(s)
            if not st then
              syntax(body_at)
            end
            ---@cast st table
            st.line, st.col = st.line or body_at.line, st.col or body_at.col
            s.body = { st }
          else
            fail_at(peek(), "ERROR", "no function body specified") -- functioncmds.c
          end
          local inputs = {}
          for k, p in ipairs(s.params) do
            if p.mode ~= "out" and s.routine ~= "method" then -- (whose SELF has no number)
              inputs[#inputs + 1] = k
            end
          end
          s.body_sql = s.body_sql or sql:sub(body_at.pos, toks[i - 1].stop)
          own_params(s.body, inputs, body_at, {})
          for _, p in ipairs(s.params) do
            if p.default then
              own_params(p.default, {}, body_at, {})
            end
          end
          for _, p in ipairs(s.ptf and s.ptf.private or {}) do
            if p.default then
              own_params(p.default, {}, body_at, {})
            end
          end
          nvar, varnames = nv, saved
          s.routine_sql = "CREATE "
            .. (s.routine == "method" and "" or s.routine:upper() .. " ")
            .. sql:sub(from.pos, toks[i - 1].stop)
          s.line, s.col = start.line, start.col
          return s
        end

        -- [(types)] after a routine's name (9075-2 10.6): their texts, each with its
        -- parameter's name and mode or not, as PostgreSQL takes them; nil without them.
        local function signature()
          if not accept_op("(") then
            return nil
          end
          local types = {}
          if not is_op(")") then
            repeat
              if accept_kw("IN") then
                accept_word("OUT")
              elseif not accept_word("OUT") then
                accept_word("INOUT")
              end
              local list = type_toks(function()
                return false
              end)
              local named = #list > 1
                and list[2].type ~= "op"
                and (CONSTRUCTORS[list[1].value:upper()] or type_end(list, 1) <= #list)
              types[#types + 1] = (type_of(list, named and 2 or 1))
            until not accept_op(",")
          end
          expect_op(")")
          return types
        end

        -- DROP {FUNCTION | PROCEDURE | ROUTINE} [IF EXISTS] name [(types)], ... [CASCADE |
        -- RESTRICT], DROP SPECIFIC {...} specific name, ...
        local function drop()
          expect_kw("DROP")
          local s = { kind = "drop_routine", names = {} }
          s.specific = accept_word("SPECIFIC") or nil
          local method = M.method_at(peek(), peek(1))
          s.method_kind = method and later_parsers("type").method_kind() or nil
          s.routine = method and "method" or (word() or ""):lower()
          if accept_kw("IF") then
            expect_kw("EXISTS")
            s.if_exists = true
          end
          repeat
            local schema, n = qualified()
            s.names[#s.names + 1] = {
              schema = schema,
              name = n,
              specific = s.specific,
              types = not s.specific and signature() or nil,
              method_kind = s.method_kind,
              of = method and not s.specific and later_parsers("type").method_of() or nil,
            }
          until not accept_op(",")
          s.cascade = drop_behavior()
          return s
        end

        -- (source AS target), after CREATE CAST and DROP CAST.
        local function cast_types(s)
          local function one(stop)
            local t = peek()
            local text = type_name(stop) or syntax(t)
            return text
          end
          expect_op("(")
          s.source = one(function()
            return is_kw("AS")
          end)
          expect_kw("AS")
          s.target = one()
          expect_op(")")
          return s
        end

        -- WITH [SPECIFIC] FUNCTION f [(types)] [AS ASSIGNMENT] (9075-2 11.63), after its types.
        local function create_cast()
          i = i + 2
          local s = cast_types({ kind = "create_cast" })
          if is_word("WITHOUT") or is_kw("WITH") and is_word("INOUT", 1) then
            unsupported(peek(), "a cast without a function")
          end
          expect_kw("WITH")
          local f = { specific = accept_word("SPECIFIC") or nil }
          local method = M.method_at(peek(), peek(1))
          f.method_kind = method and later_parsers("type").method_kind() or nil
          if not method and not accept_word("FUNCTION") and not accept_word("ROUTINE") then
            syntax()
          end
          f.schema, f.name = qualified()
          f.types = not f.specific and signature() or nil
          f.of = method and not f.specific and later_parsers("type").method_of() or nil
          s.routine = f
          if accept_kw("AS") then
            if is_word("IMPLICIT") then
              unsupported(peek(), "an implicit cast")
            elseif not accept_word("ASSIGNMENT") then
              syntax()
            end
            s.assignment = true
          end
          return s
        end

        -- DROP CAST [IF EXISTS] (source AS target) [CASCADE | RESTRICT] (11.64)
        local function drop_cast()
          i = i + 2
          local s = { kind = "drop_cast" }
          if accept_kw("IF") then
            expect_kw("EXISTS")
            s.if_exists = true
          end
          cast_types(s)
          s.cascade = drop_behavior()
          return s
        end

        built.routine = { create = create, drop = drop, signature = signature }
        built.routine.create_cast, built.routine.drop_cast = create_cast, drop_cast
        built.routine.signature = signature
        built.routine.parameters, built.routine.result_type = parameters, result_type
        built.routine.characteristics = characteristics
      end
      return built.routine
    end
    if built.med then
      return built.med
    end

    -- OPTIONS ( name 'value' [, ...] ) (gram.y create_generic_options): a name or keyword
    -- and a string; in ALTER, each [ADD | SET | DROP] name ['value'] (alter_generic_options).
    local function generic(alter)
      if not accept_word("OPTIONS") then
        return nil
      end
      expect_op("(")
      local out = {}
      repeat
        local o = {}
        if alter then
          if is_word("ADD") or is_word("SET") or is_word("DROP") then
            -- ADD / SET / DROP as an option's own name: followed by its value.
            if peek(1).type ~= "string" then
              o.op = word():lower()
            end
          end
          o.op = o.op or "add"
        end
        local t = peek()
        if not (t.type == "id" or t.type == "keyword") then
          syntax(t)
        end
        i = i + 1
        o.name = t.quoted and t.value or t.value:lower() -- an identifier, folded as PG's
        if o.op ~= "drop" then
          local v = peek()
          if v.type ~= "string" then
            syntax(v)
          end
          i = i + 1
          o.value = v.value
        end
        out[#out + 1] = o
      until not accept_op(",")
      expect_op(")")
      return out
    end

    -- IF NOT EXISTS / IF EXISTS
    local function if_not_exists()
      if accept_kw("IF") then
        expect_kw("NOT")
        expect_kw("EXISTS")
        return true
      end
      return nil
    end
    local function if_exists()
      if accept_kw("IF") then
        expect_kw("EXISTS")
        return true
      end
      return nil
    end

    -- name [, ...] [CASCADE | RESTRICT] (DROP ... of SQL/MED's objects)
    local function drop_names(s)
      s.names = {}
      repeat
        s.names[#s.names + 1] = (name(true))
      until not accept_op(",")
      if accept_kw("CASCADE") then
        s.cascade = true
      else
        accept_kw("RESTRICT")
      end
      return s
    end

    -- A sequence's options (gram.y SeqOptList, SeqOptElem): AS type, INCREMENT [BY] n,
    -- MINVALUE n | NO MINVALUE, MAXVALUE n | NO MAXVALUE, START [WITH] n, CACHE n, [NO]
    -- CYCLE, OWNED BY t.c | NONE; ALTER's RESTART [[WITH] n]. A NO ...: false.
    local function seq_number()
      local sign = accept_op("-") and -1 or (accept_op("+") and 1) or 1
      local t = peek()
      if t.type == "float" then
        -- defGetInt64: int8in of the text
        fail_at(t, "ERROR", 'invalid input syntax for type bigint: "%s"', t.value)
      elseif t.type ~= "integer" then
        syntax(t)
      end
      i = i + 1
      local v = literal_number(t)
      if type(v) ~= "number" then
        fail_at(t, "ERROR", 'value "%s" is out of range for type bigint', t.value)
      end
      return sign * v
    end
    -- One option into o (gram.y SeqOptElem), or false when the next token starts none;
    -- a second of a kind: conflicting. SEQUENCE NAME (an identity column's): its names.
    local function seq_option(o)
      local at = peek() -- the option's first token: where PostgreSQL reports it
      local function set(k, v)
        if o[k] ~= nil then
          fail_at(at, "ERROR", "conflicting or redundant options") -- errorConflictingDefElem
        end
        o[k] = v
        o.at = o.at or {}
        o.at[k] = at
      end
      local function names()
        local list = { (name(true)) }
        while accept_op(".") do
          list[#list + 1] = (name(true))
        end
        return list
      end
      if accept_kw("AS") then
        set("as", (name(true))) -- one word: smallint, integer, bigint (or int2...)
      elseif accept_word("INCREMENT") then
        accept_kw("BY")
        set("increment", seq_number())
      elseif accept_word("MINVALUE") then
        set("minvalue", seq_number())
      elseif accept_word("MAXVALUE") then
        set("maxvalue", seq_number())
      elseif accept_word("START") then
        accept_kw("WITH")
        set("start", seq_number())
      elseif accept_word("CACHE") then
        set("cache", seq_number())
      elseif accept_word("CYCLE") then
        set("cycle", true)
      elseif
        is_kw("NO") and (is_word("MINVALUE", 1) or is_word("MAXVALUE", 1) or is_word("CYCLE", 1))
      then
        i = i + 1
        local w = word():lower()
        set(w == "cycle" and "cycle" or w, false)
      elseif is_word("OWNED") and is_kw("BY", 1) then
        i = i + 2
        if accept_word("NONE") then
          set("owned", false)
        else
          set("owned", names())
        end
      elseif is_word("SEQUENCE") and is_word("NAME", 1) then
        i = i + 2
        set("sequence_name", names())
      elseif accept_word("RESTART") then
        local with = accept_kw("WITH")
        local t = peek()
        if with or t.type == "integer" or t.type == "float" or is_op("-") or is_op("+") then
          set("restart", seq_number())
        else
          set("restart", true)
        end
      else
        return false
      end
      return true
    end
    -- A list of options (gram.y SeqOptList); SEQUENCE NAME only for an identity column
    -- (sequence.c init_params: "invalid sequence option SEQUENCE NAME").
    local function seq_options(identity)
      local o = {}
      while seq_option(o) do
      end
      if o.sequence_name and not identity then
        fail_at(o.at.sequence_name, "ERROR", "invalid sequence option SEQUENCE NAME")
      end
      return o
    end

    local function parse_sequence(start, temp)
      -- after CREATE [TEMP] SEQUENCE, ALTER SEQUENCE or DROP SEQUENCE: start's word
      local w = start
      if w == "create" then
        -- CREATE [TEMP] SEQUENCE [IF NOT EXISTS] [db.]s options (gram.y CreateSeqStmt)
        local s = { kind = "create_sequence", temp = temp, if_not_exists = if_not_exists() }
        s.schema, s.name = qualified()
        s.options = seq_options()
        return s
      elseif w == "alter" then
        -- ALTER SEQUENCE [IF EXISTS] [db.]s options | RENAME TO name (gram.y AlterSeqStmt)
        local s = { kind = "alter_sequence", if_exists = if_exists() }
        s.schema, s.name = qualified()
        if accept_kw("RENAME") then
          expect_kw("TO")
          s.rename = (name(true))
          return s
        end
        s.options = seq_options()
        if next(s.options) == nil then
          syntax()
        end
        return s
      end
      -- DROP SEQUENCE [IF EXISTS] [db.]s, ... [CASCADE | RESTRICT]
      local s = { kind = "drop_sequence", if_exists = if_exists(), names = {} }
      repeat
        local schema, n = qualified()
        s.names[#s.names + 1] = { schema = schema, name = n }
      until not accept_op(",")
      if accept_kw("CASCADE") then
        s.cascade = true
      else
        accept_kw("RESTRICT")
      end
      return s
    end

    -- FOR { user | USER | CURRENT_ROLE | CURRENT_USER | SESSION_USER | PUBLIC } (gram.y
    -- auth_ident): "public", "current_user", or a role's name.
    local function mapping_user()
      if not accept_kw("FOR") then
        syntax()
      end
      local t = peek()
      if t.type == "id" and not t.quoted or t.type == "keyword" then
        local w = t.value:upper()
        if w == "PUBLIC" then
          i = i + 1
          return "public"
        elseif w == "USER" or w == "CURRENT_ROLE" or w == "CURRENT_USER" or w == "SESSION_USER" then
          i = i + 1
          return "current_user"
        end
      end
      return (name(true))
    end

    -- What follows CREATE FOREIGN DATA WRAPPER name / ALTER ...: HANDLER h | NO HANDLER,
    -- VALIDATOR v | NO VALIDATOR (gram.y fdw_options), into s.
    local function fdw_options(s)
      while true do
        local t = peek()
        if accept_word("HANDLER") then
          s.handler = (name(true))
        elseif accept_word("VALIDATOR") then
          s.validator = (name(true))
        elseif is_kw("NO") and (is_word("HANDLER", 1) or is_word("VALIDATOR", 1)) then
          i = i + 1
          s[word():lower()] = false
        elseif is_word("CONNECTION") or is_kw("NO") and is_word("CONNECTION", 1) then
          unsupported(t, "CONNECTION of a foreign-data wrapper")
        else
          break
        end
      end
    end

    -- A CHECK of a domain: { kind = "c", name, expr, sql }; NO INHERIT refused
    -- (typecmds.c DefineDomain), NOT VALID taken when valid is given (ALTER DOMAIN ADD).
    local function domain_check(cname, at, valid)
      local tmp = { checks = {} }
      check_constraint(tmp, cname)
      local c = { kind = "c", name = cname, expr = tmp.checks[1].expr, sql = tmp.checks[1].sql }
      if is_kw("NO") and is_word("INHERIT", 1) then
        fail_at(at, "ERROR", "check constraints for domains cannot be marked NO INHERIT")
      elseif valid and is_kw("NOT") and is_word("VALID", 1) then
        i = i + 2
        c.not_valid = true
      end
      return c
    end

    local function parse_domain(w)
      -- after CREATE DOMAIN, ALTER DOMAIN or DROP DOMAIN
      if w == "create" then
        -- CREATE DOMAIN [db.]d [AS] type [COLLATE c] [DEFAULT e] [[CONSTRAINT n] NOT NULL |
        -- NULL | CHECK (e)]... (gram.y CreateDomainStmt; typecmds.c DefineDomain's checks,
        -- at the constraint: CONSTRAINT's place when named)
        local s = { kind = "create_domain", constraints = {} }
        s.schema, s.name = qualified()
        accept_kw("AS")
        local tt = peek()
        s.type = type_name()
        if not s.type then
          syntax(tt)
        end
        local null_defined, notnull
        while true do
          local at = peek()
          local cname
          if accept_kw("CONSTRAINT") then
            cname = name(true)
          end
          if accept_kw("DEFAULT") then
            if s.default then
              fail_at(at, "ERROR", "multiple default expressions")
            end
            s.default, s.default_sql = default_value()
          elseif accept_kw("COLLATE") then
            if s.collate then
              fail_at(at, "ERROR", "multiple COLLATE clauses not allowed")
            end
            s.collate = (qualified(true))
          elseif
            is_kw("DEFERRABLE")
            or is_kw("INITIALLY")
            or (is_kw("NOT") and is_kw("DEFERRABLE", 1))
          then
            fail_at(at, "ERROR", "specifying constraint deferrability not supported for domains")
          elseif accept_kw("NOT") then
            expect_kw("NULL")
            if null_defined then
              fail_at(
                at,
                "ERROR",
                notnull and "redundant NOT NULL constraint definition"
                  or "conflicting NULL/NOT NULL constraints"
              )
            elseif is_kw("NO") and is_word("INHERIT", 1) then
              fail_at(at, "ERROR", "not-null constraints for domains cannot be marked NO INHERIT")
            end
            notnull, null_defined = true, true
            s.constraints[#s.constraints + 1] = { kind = "n", name = cname }
          elseif accept_kw("NULL") then
            if null_defined and notnull then
              fail_at(at, "ERROR", "conflicting NULL/NOT NULL constraints")
            end
            notnull, null_defined = false, true
          elseif is_kw("CHECK") then
            s.constraints[#s.constraints + 1] = domain_check(cname, at)
          elseif is_kw("UNIQUE") then
            fail_at(at, "ERROR", "unique constraints not possible for domains")
          elseif is_kw("PRIMARY") then
            fail_at(at, "ERROR", "primary key constraints not possible for domains")
          elseif is_kw("REFERENCES") then
            fail_at(at, "ERROR", "foreign key constraints not possible for domains")
          elseif is_kw("GENERATED") or is_kw("AS") then
            fail_at(at, "ERROR", "specifying GENERATED not supported for domains")
          elseif cname then
            syntax()
          else
            break
          end
        end
        return s
      elseif w == "alter" then
        -- ALTER DOMAIN [db.]d SET DEFAULT e | DROP DEFAULT | SET NOT NULL | DROP NOT NULL |
        -- ADD [CONSTRAINT n] NOT NULL | CHECK (e) [NOT VALID] | DROP CONSTRAINT [IF EXISTS]
        -- n [RESTRICT | CASCADE] | RENAME CONSTRAINT n TO m | VALIDATE CONSTRAINT n |
        -- RENAME TO m (gram.y AlterDomainStmt, DomainConstraintElem)
        local s = { kind = "alter_domain" }
        s.schema, s.name = qualified()
        if accept_kw("SET") then
          if accept_kw("DEFAULT") then
            s.action = "set_default"
            s.default, s.default_sql = default_value()
          else
            expect_kw("NOT")
            expect_kw("NULL")
            s.action = "set_not_null"
          end
        elseif accept_kw("DROP") then
          if accept_kw("DEFAULT") then
            s.action = "drop_default"
          elseif accept_kw("NOT") then
            expect_kw("NULL")
            s.action = "drop_not_null"
          else
            expect_kw("CONSTRAINT")
            s.action = "drop_constraint"
            s.if_exists = if_exists()
            s.constraint = (name(true))
            if accept_kw("CASCADE") then
              s.cascade = true
            else
              accept_kw("RESTRICT")
            end
          end
        elseif accept_kw("ADD") then
          s.action = "add_constraint"
          local at = peek()
          local cname
          if accept_kw("CONSTRAINT") then
            cname = name(true)
          end
          if is_kw("CHECK") then
            s.constraint = domain_check(cname, at, true)
          else
            expect_kw("NOT")
            expect_kw("NULL")
            s.constraint = { kind = "n", name = cname }
            if is_kw("NOT") and is_word("VALID", 1) then
              fail_at(peek(), "ERROR", "NOT NULL constraints cannot be marked NOT VALID")
            end
          end
        elseif accept_kw("RENAME") then
          if accept_kw("CONSTRAINT") then
            s.action = "rename_constraint"
            s.constraint = (name(true))
          else
            s.action = "rename"
          end
          expect_kw("TO")
          s.new = (name(true))
        elseif accept_word("VALIDATE") then
          expect_kw("CONSTRAINT")
          s.action = "validate_constraint"
          s.constraint = (name(true))
        else
          syntax()
        end
        return s
      end
      -- DROP DOMAIN [IF EXISTS] [db.]d, ... [CASCADE | RESTRICT]
      local s = { kind = "drop_domain", if_exists = if_exists(), names = {} }
      repeat
        local schema, n = qualified()
        s.names[#s.names + 1] = { schema = schema, name = n }
      until not accept_op(",")
      if accept_kw("CASCADE") then
        s.cascade = true
      else
        accept_kw("RESTRICT")
      end
      return s
    end

    -- CREATE MATERIALIZED VIEW [IF NOT EXISTS] [db.]v [(columns)] [USING format] [WITH
    -- (...)] AS select [WITH [NO] DATA] (gram.y CreateMatViewStmt; USING and WITH as a
    -- table's), after VIEW.
    local function parse_create_matview(start)
      local s = { kind = "create_matview", with = {}, if_not_exists = if_not_exists() }
      s.schema, s.name = qualified()
      if accept_op("(") then
        s.columns = {}
        repeat
          s.columns[#s.columns + 1] = name(true)
        until not accept_op(",")
        expect_op(")")
      end
      table_options(s)
      if s.without_rowid then
        syntax()
      end
      expect_kw("AS")
      local nv = nvar
      local sel, from = query_before_data()
      s.select = sel
      s.select_sql = sql:sub(from.pos, toks[i - 1].stop)
      if nvar > nv then
        fail_at(start, "ERROR", "materialized views may not be defined using bound parameters")
      end
      if accept_kw("WITH") then
        s.no_data = accept_kw("NO") or nil
        if not accept_word("DATA") then
          syntax()
        end
      end
      s.line, s.col = start.line, start.col
      return s
    end

    -- [IF NOT EXISTS] [db.]c [FOR charset] FROM [db.]source [NO PAD | PAD SPACE] (9075-2 11.43),
    -- after CREATE COLLATION; FOR may be left out, as PostgreSQL does.
    local function parse_collation()
      local s = { kind = "create_collation" }
      if is_word("IF") then
        nonstd("CREATE COLLATION IF NOT EXISTS")
        i = i + 1
        expect_kw("NOT")
        expect_kw("EXISTS")
        s.if_not_exists = true
      end
      s.schema, s.name = qualified()
      if accept_kw("FOR") then
        s.charset = later_parsers("charset").written()
      elseif is_op("(") then
        unsupported(peek(), "CREATE COLLATION with options")
      else
        nonstd("CREATE COLLATION without FOR")
      end
      expect_kw("FROM")
      s.source = (qualified(true))
      if is_word("NO") and is_word("PAD", 1) then
        i = i + 2
        s.pad = false
      elseif is_word("PAD") and is_word("SPACE", 1) then
        i = i + 2
        s.pad = true
      end
      return s
    end

    local function parse_create_med(start, temp)
      -- after CREATE [TEMP]
      if accept_word("SEQUENCE") then
        return parse_sequence("create", temp)
      elseif not temp and is_kw("MATERIALIZED") and is_kw("VIEW", 1) then
        i = i + 2
        return parse_create_matview(start)
      elseif not temp and accept_word("DOMAIN") then
        return parse_domain("create")
      elseif not temp and accept_word("TYPE") then
        return later_parsers("type").create()
      elseif not temp and accept_word("COLLATION") then
        return parse_collation()
      elseif not temp and is_word("CHARACTER") and is_kw("SET", 1) then
        i = i + 2
        return later_parsers("charset").create()
      elseif not temp and accept_word("TRANSLATION") then
        return later_parsers("charset").create_translation()
      elseif not temp and accept_word("XMLSCHEMA") then
        return later_parsers("xml").create_schema()
      elseif not temp and accept_word("ASSERTION") then
        return parse_assertion("create")
      elseif temp then
        return nil
      elseif is_kw("FOREIGN") and is_kw("TABLE", 1) then
        i = i + 2
        return parse_create_table(start, false, true)
      elseif is_kw("FOREIGN") and is_word("DATA", 1) then
        i = i + 2
        if not accept_word("WRAPPER") then
          syntax()
        end
        local s = { kind = "create_fdw", name = (name(true)) }
        fdw_options(s)
        s.options = generic()
        return s
      elseif accept_word("SERVER") then
        local s = { kind = "create_server", if_not_exists = if_not_exists() }
        s.name = (name(true))
        if accept_word("TYPE") then
          local v = peek()
          if v.type ~= "string" then
            syntax(v)
          end
          i = i + 1
          s.type = v.value
        end
        if accept_word("VERSION") then
          local v = peek()
          if v.type ~= "string" and not is_kw("NULL") then
            syntax(v)
          end
          i = i + 1
          s.version = v.type == "string" and v.value or nil
        end
        expect_kw("FOREIGN")
        if not (accept_word("DATA") and accept_word("WRAPPER")) then
          syntax()
        end
        s.fdw = (name(true))
        s.options = generic()
        return s
      elseif is_word("USER") and is_word("MAPPING", 1) then
        i = i + 2
        local s = { kind = "create_user_mapping", if_not_exists = if_not_exists() }
        s.user = mapping_user()
        if not accept_word("SERVER") then
          syntax()
        end
        s.server = (name(true))
        s.options = generic()
        return s
      end
      return nil
    end

    local function parse_alter_med()
      -- after ALTER
      if accept_word("SEQUENCE") then
        return parse_sequence("alter")
      elseif accept_word("DOMAIN") then
        return parse_domain("alter")
      elseif accept_word("TYPE") then
        return later_parsers("type").alter()
      elseif is_kw("FOREIGN") and is_word("DATA", 1) then
        i = i + 2
        if not accept_word("WRAPPER") then
          syntax()
        end
        local s = { kind = "alter_fdw", name = (name(true)) }
        if is_kw("RENAME") then
          i = i + 1
          expect_kw("TO")
          s.rename = (name(true))
          return s
        elseif is_word("OWNER") then
          unsupported(peek(), "OWNER TO of a foreign-data wrapper")
        end
        fdw_options(s)
        s.options = generic(true)
        if s.handler == nil and s.validator == nil and not s.options then
          syntax()
        end
        return s
      elseif accept_word("SERVER") then
        local s = { kind = "alter_server", name = (name(true)) }
        if is_kw("RENAME") then
          i = i + 1
          expect_kw("TO")
          s.rename = (name(true))
          return s
        elseif is_word("OWNER") then
          unsupported(peek(), "OWNER TO of a server")
        end
        if accept_word("VERSION") then
          local v = peek()
          if v.type ~= "string" and not is_kw("NULL") then
            syntax(v)
          end
          i = i + 1
          s.version = v.type == "string" and v.value or false
        end
        s.options = generic(true)
        if s.version == nil and not s.options then
          syntax()
        end
        return s
      elseif is_word("USER") and is_word("MAPPING", 1) then
        i = i + 2
        local s = { kind = "alter_user_mapping" }
        s.user = mapping_user()
        if not accept_word("SERVER") then
          syntax()
        end
        s.server = (name(true))
        s.options = generic(true)
        if not s.options then
          syntax()
        end
        return s
      end
      return nil
    end

    local function parse_drop_med()
      -- after DROP
      if accept_word("SEQUENCE") then
        return parse_sequence("drop")
      elseif is_kw("MATERIALIZED") and is_kw("VIEW", 1) then
        -- DROP MATERIALIZED VIEW [IF EXISTS] [db.]v, ... [CASCADE | RESTRICT]
        i = i + 2
        local s = { kind = "drop_matview", if_exists = if_exists(), names = {} }
        repeat
          local schema, n = qualified()
          s.names[#s.names + 1] = { schema = schema, name = n }
        until not accept_op(",")
        if accept_kw("CASCADE") then
          s.cascade = true
        else
          accept_kw("RESTRICT")
        end
        return s
      elseif accept_word("DOMAIN") then
        return parse_domain("drop")
      elseif accept_word("TYPE") then
        -- DROP TYPE [IF EXISTS] [db.]t, ... [CASCADE | RESTRICT]
        local s = parse_domain("drop")
        s.kind = "drop_type"
        return s
      elseif accept_word("COLLATION") then
        -- DROP COLLATION [IF EXISTS] [db.]c, ... [CASCADE | RESTRICT] (11.44)
        local s = parse_domain("drop")
        s.kind = "drop_collation"
        return s
      elseif is_word("CHARACTER") and is_kw("SET", 1) then
        i = i + 2
        return later_parsers("charset").drop()
      elseif accept_word("TRANSLATION") then
        return later_parsers("charset").drop("drop_translation")
      elseif accept_word("XMLSCHEMA") then
        -- DROP XMLSCHEMA [IF EXISTS] [db.]x, ... [CASCADE | RESTRICT]: flatql's
        nonstd("DROP XMLSCHEMA")
        local s = parse_domain("drop")
        s.kind = "drop_xmlschema"
        return s
      elseif accept_word("ASSERTION") then
        return parse_assertion("drop")
      elseif is_kw("FOREIGN") and is_kw("TABLE", 1) then
        -- DROP FOREIGN TABLE [IF EXISTS] [db.]t, ... [CASCADE | RESTRICT] (gram.y DropStmt)
        i = i + 2
        local s = { kind = "drop_foreign_table", if_exists = if_exists(), tables = {} }
        repeat
          local schema, tname = qualified()
          s.tables[#s.tables + 1] = { schema = schema, name = tname }
        until not accept_op(",")
        if accept_kw("CASCADE") then
          s.cascade = true
        else
          accept_kw("RESTRICT")
        end
        return s
      elseif is_kw("FOREIGN") and is_word("DATA", 1) then
        i = i + 2
        if not accept_word("WRAPPER") then
          syntax()
        end
        return drop_names({ kind = "drop_fdw", if_exists = if_exists() })
      elseif accept_word("SERVER") then
        return drop_names({ kind = "drop_server", if_exists = if_exists() })
      elseif is_word("USER") and is_word("MAPPING", 1) then
        i = i + 2
        local s = { kind = "drop_user_mapping", if_exists = if_exists() }
        s.user = mapping_user()
        if not accept_word("SERVER") then
          syntax()
        end
        s.server = (name(true))
        return s
      end
      return nil
    end

    built.med = {
      generic = generic,
      seq_option = seq_option,
      seq_options = seq_options,
      create = parse_create_med,
      alter = parse_alter_med,
      drop = parse_drop_med,
    }
    return built.med
  end

  local function parse_create()
    local start = peek()
    expect_kw("CREATE")
    if
      (is_word("GLOBAL") or is_word("LOCAL"))
      and (is_kw("TEMP", 1) or is_kw("TEMPORARY", 1))
      and is_kw("TABLE", 2)
    then
      i = i + 1 -- GLOBAL | LOCAL TEMPORARY (the standard's F531): a TEMP table, as PostgreSQL
    end
    local temp = accept_kw("TEMP") or accept_kw("TEMPORARY")
    if accept_kw("TABLE") then
      return parse_create_table(start, temp)
    end
    local t = peek()
    if not temp and is_word("ROLE") and is_name(1) then
      no_privileges(start, "CREATE ROLE")
    end
    local med = later_parsers().create(start, temp)
    if med then
      return med
    end
    if is_kw("VIRTUAL") then
      unsupported(t, "virtual tables")
    elseif (is_kw("INDEX") or is_kw("UNIQUE")) and not temp then
      -- CREATE [UNIQUE] INDEX [IF NOT EXISTS] [db.]name ON table [USING type]
      -- (term [COLLATE c] [ASC|DESC], ...) [WHERE expr]  (parse.y; USING is PostgreSQL's)
      local s = { kind = "create_index", unique = accept_kw("UNIQUE") }
      expect_kw("INDEX")
      if accept_kw("IF") then
        expect_kw("NOT")
        expect_kw("EXISTS")
        s.if_not_exists = true
      end
      s.schema, s.name = qualified()
      expect_kw("ON")
      s.table = (name(true))
      if accept_kw("USING") then
        s.using = (name(true))
      end
      expect_op("(")
      s.terms = {}
      repeat
        local from = peek()
        local e = parse_expr()
        local term = { sql = sql:sub(from.pos, toks[i - 1].stop) }
        if e.kind == "collate" then
          term.collate = e.collation
          e = e.expr
        end
        if e.kind == "literal" and type(e.value) == "string" then
          e = { kind = "column", name = e.value } -- build.c sqlite3StringToId
        end
        term.expr = e
        if accept_kw("ASC") then
          term.desc = false
        elseif accept_kw("DESC") then
          term.desc = true
        end
        if is_kw("NULLS") then
          local w = peek(1)
          fail_at(
            peek(),
            "ERROR",
            "unsupported use of NULLS %s",
            w.type == "keyword" and w.value or "FIRST"
          )
        end
        s.terms[#s.terms + 1] = term
      until not accept_op(",")
      expect_op(")")
      s.nulls_not_distinct = null_treatment() -- PostgreSQL's place for it
      if not s.unique then
        s.nulls_not_distinct = nil -- says nothing of an index not UNIQUE, as there
      end
      if accept_kw("WHERE") then
        local from = peek()
        s.where = parse_expr()
        s.where_sql = sql:sub(from.pos, toks[i - 1].stop)
      end
      s.line, s.col = start.line, start.col
      return s
    elseif accept_kw("VIEW") then
      local s = { kind = "create_view", temp = temp }
      if accept_kw("IF") then
        expect_kw("NOT")
        expect_kw("EXISTS")
        s.if_not_exists = true
      end
      s.schema, s.name = qualified()
      if is_word("OF") and is_name(1) then
        later_parsers("type").view_of(s)
      elseif accept_op("(") then
        s.columns = {}
        repeat
          s.columns[#s.columns + 1] = name(true)
        until not accept_op(",")
        expect_op(")")
      end
      expect_kw("AS")
      local nv = nvar
      local from = peek()
      s.select = parse_select()
      s.select_sql = sql:sub(from.pos, toks[i - 1].stop)
      if nvar > nv then
        fail_at(start, "ERROR", "parameters are not allowed in views")
      end
      -- WITH [CASCADED | LOCAL] CHECK OPTION (the standard's; CASCADED when not said)
      if accept_kw("WITH") then
        if accept_word("LOCAL") then
          s.check_option = "local"
        else
          s.check_option = "cascaded"
          accept_word("CASCADED")
        end
        expect_kw("CHECK")
        expect_word("OPTION")
      end
      s.line, s.col = start.line, start.col
      return s
    elseif accept_kw("TRIGGER") then
      return parse_create_trigger(start, temp)
    elseif is_kw("DATABASE") then
      i = i + 1
      local s = { kind = "create_database" }
      if accept_kw("IF") then
        expect_kw("NOT")
        expect_kw("EXISTS")
        s.if_not_exists = true
      end
      s.name = (name(true))
      return s
    elseif t.type == "id" and t.value:upper() == "EXTENSION" then
      nonstd("EXTENSION")
      -- PostgreSQL's CREATE EXTENSION [IF NOT EXISTS] name [WITH] [VERSION v] [CASCADE].
      i = i + 1
      local s = { kind = "create_extension" }
      if accept_kw("IF") then
        expect_kw("NOT")
        expect_kw("EXISTS")
        s.if_not_exists = true
      end
      s.name = (name(true))
      accept_kw("WITH")
      local function word_is(w)
        local u = peek()
        return (u.type == "id" and not u.quoted or u.type == "keyword") and u.value:upper() == w
      end
      if word_is("VERSION") then
        i = i + 1
        local v = peek()
        if v.type ~= "string" and v.type ~= "integer" and v.type ~= "float" and v.type ~= "id" then
          syntax(v)
        end
        i = i + 1
        s.version = v.value
      end
      if word_is("CASCADE") then
        i = i + 1
        s.cascade = true
      end
      return s
    end
    syntax(t)
  end

  local function parse_drop()
    local start = peek()
    expect_kw("DROP")
    if is_word("ROLE") and is_name(1) then
      no_privileges(start, "DROP ROLE")
    end
    local med = later_parsers().drop()
    if med then
      return med
    end
    if accept_kw("TABLE") then
      local s = { kind = "drop_table" }
      if accept_kw("IF") then
        expect_kw("EXISTS")
        s.if_exists = true
      end
      s.schema, s.name = qualified()
      s.cascade = drop_behavior()
      return s
    end
    if accept_kw("VIEW") then
      local s = { kind = "drop_view" }
      if accept_kw("IF") then
        expect_kw("EXISTS")
        s.if_exists = true
      end
      s.schema, s.name = qualified()
      s.cascade = drop_behavior()
      return s
    end
    local t = peek()
    if accept_kw("INDEX") then
      local s = { kind = "drop_index" }
      if accept_kw("IF") then
        expect_kw("EXISTS")
        s.if_exists = true
      end
      s.schema, s.name = qualified()
      return s
    elseif accept_kw("TRIGGER") then
      local s = { kind = "drop_trigger" }
      if accept_kw("IF") then
        expect_kw("EXISTS")
        s.if_exists = true
      end
      s.schema, s.name = qualified()
      return s
    elseif is_kw("DATABASE") then
      i = i + 1
      local s = { kind = "drop_database" }
      if accept_kw("IF") then
        expect_kw("EXISTS")
        s.if_exists = true
      end
      s.name = (name(true))
      return s
    elseif t.type == "id" and t.value:upper() == "EXTENSION" then
      nonstd("EXTENSION")
      i = i + 1
      local s = { kind = "drop_extension" }
      if accept_kw("IF") then
        expect_kw("EXISTS")
        s.if_exists = true
      end
      s.name = (name(true))
      local u = peek()
      local w = (u.type == "keyword" or u.type == "id" and not u.quoted) and u.value:upper()
      if w == "CASCADE" then
        fail_at(
          u,
          "UNSUPPORTED",
          "DROP EXTENSION ... CASCADE is not supported: drop what uses it first"
        )
      elseif w == "RESTRICT" then
        i = i + 1
      end
      return s
    end
    syntax(t)
  end

  -- A word that is a name or a keyword, upper-cased (ISOLATION, LEVEL, READ, ...).
  -- ISOLATION LEVEL {READ UNCOMMITTED | READ COMMITTED | REPEATABLE READ | SERIALIZABLE}
  -- (SQL-92), as flatql names the levels.
  local function isolation_level()
    if not accept_word("LEVEL") then
      syntax()
    end
    local t = peek()
    local w = word()
    if w == "READ" then
      local w2 = word()
      if w2 == "UNCOMMITTED" or w2 == "COMMITTED" then
        return "read_" .. w2:lower()
      end
    elseif w == "REPEATABLE" and word() == "READ" then
      return "repeatable_read"
    elseif w == "SERIALIZABLE" then
      return "serializable"
    end
    syntax(t)
  end

  -- Transaction modes, separated by commas (the standard's <transaction characteristics>,
  -- gram.y transaction_mode_list): ISOLATION LEVEL ..., READ ONLY, READ WRITE, DIAGNOSTICS
  -- SIZE n (the standard's F124). Into s: s.isolation, s.read_only (true or false; nil when
  -- not said), s.diagnostics_size. required: one at least.
  local function transaction_modes(s, required)
    local any = false
    repeat
      if accept_word("ISOLATION") then
        s.isolation = isolation_level()
      elseif is_word("READ") and (is_word("ONLY", 1) or is_word("WRITE", 1)) then
        i = i + 1
        s.read_only = word() == "ONLY"
      elseif is_word("DIAGNOSTICS") and is_word("SIZE", 1) then
        i = i + 2
        local sign = accept_op("-") and -1 or 1
        local t = peek()
        if t.type ~= "integer" then
          syntax(t)
        end
        i = i + 1
        s.diagnostics_size = sign * assert(tonumber(t.value))
      elseif any or required then
        syntax()
      else
        return s
      end
      any = true
    until not accept_op(",")
    return s
  end

  -- COMMIT / ROLLBACK's AND [NO] CHAIN (the standard's T261): s.chain.
  local function chain(s)
    if accept_kw("AND") then
      s.chain = not accept_kw("NO")
      expect_word("CHAIN")
    end
    return s
  end

  -- Transactions (parse.y cmd ::= BEGIN / COMMIT / ROLLBACK / SAVEPOINT / RELEASE), SET
  -- TRANSACTION, PRAGMA.
  local function parse_transaction(kw)
    i = i + 1
    if kw == "BEGIN" then
      nonstd("BEGIN (as START TRANSACTION)")
      local s = { kind = "begin" }
      if accept_kw("DEFERRED") then
        s.mode = "deferred"
      elseif accept_kw("IMMEDIATE") then
        s.mode = "immediate"
      elseif accept_kw("EXCLUSIVE") then
        s.mode = "exclusive"
      end
      local function is_mode()
        return is_word("ISOLATION")
          or is_word("READ") and (is_word("ONLY", 1) or is_word("WRITE", 1))
          or is_word("DIAGNOSTICS") and is_word("SIZE", 1)
      end
      if accept_kw("TRANSACTION") and is_name() and not is_mode() then
        name(true) -- a transaction's name: ignored, as SQLite
      end
      return transaction_modes(s) -- PostgreSQL's BEGIN [modes]
    elseif kw == "COMMIT" or kw == "END" then
      if kw == "END" then
        nonstd("END (as COMMIT)")
      end
      if kw == "COMMIT" and accept_word("WORK") then
        return chain({ kind = "commit" }) -- the standard's
      end
      if accept_kw("TRANSACTION") and is_name() and not is_kw("AND") then
        name(true)
      end
      return chain({ kind = "commit" })
    elseif kw == "ROLLBACK" then
      local tx = accept_kw("TRANSACTION") or accept_word("WORK")
      if accept_kw("TO") then
        accept_kw("SAVEPOINT")
        return { kind = "rollback_to", name = (name(true)) }
      end
      if tx and is_name() and not is_kw("AND") then
        name(true)
      end
      return chain({ kind = "rollback" })
    elseif kw == "SAVEPOINT" then
      return { kind = "savepoint", name = (name(true)) }
    elseif kw == "RELEASE" then
      accept_kw("SAVEPOINT")
      return { kind = "release", name = (name(true)) }
    elseif kw == "SET" then
      if is_descriptor(is_word, 0) then
        return later_parsers("dynamic").SET()
      elseif accept_word("CONSTRAINTS") then
        -- SET CONSTRAINTS ALL | [db.]name, ... DEFERRED | IMMEDIATE (the standard's F721,
        -- PostgreSQL's gram.y ConstraintsSetStmt)
        local s = { kind = "set_constraints" }
        if not accept_kw("ALL") then
          s.names = {}
          repeat
            local schema, n = qualified()
            s.names[#s.names + 1] = { schema = schema, name = n }
          until not accept_op(",")
        end
        if accept_kw("DEFERRED") then
          s.mode = "deferred"
        else
          expect_kw("IMMEDIATE")
          s.mode = "immediate"
        end
        return s
      end
      if accept_kw("TRANSACTION") then
        return transaction_modes({ kind = "set_isolation", scope = "transaction" }, true)
      end
      for _, what in ipairs({ "CATALOG", "SCHEMA", "NAMES", "PATH" }) do
        if accept_word(what) then
          -- SET SCHEMA 'name', SET CATALOG, SET NAMES (the standard's F761, 9075-2 19.5 to
          -- 19.7), SET PATH (S071, 19.8): a value, computed when it runs
          return { kind = "set_session", what = what:lower(), value = parse_expr() }
        end
      end
      local group = later_parsers("type").set_transform()
      if group then
        return group
      elseif is_word("ROLE") and (is_name(1) or peek(1).type == "string") then
        no_privileges(peek(), "SET ROLE")
      elseif is_word("SESSION") and is_word("AUTHORIZATION", 1) then
        no_privileges(peek(), "SET SESSION AUTHORIZATION")
      end
      local none = is_word("NO") and is_word("COLLATION", 1)
      if none or is_word("COLLATION") then
        -- SET COLLATION value | SET NO COLLATION [FOR character sets] (F693, 19.10)
        local s = { kind = "set_session", what = "collation" }
        i = i + (none and 2 or 1)
        if not none then
          s.value = parse_expr()
        end
        if accept_kw("FOR") then
          s.charsets = {}
          repeat
            s.charsets[#s.charsets + 1] = later_parsers("charset").written()
          until not accept_op(",")
        end
        return s
      end
      if is_word("XML") and is_word("OPTION", 1) then
        -- SET XML OPTION {DOCUMENT | CONTENT} (9075-14 16.1)
        i = i + 2
        local s = { kind = "set_session", what = "xml option", document = accept_word("DOCUMENT") }
        if not s.document then
          expect_word("CONTENT")
        end
        return s
      end
      if accept_word("TIME") then
        -- SET TIME ZONE value | LOCAL (F411, 9075-2 19.4) | DEFAULT (PostgreSQL's)
        if not accept_word("ZONE") then
          syntax()
        end
        local s = { kind = "set_session", what = "time zone" }
        if accept_kw("DEFAULT") then
          nonstd("SET TIME ZONE DEFAULT (as LOCAL)")
        elseif not accept_word("LOCAL") then
          s.value = parse_expr()
          if s.value.kind == "literal" then
            nonstd("SET TIME ZONE to a number or a text")
          end
        end
        return s
      end
      if not accept_word("SESSION") then
        syntax()
      end
      if not accept_word("CHARACTERISTICS") then
        syntax()
      end
      expect_kw("AS")
      expect_kw("TRANSACTION")
      return transaction_modes({ kind = "set_isolation", scope = "session" }, true)
    end
    -- PRAGMA [schema.]name [= value | (value)] (parse.y cmd ::= PRAGMA)
    local s = { kind = "pragma" }
    local a = name(true)
    if accept_op(".") then
      s.schema, s.name = a, name(true)
    else
      s.name = a
    end
    local function value()
      local t = peek()
      if t.type == "string" then
        i = i + 1
        return t.value
      elseif t.type == "integer" or t.type == "float" then
        i = i + 1
        return t.value
      elseif is_op("-") or is_op("+") then
        local sign = t.value
        i = i + 1
        local n = peek()
        if n.type ~= "integer" and n.type ~= "float" then
          syntax(n)
        end
        i = i + 1
        return sign == "-" and -n.value or n.value
      end
      -- A name or ON, YES, ... (parse.y nmnum), as written.
      if (t.type == "id" and not t.quoted) or t.type == "keyword" or t.type == "id" then
        i = i + 1
        return t.value
      end
      syntax(t)
    end
    if accept_op("=") then
      s.value = value()
    elseif accept_op("(") then
      s.value = value()
      expect_op(")")
    end
    return s
  end

  function parse_statement(explained, with)
    local t = peek()
    if
      t.type ~= "eof"
      and is_kw("WITH", 1)
      and xml_options(2)
      and (is_kw("INSERT") or is_kw("UPDATE") or is_kw("DELETE") or is_word("MERGE"))
    then
      return later_parsers("xml").scoped(function()
        return parse_statement(explained)
      end, true)
    elseif with == nil and is_kw("WITH") and xml_options(1) then
      return later_parsers("xml").scoped(function()
        return parse_statement(explained, with_clause(true) or false)
      end)
    end
    if t.type == "keyword" or with ~= nil then
      local kw = t.value
      if kw == "EXPLAIN" and (explained or with ~= nil) then
        syntax(t)
      elseif kw == "EXPLAIN" and is_kw("QUERY", 1) then
        -- EXPLAIN QUERY PLAN statement (parse.y ecmd ::= explain cmdx): its plan, not run.
        i = i + 2
        expect_kw("PLAN")
        return { kind = "explain", stmt = parse_statement(true) }
      elseif kw == "WITH" or with ~= nil then
        -- A statement's WITH: before SELECT, INSERT, UPDATE or DELETE (parse.y cmd).
        if with == nil then
          with = with_clause()
        end
        local u = peek()
        local s
        if
          is_kw("SELECT")
          or is_kw("VALUES")
          or is_kw("TABLE")
          or is_op("(") and paren_query(0)
        then
          return parse_select(with)
        elseif is_kw("INSERT") then
          s = parse_insert()
        elseif is_kw("UPDATE") then
          s = parse_update()
        elseif is_kw("DELETE") then
          s = parse_delete()
        elseif is_kw("REPLACE") then
          s = parse_insert(true)
        elseif is_word("MERGE") and is_kw("INTO", 1) then
          if with and with.recursive then
            fail_at(u, "SYNTAX", "WITH RECURSIVE is not supported for MERGE statement")
          end
          s = later_parsers("merge")()
        else
          syntax(u)
        end
        s.ctes = with or nil
        return s
      elseif kw == "SELECT" or kw == "VALUES" or kw == "TABLE" then
        return parse_select()
      elseif kw == "INSERT" then
        return parse_insert()
      elseif kw == "REPLACE" then
        return parse_insert(true)
      elseif kw == "UPDATE" then
        return parse_update()
      elseif kw == "DELETE" then
        return parse_delete()
      elseif kw == "CREATE" and is_word("SCHEMA", 1) then
        -- CREATE SCHEMA [IF NOT EXISTS] name [AUTHORIZATION user] [element ...] (the
        -- standard's <schema definition>; flatql's schema is a database)
        i = i + 2
        local s = { kind = "create_schema", elements = {} }
        if accept_kw("IF") then
          expect_kw("NOT")
          expect_kw("EXISTS")
          s.if_not_exists = true
        end
        if accept_word("AUTHORIZATION") then
          s.authorization = (name(true)) -- PostgreSQL's: the schema named after the user
          s.name = s.authorization
        else
          s.name = schema_name()
          if accept_word("AUTHORIZATION") then
            s.authorization = (name(true))
          end
        end
        local function default_set() -- DEFAULT CHARACTER SET c, before or after PATH (11.1)
          if is_kw("DEFAULT") and is_word("CHARACTER", 1) and is_kw("SET", 2) then
            i = i + 3
            s.charset = later_parsers("charset").written()
          end
        end
        default_set()
        if accept_word("PATH") then
          -- PATH db, ... (the standard's <schema path specification>, S071)
          s.path = {}
          local seen = {}
          repeat
            local u = peek()
            local n = schema_name():lower()
            if seen[n] then
              fail_at(u, "ERROR", "schema %s is twice in the path", n)
            end
            s.path[#s.path + 1], seen[n] = n, true
          until not accept_op(",")
          if not s.charset then
            default_set()
          end
        end
        while is_kw("CREATE") or is_word("GRANT") do
          local u = peek()
          if is_word("GRANT") then
            no_privileges(u, "GRANT")
          end
          local el = parse_statement() --[[@as table]]
          local ek = el.kind
          if
            ek ~= "create_table"
            and ek ~= "create_view"
            and ek ~= "create_index"
            and ek ~= "create_sequence"
            and ek ~= "create_trigger"
            and ek ~= "create_routine"
            and ek ~= "create_type"
            and ek ~= "create_collation"
            and ek ~= "create_xmlschema"
            and ek ~= "create_charset"
            and ek ~= "create_translation"
            and ek ~= "create_cast"
            and ek ~= "create_ordering"
            and ek ~= "create_transform"
          then
            fail_at(
              u,
              "SYNTAX",
              "CREATE SCHEMA takes CREATE TABLE, VIEW, INDEX, SEQUENCE, TRIGGER, FUNCTION, "
                .. "PROCEDURE, TYPE, COLLATION, CHARACTER SET, TRANSLATION, CAST, ORDERING, "
                .. "TRANSFORM, XMLSCHEMA"
            )
          end
          el.line, el.col = el.line or u.line, el.col or u.col
          s.elements[#s.elements + 1] = el
        end
        if s.if_not_exists and #s.elements > 0 then
          -- gram.y: CREATE SCHEMA IF NOT EXISTS cannot include schema elements
          fail_at(t, "SYNTAX", "CREATE SCHEMA IF NOT EXISTS cannot include schema elements")
        end
        return s
      elseif
        kw == "CREATE"
        and (
          is_word("FUNCTION", 1)
          or is_word("PROCEDURE", 1)
          or (is_kw("OR", 1) and is_kw("REPLACE", 2))
          or M.method_at(peek(1), peek(2))
        )
      then
        return later_parsers("routine").create(t)
      elseif kw == "CREATE" and is_kw("CAST", 1) then
        return later_parsers("routine").create_cast()
      elseif is_word("ORDERING", 1) and (kw == "CREATE" or kw == "DROP") then
        return later_parsers("type").ordering(kw:lower())
      elseif
        (is_word("TRANSFORM", 1) or is_word("TRANSFORMS", 1))
        and (kw == "CREATE" or kw == "ALTER" or kw == "DROP")
      then
        return later_parsers("type").transform(kw:lower())
      elseif kw == "CREATE" then
        return parse_create()
      elseif kw == "DROP" and is_word("SCHEMA", 1) then
        -- DROP SCHEMA [IF EXISTS] name, ... [RESTRICT | CASCADE]
        i = i + 2
        local s = { kind = "drop_schema", names = {} }
        if accept_kw("IF") then
          expect_kw("EXISTS")
          s.if_exists = true
        end
        repeat
          s.names[#s.names + 1] = schema_name()
        until not accept_op(",")
        s.cascade = drop_behavior()
        return s
      elseif
        kw == "DROP"
        and (
          is_word("FUNCTION", 1)
          or is_word("PROCEDURE", 1)
          or is_word("ROUTINE", 1)
          or is_word("SPECIFIC", 1)
          or M.method_at(peek(1), peek(2))
        )
      then
        if
          is_word("SPECIFIC", 1)
          and not (is_word("FUNCTION", 2) or is_word("PROCEDURE", 2) or is_word("ROUTINE", 2))
          and not M.method_at(peek(2), peek(3))
        then
          syntax(peek(2))
        end
        return later_parsers("routine").drop()
      elseif kw == "DROP" and is_kw("CAST", 1) then
        return later_parsers("routine").drop_cast()
      elseif kw == "DROP" then
        return parse_drop()
      elseif
        kw == "BEGIN"
        or kw == "COMMIT"
        or kw == "END"
        or kw == "ROLLBACK"
        or kw == "SAVEPOINT"
        or kw == "RELEASE"
        or kw == "SET"
        or kw == "PRAGMA"
      then
        return parse_transaction(kw)
      elseif kw == "ATTACH" then
        -- attach.c: ATTACH [DATABASE] expr AS name (the name a name or a string).
        i = i + 1
        accept_kw("DATABASE")
        local s = { kind = "attach", file = parse_expr() }
        expect_kw("AS")
        s.name = (name(true))
        return s
      elseif kw == "DETACH" then
        i = i + 1
        accept_kw("DATABASE")
        return { kind = "detach", name = (name(true)) }
      elseif kw == "ALTER" then
        -- PostgreSQL's ALTER EXTENSION [db.]name UPDATE [TO v] (the database flatql's).
        local u = peek(1)
        if u and u.type == "id" and not u.quoted and u.value:upper() == "EXTENSION" then
          i = i + 2
          local s = { kind = "alter_extension" }
          s.schema, s.name = qualified()
          local w = peek()
          if
            not (
              (w.type == "id" and not w.quoted or w.type == "keyword")
              and w.value:upper() == "UPDATE"
            )
          then
            syntax(w)
          end
          i = i + 1
          if accept_kw("TO") then
            local v = peek()
            if
              v.type ~= "string"
              and v.type ~= "integer"
              and v.type ~= "float"
              and v.type ~= "id"
            then
              syntax(v)
            end
            i = i + 1
            s.version = v.value
          end
          return s
        end
        if is_kw("TABLE", 1) then
          i = i + 2
          return parse_alter_table(t)
        elseif is_kw("FOREIGN", 1) and is_kw("TABLE", 2) then
          i = i + 3
          return parse_alter_table(t, true)
        elseif is_kw("MATERIALIZED", 1) and is_kw("VIEW", 2) then
          i = i + 3
          return parse_alter_table(t, false, true)
        end
        i = i + 1
        local med = later_parsers().alter()
        if med then
          return med
        end
        syntax(peek())
      elseif kw == "REINDEX" then
        -- REINDEX [[db.]name] (parse.y): a collation, a table or an index.
        i = i + 1
        local s = { kind = "reindex" }
        local u = peek()
        if u.type == "id" or u.type == "keyword" and not FROM_FOLLOW[u.value] then
          s.schema, s.name = qualified()
        end
        return s
      elseif kw == "ANALYZE" then
        -- ANALYZE [[db.]name] (parse.y): a database, a table or an index.
        i = i + 1
        local s = { kind = "analyze" }
        local u = peek()
        if u.type == "id" or u.type == "keyword" and not FROM_FOLLOW[u.value] then
          s.schema, s.name = qualified()
        end
        return s
      elseif kw == "VACUUM" then
        -- VACUUM [name] [INTO expr] (parse.y cmd ::= VACUUM vinto | VACUUM nm vinto): name a
        -- database, or (flatql's) a table, [db.]table.
        i = i + 1
        local s = { kind = "vacuum" }
        local u = peek()
        if (u.type == "id" or u.type == "string" or u.type == "keyword") and not is_kw("INTO") then
          if u.type == "string" then
            i = i + 1
            s.name, s.ntok = u.value, u
          else
            s.schema, s.name = qualified()
          end
        end
        if accept_kw("INTO") then
          s.into = parse_expr()
        end
        return s
      elseif UNSUPPORTED_STATEMENTS[kw] then
        unsupported(t, UNSUPPORTED_STATEMENTS[kw])
      end
    elseif is_op("(") and paren_query(0) then
      return parse_select() -- ( query ) [UNION ...] [ORDER BY ...]
    elseif is_word("START") and is_kw("TRANSACTION", 1) then
      -- START TRANSACTION [modes] (the standard's T241): BEGIN's
      i = i + 2
      return transaction_modes({ kind = "begin" })
    elseif is_word("GET") and is_descriptor(is_word, 1) then
      return later_parsers("dynamic").GET()
    elseif is_word("COPY") or is_word("PIPE") and is_kw("ROW", 1) then
      return later_parsers("dynamic")[t.value:upper()]()
    elseif t.type == "id" and not t.quoted and DYNAMIC[t.value:upper()] then
      return later_parsers("dynamic")[t.value:upper()]()
    elseif t.type == "id" and t.value:upper() == "CALL" and not t.quoted and is_name(1) then
      -- CALL name ([[name =>] expr, ...]) (the standard's <call statement>, T321-04)
      i = i + 1
      local s = { kind = "call", syntax = "CALL", line = t.line, col = t.col }
      s.schema, s.name, s.tok = qualified()
      expect_op("(")
      s.args, s.arg_names = arguments()
      expect_op(")")
      return s
    elseif t.type == "id" and t.value:upper() == "GET" and not t.quoted and is_name(1) then
      -- GET [CURRENT] DIAGNOSTICS target = item, ... | CONDITION n target = item, ... |
      -- target = ALL [STATEMENT | CONDITION [n]] (9075-2 23.1; CURRENT is SQL/PSM's).
      i = i + 1
      if not accept_kw("CURRENT") and is_word("STACKED") and is_word("DIAGNOSTICS", 1) then
        fail_at(t, "UNSUPPORTED", "GET STACKED DIAGNOSTICS is not supported: it needs a handler")
      end
      expect_word("DIAGNOSTICS")
      local s = { kind = "get_diagnostics", items = {}, line = t.line, col = t.col }
      local function number()
        local u = peek()
        local e = parse_expr()
        if e.kind ~= "literal" and e.kind ~= "column" and e.kind ~= "param" then
          fail_at(u, "ERROR", "a condition number is a number or a parameter")
        end
        return e
      end
      if is_word("CONDITION") and not is_op("=", 1) and not is_op(".", 1) then
        i = i + 1
        s.what, s.number = "condition", number()
      end
      local is_item = require("flatql.diagnostics").is_item
      repeat
        local x = {}
        x.qualifier, x.target = qualified()
        expect_op("=")
        local u = peek()
        if accept_kw("ALL") and not s.what and #s.items == 0 then
          x.item = "ALL"
          if accept_word("STATEMENT") then
            s.what = "statement"
          elseif accept_word("CONDITION") then
            s.what = "condition"
            if not is_op(";") and peek().type ~= "eof" then
              s.number = number()
            end
          end
          s.items[1] = x
          return s
        end
        x.item = tostring(u.value):upper()
        if u.type ~= "id" or u.quoted or not is_item(x.item, s.what == "condition") then
          syntax(u)
        end
        i = i + 1
        s.items[#s.items + 1] = x
      until not accept_op(",")
      return s
    elseif
      (is_word("GRANT") or is_word("REVOKE")) and (is_name(1) or peek(1).type == "keyword")
    then
      no_privileges(t, t.value:upper())
    elseif t.type == "id" and t.value:upper() == "TRUNCATE" and not t.quoted then
      -- TRUNCATE [TABLE] [ONLY] t [*], ... [RESTART | CONTINUE IDENTITY] [CASCADE |
      -- RESTRICT] (PostgreSQL gram.y TruncateStmt).
      i = i + 1
      accept_kw("TABLE")
      local s = { kind = "truncate", tables = {} }
      repeat
        local schema, tname, only, _
        if is_word("ONLY") then
          schema, tname, _, _, only = later_parsers("type").only()
        else
          schema, tname = qualified()
        end
        accept_op("*")
        s.tables[#s.tables + 1] = { schema = schema, name = tname, one_table = only }
      until not accept_op(",")
      if accept_word("RESTART") then
        s.restart = true
        if not accept_word("IDENTITY") then
          syntax()
        end
      elseif accept_word("CONTINUE") then
        if not accept_word("IDENTITY") then
          syntax()
        end
      end
      if accept_kw("CASCADE") then
        s.cascade = true
      else
        accept_kw("RESTRICT")
      end
      return s
    elseif t.type == "id" and t.value:upper() == "COMMENT" and not t.quoted and is_kw("ON", 1) then
      -- COMMENT ON object IS 'text' | NULL (PostgreSQL gram.y CommentStmt), of the objects
      -- flatql has.
      i = i + 2
      nonstd("COMMENT ON")
      local s = { kind = "comment" }
      if accept_kw("TABLE") then
        s.objtype = "table"
      elseif accept_kw("VIEW") then
        s.objtype = "view"
      elseif accept_kw("INDEX") then
        s.objtype = "index"
      elseif accept_kw("TRIGGER") then
        s.objtype = "trigger"
      elseif accept_kw("COLUMN") then
        s.objtype = "column"
      elseif accept_word("SERVER") then
        s.objtype = "server"
      elseif accept_word("SEQUENCE") then
        s.objtype = "sequence"
      elseif accept_word("DOMAIN") then
        s.objtype = "domain"
      elseif is_kw("MATERIALIZED") and is_kw("VIEW", 1) then
        i = i + 2
        s.objtype = "materialized view"
      elseif accept_kw("FOREIGN") then
        if accept_kw("TABLE") then
          s.objtype = "foreign table"
        elseif accept_word("DATA") then
          if not accept_word("WRAPPER") then
            syntax()
          end
          s.objtype = "foreign data wrapper"
        else
          syntax()
        end
      else
        syntax()
      end
      if s.objtype == "column" then
        -- [db.]table.column: a relation's name and the column's.
        local a, _, ta = name(true)
        expect_op(".")
        local b = name(true)
        if accept_op(".") then
          s.schema, s.name, s.column = a, b, (name(true))
          if accept_op(".") then
            in_catalog(a, ta)
            s.schema, s.name, s.column = b, s.column, (name(true))
          end
        else
          s.name, s.column = a, b
        end
      elseif s.objtype == "server" or s.objtype == "foreign data wrapper" then
        s.name = name(true)
      else
        s.schema, s.name = qualified()
      end
      if s.objtype == "trigger" then
        expect_kw("ON")
        s.table_schema, s.table = qualified()
      end
      expect_kw("IS")
      local u = peek()
      if u.type == "string" then
        i = i + 1
        s.text = u.value
      elseif not accept_kw("NULL") then
        syntax(u)
      end
      return s
    elseif
      t.type == "id"
      and t.value:upper() == "REFRESH"
      and not t.quoted
      and is_kw("MATERIALIZED", 1)
      and is_kw("VIEW", 2)
    then
      -- REFRESH MATERIALIZED VIEW [CONCURRENTLY] [db.]v [WITH [NO] DATA] (gram.y
      -- RefreshMatViewStmt)
      i = i + 3
      local s = { kind = "refresh_matview", line = t.line, col = t.col }
      s.concurrently = accept_word("CONCURRENTLY") or nil
      s.schema, s.name = qualified()
      if accept_kw("WITH") then
        s.no_data = accept_kw("NO") or nil
        if not accept_word("DATA") then
          syntax()
        end
      end
      return s
    elseif t.type == "id" and t.value:upper() == "MERGE" and not t.quoted and is_kw("INTO", 1) then
      return later_parsers("merge")()
    elseif t.type == "id" and t.value:upper() == "USE" and not t.quoted then
      nonstd("USE")
      i = i + 1
      return { kind = "use", name = (name(true)) }
    elseif t.type == "id" and t.value:upper() == "LOAD" and not t.quoted then
      i = i + 1
      return { kind = "load", name = (name(true)) }
    elseif t.type == "id" and t.value:upper() == "IMPORT" and not t.quoted then
      -- IMPORT FOREIGN SCHEMA remote [LIMIT TO | EXCEPT (t, ...)] FROM SERVER s INTO local
      -- [OPTIONS (...)] (gram.y ImportForeignSchemaStmt).
      i = i + 1
      expect_kw("FOREIGN")
      if not accept_word("SCHEMA") then
        syntax()
      end
      local s = { kind = "import_foreign_schema", remote = (name()) }
      if accept_kw("LIMIT") then
        expect_kw("TO")
        s.list_type = "limit"
      elseif accept_kw("EXCEPT") then
        s.list_type = "except"
      end
      if s.list_type then
        expect_op("(")
        s.tables = {}
        repeat
          s.tables[#s.tables + 1] = (name())
        until not accept_op(",")
        expect_op(")")
      end
      expect_kw("FROM")
      if not accept_word("SERVER") then
        syntax()
      end
      s.server = (name())
      expect_kw("INTO")
      s.into = (name())
      s.options = generic_options()
      return s
    end
    syntax(t)
  end

  -- The statements of the text the state is set to.
  local function parse_statements()
    local statements = {}
    while peek().type ~= "eof" do
      if not accept_op(";") then
        local first, from = peek(), i
        nvar, varnames, flags = 0, {}, {}
        local s = parse_statement()
        if dynamic and s and s.kind == "select" and is_kw("FOR") then
          later_parsers("dynamic").updatability(s) -- (a cursor's: a <cursor specification>)
        end
        local t = peek()
        if t.type ~= "eof" and not is_op(";") then
          syntax(t)
        end
        for k = from, i - 1 do
          local u = toks[k]
          local after = u.value == "->" and toks[k + 1] or nil -- (a name: a reference's, perhaps)
          local label = u.type == "op"
              and not (after and (after.type == "id" or after.type == "keyword"))
              and NONSTANDARD_OPS[u.value]
            or u.type == "keyword" and not u.named and NONSTANDARD_KEYWORDS[u.value]
            or u.type == "id" and not u.accessor and NONSTANDARD_QUOTES[u.quoted]
            or u.type == "variable" and u.value ~= "?" and "parameters other than ?"
          if label then
            nonstd(label)
          end
        end
        s.nonstandard = #flags > 0 and flags or nil
        flags = nil
        s.pos, s.line = first.pos, first.line
        s.sql = sql:sub(first.pos, toks[i - 1].stop)
        s.nparams = nvar
        if nvar > 0 and dynamic then
          require("flatql.parsedynamic").numbered(s --[[@as table]])
        end
        statements[#statements + 1] = s
      end
    end
    return statements
  end

  return function(text, name_in_errors, prepared)
    sql, file, dynamic = text, name_in_errors, prepared
    toks, i = lexer.tokenize(sql, file), 1
    nvar, varnames, flags = 0, {}, nil
    in_trigger, in_portion = false, false
    not_query, built.tables = {}, nil
    for _, kind in ipairs({ "xml", "pattern" }) do
      if built[kind] then
        built[kind].reset()
      end
    end
    local statements = parse_statements()
    sql, toks, varnames, not_query = "", {}, {}, {} -- (a large text is not kept)
    return statements
  end
end

local idle -- a parser that no text is being read by, or nil

---Parse SQL text into statements (empty statements between semicolons are skipped).
---@param sql string
---@param file string? the name used in errors (default "<sql>")
---@param dynamic boolean? a prepared text (dynamic.lua): $n is its nth parameter
---@return table[]
function M.parse(sql, file, dynamic)
  -- Taken while it reads: a text read meanwhile (a routine's body) gets one of its own. One that
  -- raised is not put back.
  local parse = idle or new_parser()
  idle = nil
  local statements = parse(sql, file or "<sql>", dynamic)
  idle = parse
  return statements
end

---Whether a text has a -- comment, which a prepared one may not (9075-2 20.6 GR 6).
---@param sql string that parses
---@return boolean
function M.simple_comment(sql)
  local at = 1
  for _, t in ipairs(lexer.tokenize(sql)) do
    local stop, depth = t.type == "eof" and #sql or t.pos - 1, 0
    while at < stop do -- (between tokens: spaces and comments)
      local two = sql:sub(at, at + 1)
      if two == "--" and depth == 0 then
        return true
      end
      depth = depth + (two == "/*" and 1 or two == "*/" and -1 or 0)
      at = at + ((two == "/*" or two == "*/") and 2 or 1)
    end
    at = (t.stop or #sql) + 1
  end
  return false
end

-- AST dumps --------------------------------------------------------------------------

local function dump_value(v)
  local t = T.typeof(v)
  if t == "null" then
    return "NULL"
  elseif t == "integer" then
    return T.format_integer(v)
  elseif t == "real" then
    return T.format_real(v.n) .. "r"
  elseif t == "decimal" then
    return v.s .. "d"
  elseif t == "text" then
    return "'" .. v:gsub("'", "''") .. "'"
  elseif t == "blob" then
    return "x'" .. T.hex(v.s) .. "'"
  end
  return tostring(v)
end

local function q(schema, name)
  return (schema and (schema .. ".") or "") .. name
end

local dump_expr

local function dump_list(list)
  local out = {}
  for k, e in ipairs(list) do
    out[k] = dump_expr(e)
  end
  return table.concat(out, " ")
end

-- A name of dynamic SQL.
local function dump_name(x)
  return x.name or (x.scope and x.scope .. " " or "") .. dump_expr(x.value)
end

local function dump_cursor(s)
  return s.name or dump_name(s.ext)
end

local function dump_properties(s)
  return (s.sensitive and " sensitive" or s.insensitive and " insensitive" or "")
    .. (s.scroll == true and " scroll" or s.scroll == false and " no-scroll" or "")
    .. (s.hold and " hold" or "")
    .. (s.with_return and " with-return" or "")
end

-- A call's arguments, the named ones with their names.
local function dump_args(e)
  local out = {}
  for n, a in ipairs(e.args) do
    local name = e.arg_names and e.arg_names[n]
    out[n] = (name and (name .. "=>") or "") .. dump_expr(a)
  end
  return table.concat(out, " ")
end

-- A call's clauses (SQL/JSON's), by name: {absent=true fmt={1=true}}.
local function dump_opts(o)
  local keys, out = {}, {}
  for k in pairs(o) do
    keys[#keys + 1] = tostring(k)
  end
  table.sort(keys)
  for n, k in ipairs(keys) do
    local v = o[k]
    if v == nil then
      v = o[tonumber(k)]
    end
    out[n] = k .. "=" .. (type(v) == "table" and dump_opts(v) or tostring(v))
  end
  return "{" .. table.concat(out, " ") .. "}"
end

-- A window as (window [base] (partition ...) (order-by ...) (rows|range|groups start end
-- [exclude])).
local function dump_window(w)
  if w.name then
    return w.name
  end
  local parts = { "(window" }
  if w.base then
    parts[#parts + 1] = w.base
  end
  if w.partition then
    parts[#parts + 1] = "(partition " .. dump_list(w.partition) .. ")"
  end
  for _, o in ipairs(w.order_by or {}) do
    parts[#parts + 1] = "(order-by "
      .. dump_expr(o.expr)
      .. (o.desc == nil and "" or (o.desc and " desc" or " asc"))
      .. (o.nulls and (" nulls-" .. o.nulls) or "")
      .. ")"
  end
  local f = w.frame
  if f then
    local function bound(b)
      return b.expr and ("(" .. b.kind .. " " .. dump_expr(b.expr) .. ")") or b.kind
    end
    parts[#parts + 1] = ("(%s %s %s%s)"):format(
      f.type,
      bound(f.start),
      bound(f.finish),
      f.exclude and (" (exclude " .. f.exclude .. ")") or ""
    )
  end
  if w.match then
    parts[#parts + 1] = require("flatql.parsepattern").dump(w.match, dump_expr)
  end
  return table.concat(parts, " ") .. ")"
end

function dump_expr(e)
  local k = e.kind
  if k == "default" then
    return "default"
  elseif k == "literal" then
    return dump_value(e.value)
  elseif k == "param" then
    return ("(param %s %d)"):format(e.name, e.index)
  elseif k == "routine_param" then
    return ("$%d"):format(e.n)
  elseif k == "descriptor" then
    local out = {}
    for n, c in ipairs(e.columns) do
      out[n] = "(" .. c.name .. (c.type and " " .. c.type or "") .. ")"
    end
    return "(descriptor " .. table.concat(out, " ") .. ")"
  elseif k == "table_arg" then
    local out = { "(table-argument " .. M.dump_inline(e.select) }
    out[2] = e.partition and "(partition " .. dump_list(e.partition) .. ")"
    out[#out + 1] = e.empty
    for _, o in ipairs(e.order or {}) do
      out[#out + 1] = ("(order-by %s%s%s)"):format(
        dump_expr(o.expr),
        o.desc and " desc" or "",
        o.nulls and " nulls-" .. o.nulls or ""
      )
    end
    return table.concat(out, " ") .. ")"
  elseif k == "current_of" then
    return ("(current-of %s)"):format(e.name or dump_name(e.ext))
  elseif k == "column" then
    local parts = {}
    for _, part in ipairs({ e.schema or false, e.table or false, e.name }) do
      if part then
        parts[#parts + 1] = part
      end
    end
    return "(col " .. (e.quoted == '"' and '"' or "") .. table.concat(parts, ".") .. ")"
  elseif k == "unary" then
    return ("(%s %s)"):format(e.op, dump_expr(e.expr))
  elseif k == "binary" then
    return ("(%s %s %s)"):format(e.op, dump_expr(e.left), dump_expr(e.right))
  elseif k == "is" then
    local op = (e.negated and "is-not" or "is") .. (e.distinct_from and "-distinct-from" or "")
    if e.distinct_from then
      op = e.negated and "is-not-distinct-from" or "is-distinct-from"
    end
    return ("(%s %s %s)"):format(op, dump_expr(e.left), dump_expr(e.right))
  elseif k == "isnull" then
    return ("(%s %s)"):format(e.negated and "notnull" or "isnull", dump_expr(e.expr))
  elseif k == "between" then
    return ("(%sbetween%s %s %s %s)"):format(
      e.negated and "not-" or "",
      e.symmetric and "-symmetric" or "",
      dump_expr(e.expr),
      dump_expr(e.low),
      dump_expr(e.high)
    )
  elseif k == "inlist" then
    local rhs
    if e.select then
      rhs = M.dump_inline(e.select)
    elseif e.table then
      rhs = q(e.table.schema, e.table.name)
    else
      rhs = "(" .. dump_list(e.list) .. ")"
    end
    return ("(%sin %s %s)"):format(e.negated and "not-" or "", dump_expr(e.expr), rhs)
  elseif k == "subquery" then
    return (e.array and (e.whole and "table" or e.array == "multiset" and e.array or "array") or "")
      .. M.dump_inline(e.select)
  elseif k == "exists" then
    return "("
      .. (e.unique and "unique " or "exists ")
      .. (e.nulls_not_distinct and "nulls-not-distinct " or "")
      .. M.dump_inline(e.select)
      .. ")"
  elseif k == "quantified" then
    return ("(%s %s %s %s)"):format(
      e.op,
      e.all and "all" or "any",
      dump_expr(e.left),
      M.dump_inline(e.select)
    )
  elseif k == "like" then
    return ("(%s%s %s %s%s)"):format(
      e.negated and "not-" or "",
      e.op:lower(),
      dump_expr(e.expr),
      dump_expr(e.pattern),
      e.escape and (" escape " .. dump_expr(e.escape)) or ""
    )
  elseif k == "collate" then
    return ("(collate %s %s)"):format(dump_expr(e.expr), e.collation)
  elseif k == "array" then
    return "(array" .. (#e.list > 0 and " " or "") .. dump_list(e.list) .. ")"
  elseif k == "element" then
    return ("(element %s %s)"):format(dump_expr(e.expr), dump_expr(e.index))
  elseif k == "period" then
    return require("flatql.period").dump(e, dump_expr)
  elseif k == "field" then
    return ("(field %s %s)"):format(dump_expr(e.expr), e.name)
  elseif k == "assign_field" then
    local sets = {}
    for n, set in ipairs(e.sets) do
      sets[n] = table.concat(set.path, ".") .. " " .. dump_expr(set.expr)
    end
    return ("(assign-field %s)"):format(table.concat(sets, " "))
  elseif k == "assign_element" then
    return ("(assign-element %s %s)"):format(dump_expr(e.index), dump_expr(e.expr))
  elseif k == "call" then
    local of = e.star and e.tok and e.tok.star_of -- count(x.*) (parsepattern.lua)
    local args = e.star and (of and of.value .. ".*" or "*") or dump_args(e)
    local order = ""
    for _, o in ipairs(e.order_by or {}) do
      order = order .. " (order-by " .. dump_expr(o.expr) .. (o.desc and " desc" or "") .. ")"
    end
    if e.offset then
      order = order .. " (offset " .. dump_expr(e.offset) .. ")"
    end
    if e.filter then
      order = order .. " (filter " .. dump_expr(e.filter) .. ")"
    end
    if e.tok and e.tok.semantics then
      order = order .. " (" .. e.tok.semantics .. ")"
    end
    if e.over then
      order = order .. " (over " .. dump_window(e.over) .. ")"
    end
    for _, x in ipairs(e.types or { e.type and e }) do -- (NEW, TREAT, IS OF: parsetype.lua)
      order = order .. (x.only and " only " or " ") .. x.type
    end
    local name = q(e.schema, e.std and (e.name .. "-std") or e.name)
    if e.std == "measure" then
      name = "measure " .. e.name
    end
    return ("(%s%s%s%s)"):format(
      name .. (e.opts and dump_opts(e.opts) or ""),
      e.distinct and " distinct" or "",
      args ~= "" and (" " .. args) or "",
      order
    )
  elseif k == "vector" then
    return ("(row %s)"):format(dump_list(e.list))
  elseif k == "case" then
    local parts = { "(case" }
    if e.base then
      parts[#parts + 1] = dump_expr(e.base)
    end
    for _, w in ipairs(e.whens) do
      parts[#parts + 1] = ("(when %s %s)"):format(dump_expr(w.when), dump_expr(w["then"]))
    end
    if e["else"] then
      parts[#parts + 1] = "(else " .. dump_expr(e["else"]) .. ")"
    end
    return table.concat(parts, " ") .. ")"
  elseif k == "cast" then
    local fmt = e.format and (" format '%s'"):format((e.format:gsub("'", "''")))
    return ("(cast %s %s%s)"):format(dump_expr(e.expr), e.type, fmt or "")
  end
  error("unknown expression " .. tostring(k))
end
M.dump_expr = dump_expr

---A statement's dump on one line (a subquery inside an expression or FROM).
---@param s table
---@return string
function M.dump_inline(s)
  return (M.dump(s):gsub("\n%s*", " "))
end

-- The FROM clause of a SELECT or an UPDATE.
local function dump_from(s, add)
  for _, f in ipairs(s.from or {}) do
    local parts = { f.join and ("(join " .. (f.join == "," and "comma" or f.join)) or "(from" }
    if f.natural then
      parts[#parts + 1] = "natural"
    end
    if f.lateral then
      parts[#parts + 1] = "lateral"
    end
    if f.one_table then
      parts[#parts + 1] = "only"
    end
    if f.delta then
      parts[#parts + 1] = ("(%s-table %s)"):format(f.delta.delta, M.dump_inline(f.delta))
    else
      parts[#parts + 1] = f.select and M.dump_inline(f.select) or q(f.schema, f.name)
    end
    for _, a in ipairs(f.args or {}) do
      if a.kind == "table_arg" then
        local together = f.args.copartition and " (copartition" or ""
        for _, group in ipairs(f.args.copartition or {}) do
          for n, r in ipairs(group) do
            together = together .. (n == 1 and " (" or " ") .. q(r.schema, r.name)
          end
          together = together .. ")"
        end
        parts[#parts + 1] = "(args " .. dump_args(f) .. together .. (together ~= "" and "))" or ")")
        break
      end
    end
    if f.match then
      parts[#parts + 1] = require("flatql.parsepattern").dump(f.match, dump_expr)
    end
    if f.ordinality then
      parts[#parts + 1] = "with-ordinality"
    end
    if f.alias then
      parts[#parts + 1] = "as " .. f.alias
    end
    if f.columns then
      parts[#parts + 1] = "(columns " .. table.concat(f.columns, " ") .. ")"
    end
    if f.partition then
      local names = {}
      for k, e in ipairs(f.partition) do
        names[k] = dump_expr(e)
      end
      parts[#parts + 1] = "(partition-by " .. table.concat(names, " ") .. ")"
    end
    if f.on then
      parts[#parts + 1] = "(on " .. dump_expr(f.on) .. ")"
    end
    if f.using then
      parts[#parts + 1] = "(using " .. table.concat(f.using, " ") .. ")"
    end
    add("%s)", table.concat(parts, " "))
  end
end

-- ORDER BY, LIMIT and OFFSET of a SELECT, an UPDATE or a DELETE.
local function dump_order_limit(s, add)
  for _, o in ipairs(s.order_by or {}) do
    add(
      "(order-by %s%s%s)",
      dump_expr(o.expr),
      o.desc == nil and "" or (o.desc and " desc" or " asc"),
      o.nulls and (" nulls-" .. o.nulls) or ""
    )
  end
  if s.limit then
    add("(limit %s)", dump_expr(s.limit))
  end
  if s.limit_percent then
    add("(limit-percent %s)", dump_expr(s.limit_percent))
  end
  if s.offset then
    add("(offset %s)", dump_expr(s.offset))
  end
  if s.with_ties then
    add("(with-ties)")
  end
end

-- (e).* [AS (name, ...)] in a dump.
local function dump_all(c)
  local names = c.names and " as (" .. table.concat(c.names, " ") .. ")" or ""
  return "(* " .. dump_expr(c.all) .. ")" .. names
end

-- RETURNING of an INSERT, an UPDATE or a DELETE.
local function dump_returning(s, add)
  for _, c in ipairs(s.returning or {}) do
    if c.star then
      add(c.table and ("(returning (* " .. c.table .. "))") or "(returning (*))")
    elseif c.all == c.expr then
      add("(returning %s)", dump_all(c))
    else
      add("(returning %s%s)", dump_expr(c.expr), c.alias and (" as " .. c.alias) or "")
    end
  end
end

-- SQL/MED's statements in a dump: (create-server s (fdw w) (options (k v) ...)) ...
local function med_options(list)
  if not list then
    return ""
  end
  local out = {}
  for n, o in ipairs(list) do
    out[n] = "("
      .. (o.op and (o.op .. " ") or "")
      .. o.name
      .. (o.value and (" " .. dump_value(o.value)) or "")
      .. ")"
  end
  return " (options " .. table.concat(out, " ") .. ")"
end
local function med_fn(word, v)
  if v == nil then
    return ""
  end
  return " (" .. word .. " " .. (v or "none") .. ")"
end
local function med_head(word, s, flag)
  return "(" .. word .. (s[flag] and (" " .. flag:gsub("_", "-")) or "")
end
local MED_DUMP = {
  create_fdw = function(s)
    return "(create-fdw "
      .. s.name
      .. med_fn("handler", s.handler)
      .. med_fn("validator", s.validator)
      .. med_options(s.options)
  end,
  alter_fdw = function(s)
    return "(alter-fdw "
      .. s.name
      .. med_fn("handler", s.handler)
      .. med_fn("validator", s.validator)
      .. med_options(s.options)
      .. (s.rename and (" (rename " .. s.rename .. ")") or "")
  end,
  create_server = function(s)
    return med_head("create-server", s, "if_not_exists")
      .. " "
      .. s.name
      .. (s.type and (" (type " .. dump_value(s.type) .. ")") or "")
      .. (s.version and (" (version " .. dump_value(s.version) .. ")") or "")
      .. " (fdw "
      .. s.fdw
      .. ")"
      .. med_options(s.options)
  end,
  alter_server = function(s)
    local v = s.version == false and " (version null)"
      or s.version and (" (version " .. dump_value(s.version) .. ")")
      or ""
    return "(alter-server "
      .. s.name
      .. v
      .. med_options(s.options)
      .. (s.rename and (" (rename " .. s.rename .. ")") or "")
  end,
  create_user_mapping = function(s)
    return med_head("create-user-mapping", s, "if_not_exists")
      .. " "
      .. s.user
      .. " "
      .. s.server
      .. med_options(s.options)
  end,
  alter_user_mapping = function(s)
    return "(alter-user-mapping " .. s.user .. " " .. s.server .. med_options(s.options)
  end,
  drop_foreign_table = function(s)
    local names = {}
    for n, t in ipairs(s.tables) do
      names[n] = (t.schema and (t.schema .. ".") or "") .. t.name
    end
    return med_head("drop-foreign-table", s, "if_exists")
      .. " "
      .. table.concat(names, " ")
      .. (s.cascade and " cascade" or "")
  end,
  import_foreign_schema = function(s)
    return "(import-foreign-schema "
      .. s.remote
      .. (s.list_type and (" (" .. s.list_type .. " " .. table.concat(s.tables, " ") .. ")") or "")
      .. " (server "
      .. s.server
      .. ") (into "
      .. s.into
      .. ")"
      .. med_options(s.options)
  end,
  drop_user_mapping = function(s)
    return med_head("drop-user-mapping", s, "if_exists") .. " " .. s.user .. " " .. s.server
  end,
}
-- A sequence's options in a fixed order (false: NO ..., NONE).
local SEQ_OPTIONS = {
  "sequence_name",
  "generated",
  "as",
  "increment",
  "minvalue",
  "maxvalue",
  "start",
  "restart",
  "cache",
  "cycle",
  "owned",
}
local function seq_options(o)
  local out = {}
  for _, k in ipairs(SEQ_OPTIONS) do
    local v = o and o[k]
    if v ~= nil then
      if type(v) == "table" then
        v = table.concat(v, ".")
      elseif v == false then
        v = k == "owned" and "none" or "no"
      end
      out[#out + 1] = " (" .. k .. " " .. tostring(v) .. ")"
    end
  end
  return table.concat(out)
end
MED_DUMP.create_sequence = function(s)
  return med_head("create-sequence", s, "if_not_exists")
    .. (s.temp and " temp" or "")
    .. " "
    .. q(s.schema, s.name)
    .. seq_options(s.options)
end
MED_DUMP.alter_sequence = function(s)
  return med_head("alter-sequence", s, "if_exists")
    .. " "
    .. q(s.schema, s.name)
    .. seq_options(s.options)
    .. (s.rename and (" (rename " .. s.rename .. ")") or "")
end
MED_DUMP.drop_sequence = function(s)
  local names = {}
  for n, t in ipairs(s.names) do
    names[n] = q(t.schema, t.name)
  end
  return med_head("drop-sequence", s, "if_exists")
    .. " "
    .. table.concat(names, " ")
    .. (s.cascade and " cascade" or "")
end
local function domain_constraint(c)
  if c.kind == "n" then
    return " (not-null" .. (c.name and (" " .. c.name) or "") .. ")"
  end
  return " (check"
    .. (c.name and (" " .. c.name) or "")
    .. (c.not_valid and " not-valid" or "")
    .. " "
    .. dump_expr(c.expr)
    .. " ["
    .. c.sql
    .. "])"
end
MED_DUMP.create_domain = function(s)
  local out = { "(create-domain " .. q(s.schema, s.name) .. " type=" .. s.type }
  if s.collate then
    out[#out + 1] = " (collate " .. s.collate .. ")"
  end
  if s.default then
    out[#out + 1] = " (default " .. dump_expr(s.default) .. " [" .. s.default_sql .. "])"
  end
  for _, c in ipairs(s.constraints) do
    out[#out + 1] = domain_constraint(c)
  end
  return table.concat(out)
end
local function dump_attribute(a)
  local default = a.default and " (default " .. dump_expr(a.default) .. ")" or ""
  local coll = a.collate and " (collate " .. a.collate .. ")" or ""
  return " (attribute " .. a.name .. " " .. a.type .. default .. coll .. ")"
end
local function dump_method(m)
  local out = { " (" .. (m.overriding and "overriding " or "") .. m.method_kind .. " " .. m.name }
  for _, x in ipairs(m.params) do
    out[#out + 1] = " (" .. x.name .. " " .. x.type .. ")"
  end
  out[#out + 1] = " returns=" .. m.returns
  out[#out + 1] = m.specific and " specific=" .. q(m.specific_schema, m.specific) or nil
  out[#out + 1] = m.result and " self-as-result" or nil
  out[#out + 1] = m.deterministic and " deterministic" or nil
  out[#out + 1] = m.null_call == false and " strict" or nil
  out[#out + 1] = (m.data_access and " " .. m.data_access or "") .. ")"
  return table.concat(out)
end
MED_DUMP.alter_type = function(s)
  local out = { "(alter-type " .. q(s.schema, s.name) }
  for _, a in ipairs(s.actions) do
    out[#out + 1] = " (" .. a.action:gsub("_", "-")
    out[#out + 1] = a.if_exists and " if-exists" or nil
    out[#out + 1] = a.specific_method and " specific" or a.method_kind and " " .. a.method_kind
    out[#out + 1] = a.name and " " .. a.name or nil
    out[#out + 1] = a.types and " (" .. table.concat(a.types, ", ") .. ")" or nil
    out[#out + 1] = a.new and " to=" .. a.new or nil
    out[#out + 1] = a.attribute and dump_attribute(a.attribute) or nil
    out[#out + 1] = a.method and dump_method(a.method) or nil
    out[#out + 1] = (a.cascade and " cascade" or "") .. ")"
  end
  return table.concat(out)
end
MED_DUMP.create_type = function(s)
  if s.attributes then
    local out = { "(create-type " .. q(s.schema, s.name) }
    if s.under then
      out[#out + 1] = " under=" .. q(s.under.schema, s.under.name)
    end
    for _, a in ipairs(s.attributes) do
      out[#out + 1] = dump_attribute(a)
    end
    for _, k in ipairs({ "final", "instantiable" }) do
      out[#out + 1] = s[k] ~= nil and " " .. (s[k] and "" or "not-") .. k or nil
    end
    for _, m in ipairs(s.methods or {}) do
      out[#out + 1] = dump_method(m)
    end
    return table.concat(out)
  end
  return "(create-type "
    .. q(s.schema, s.name)
    .. " source="
    .. s.type
    .. (s.final and " final" or "")
    .. (s.to_distinct and " to-distinct=" .. s.to_distinct or "")
    .. (s.to_source and " to-source=" .. s.to_source or "")
end
MED_DUMP.alter_domain = function(s)
  local head = "(alter-domain " .. q(s.schema, s.name) .. " " .. s.action
  if s.default then
    head = head .. " " .. dump_expr(s.default) .. " [" .. s.default_sql .. "]"
  end
  if s.action == "add_constraint" then
    return head .. domain_constraint(s.constraint)
  end
  return head
    .. (s.if_exists and " if-exists" or "")
    .. (s.constraint and (" " .. s.constraint) or "")
    .. (s.new and (" " .. s.new) or "")
    .. (s.cascade and " cascade" or "")
end
local function with_options(with)
  local o = {}
  for n, w in ipairs(with) do
    o[n] = w.key .. "=" .. tostring(w.value)
  end
  return #o > 0 and (" (with " .. table.concat(o, " ") .. ")") or ""
end
MED_DUMP.create_matview = function(s)
  return med_head("create-matview", s, "if_not_exists")
    .. " "
    .. q(s.schema, s.name)
    .. (s.columns and (" (columns " .. table.concat(s.columns, " ") .. ")") or "")
    .. (s.using and (" (using " .. s.using .. ")") or "")
    .. with_options(s.with)
    .. (s.no_data and " no-data" or "")
    .. " ["
    .. s.select_sql
    .. "]"
end
MED_DUMP.refresh_matview = function(s)
  return "(refresh-matview"
    .. (s.concurrently and " concurrently" or "")
    .. " "
    .. q(s.schema, s.name)
    .. (s.no_data and " no-data" or "")
end
MED_DUMP.drop_matview = function(s)
  local names = {}
  for n, t in ipairs(s.names) do
    names[n] = q(t.schema, t.name)
  end
  return med_head("drop-matview", s, "if_exists")
    .. " "
    .. table.concat(names, " ")
    .. (s.cascade and " cascade" or "")
end
MED_DUMP.drop_domain = function(s)
  local names = {}
  for n, t in ipairs(s.names) do
    names[n] = q(t.schema, t.name)
  end
  return med_head((s.kind:gsub("_", "-")), s, "if_exists")
    .. " "
    .. table.concat(names, " ")
    .. (s.cascade and " cascade" or "")
end
MED_DUMP.drop_type = MED_DUMP.drop_domain
MED_DUMP.drop_collation = MED_DUMP.drop_domain
MED_DUMP.drop_xmlschema = MED_DUMP.drop_domain
MED_DUMP.create_cast = function(s)
  local f = s.routine
  return ("(create-cast %s as %s with%s %s%s%s%s"):format(
    s.source,
    s.target,
    f.specific and " specific" or "",
    q(f.schema, f.name),
    f.types and " (" .. table.concat(f.types, ", ") .. ")" or "",
    f.of and " for " .. f.of.type or "",
    s.assignment and " assignment" or ""
  )
end
MED_DUMP.create_ordering = function(s)
  local f = s.routine or {}
  return ("(create-ordering %s %s %s%s%s%s%s"):format(
    s.type,
    s.equals and "equals" or "full",
    s.by:lower(),
    s.specific and " specific=" .. q(s.specific_schema, s.specific) or "",
    f.name and (" with%s %s"):format(f.specific and " specific" or "", q(f.schema, f.name)) or "",
    f.types and " (" .. table.concat(f.types, ", ") .. ")" or "",
    f.of and " for " .. f.of.type or ""
  )
end
MED_DUMP.create_transform = function(s)
  local out = {}
  local function add(e)
    local f = e.routine
    out[#out + 1] = " " .. e.way:gsub("_", "-")
    if f then
      out[#out + 1] = (" with%s %s"):format(f.specific and " specific" or "", q(f.schema, f.name))
      out[#out + 1] = f.types and " (" .. table.concat(f.types, ", ") .. ")" or ""
      out[#out + 1] = f.of and " for " .. f.of.type or ""
    end
  end
  for _, g in ipairs(s.groups) do
    out[#out + 1] = " (" .. g.name
    for _, e in ipairs(g.elements or {}) do
      add(e)
    end
    for _, a in ipairs(g.actions or {}) do
      out[#out + 1] = a.add and " (add" or " (drop"
      for _, e in ipairs(a.elements) do
        add(e)
      end
      out[#out + 1] = (a.cascade and " cascade" or "") .. ")"
    end
    out[#out + 1] = ")"
  end
  return "(" .. s.kind:gsub("_", "-") .. " " .. s.type .. table.concat(out)
end
MED_DUMP.alter_transform = MED_DUMP.create_transform
MED_DUMP.drop_transform = function(s)
  return ("(drop-transform %s %s%s"):format(
    s.group or "all",
    s.type,
    s.cascade and " cascade" or ""
  )
end
MED_DUMP.drop_ordering = function(s)
  return "(drop-ordering " .. s.type .. (s.cascade and " cascade" or "")
end
MED_DUMP.drop_cast = function(s)
  return med_head("drop-cast", s, "if_exists")
    .. (" %s as %s%s"):format(s.source, s.target, s.cascade and " cascade" or "")
end
MED_DUMP.create_xmlschema = function(s)
  return med_head("create-xmlschema", s, "if_not_exists")
    .. (" %s%s %q"):format(
      q(s.schema, s.name),
      s.location and (" location=%q"):format(s.location) or "",
      s.text
    )
end
MED_DUMP.create_charset = function(s)
  local coll = s.collate and " collate=" .. s.collate or ""
  return ("(create-charset %s from=%s%s"):format(q(s.schema, s.name), s.source, coll)
end
MED_DUMP.drop_charset = function(s)
  return med_head("drop-charset", s, "if_exists") .. " " .. q(s.schema, s.name)
end
MED_DUMP.create_translation = function(s)
  local f = s.routine or {}
  local from = f.name and (f.specific and "specific " or "function ") .. q(f.schema, f.name)
  if f.types then
    from = from .. "(" .. table.concat(f.types, ", ") .. ")"
  end
  return ("(create-translation %s for=%s to=%s from=%s"):format(
    q(s.schema, s.name),
    s.source,
    s.target,
    from or s.from
  )
end
MED_DUMP.drop_translation = function(s)
  return med_head("drop-translation", s, "if_exists") .. " " .. q(s.schema, s.name)
end
MED_DUMP.create_collation = function(s)
  local pad = s.pad ~= nil and (s.pad and " pad-space" or " no-pad") or ""
  return med_head("create-collation", s, "if_not_exists")
    .. (" %s%s from=%s%s"):format(
      q(s.schema, s.name),
      s.charset and " for=" .. s.charset or "",
      s.source,
      pad
    )
end
MED_DUMP.create_assertion = function(s)
  return ("(create-assertion %s %s [%s]%s"):format(
    q(s.schema, s.name),
    dump_expr(s.expr),
    s.check,
    s.deferred and " deferred" or s.deferrable and " deferrable" or ""
  )
end
MED_DUMP.drop_assertion = function(s)
  return "(drop-assertion " .. q(s.schema, s.name) .. (s.cascade and " cascade" or "")
end
for _, k in ipairs({ "drop_fdw", "drop_server" }) do
  MED_DUMP[k] = function(s)
    return med_head(k:gsub("_", "-"), s, "if_exists")
      .. " "
      .. table.concat(s.names, " ")
      .. (s.cascade and " cascade" or "")
  end
end

---A statement as an S-expression, one clause per line (the parser's golden files).
---@param s table
---@return string
function M.dump(s)
  if s.kind == "explain" then
    return "(explain-query-plan\n  " .. M.dump(s.stmt):gsub("\n", "\n  ") .. ")"
  end
  local lines = {}
  local function add(fmt, ...)
    lines[#lines + 1] = "  " .. fmt:format(...)
  end
  local k = s.kind
  if k == "select" then
    lines[1] = "(select" .. (s.distinct and " distinct" or "")
    for _, row in ipairs(s.values or {}) do
      add("(values %s)", dump_list(row))
    end
    for _, c in ipairs(s.columns or {}) do
      if c.star then
        local names = c.names and " as (" .. table.concat(c.names, " ") .. ")" or ""
        add(c.table and ("(* " .. q(c.schema, c.table) .. ")" .. names) or "(*)")
      elseif c.all == c.expr then
        add("(column %s)", dump_all(c))
      else
        add("(column %s%s)", dump_expr(c.expr), c.alias and (" as " .. c.alias) or "")
      end
    end
    dump_from(s, add)
    if s.where then
      add("(where %s)", dump_expr(s.where))
    end
    if s.group_by then
      add("(group-by %s)", dump_list(s.group_by))
    end
    if s.grouping_sets then
      local sets = {}
      for n, set in ipairs(s.grouping_sets) do
        sets[n] = "(" .. table.concat(set, " ") .. ")"
      end
      add("(grouping-sets %s)", table.concat(sets, " "))
    end
    if s.having then
      add("(having %s)", dump_expr(s.having))
    end
    for _, w in ipairs(s.windows or {}) do
      add("(window-def %s %s)", w.name, dump_window(w.spec))
    end
    for _, c in ipairs(s.compound or {}) do
      add("(%s %s)", (c.op:gsub(" ", "-")), M.dump_inline(c.select))
    end
    dump_order_limit(s, add)
  elseif k == "insert" then
    lines[1] = "(insert "
      .. (s.alg and ("or-" .. s.alg .. " ") or "")
      .. q(s.schema, s.table)
      .. (s.alias and (" as " .. s.alias) or "")
    if s.columns then
      add("(columns %s)", table.concat(s.columns, " "))
    end
    if s.overriding then
      add("(overriding %s)", s.overriding)
    end
    for _, row in ipairs(s.rows or {}) do
      add("(values %s)", dump_list(row))
    end
    if s.default_values then
      add("(default-values)")
    end
    if s.select then
      for line in M.dump(s.select):gmatch("[^\n]+") do
        lines[#lines + 1] = "  " .. line
      end
    end
    for _, c in ipairs(s.upsert or {}) do
      local parts = { "(on-conflict" }
      if c.target then
        local ts = {}
        for n, t in ipairs(c.target) do
          ts[n] = dump_expr(t.expr) .. (t.desc and " desc" or "")
        end
        parts[#parts + 1] = "(" .. table.concat(ts, " ") .. ")"
      end
      if c.target_where then
        parts[#parts + 1] = "(where " .. dump_expr(c.target_where) .. ")"
      end
      if c.set then
        local sets = {}
        for n, a in ipairs(c.set) do
          sets[n] = ("(set %s %s)"):format(a.column, dump_expr(a.expr))
        end
        parts[#parts + 1] = "(do-update "
          .. table.concat(sets, " ")
          .. (c.where and (" (where " .. dump_expr(c.where) .. ")") or "")
          .. ")"
      else
        parts[#parts + 1] = "(do-nothing)"
      end
      add("%s)", table.concat(parts, " "))
    end
    dump_returning(s, add)
  elseif k == "update" then
    lines[1] = "(update "
      .. (s.alg and ("or-" .. s.alg .. " ") or "")
      .. (s.one_table and "only " or "")
      .. q(s.schema, s.table)
      .. (s.alias and (" as " .. s.alias) or "")
    for _, a in ipairs(s.set) do
      add("(set %s %s)", a.column, dump_expr(a.expr))
    end
    dump_from(s, add)
    if s.where then
      add("(where %s)", dump_expr(s.where))
    end
    dump_returning(s, add)
    dump_order_limit(s, add)
  elseif k == "comment" then
    lines[1] = ("(comment %s %s%s%s %s"):format(
      (s.objtype:gsub(" ", "-")),
      q(s.schema, s.name),
      s.column and ("." .. s.column) or "",
      s.table and (" on " .. q(s.table_schema, s.table)) or "",
      s.text and ("%q"):format(s.text) or "null"
    )
  elseif k == "truncate" then
    local names = {}
    for n, t in ipairs(s.tables) do
      names[n] = q(t.schema, t.name)
    end
    lines[1] = "(truncate "
      .. table.concat(names, " ")
      .. (s.restart and " restart-identity" or "")
      .. (s.cascade and " cascade" or "")
  elseif k == "merge" then
    lines[1] = "(merge " .. q(s.schema, s.table) .. (s.alias and (" as " .. s.alias) or "")
    local src = s.source
    local using = { "(using" }
    using[#using + 1] = src.select and M.dump_inline(src.select)
      or (q(src.schema, src.name) .. (src.args and (" (args " .. dump_list(src.args) .. ")") or ""))
    if src.alias then
      using[#using + 1] = "as " .. src.alias
    end
    if src.columns then
      using[#using + 1] = "(columns " .. table.concat(src.columns, " ") .. ")"
    end
    add("%s)", table.concat(using, " "))
    add("(on %s)", dump_expr(s.on))
    local MATCH = { matched = "matched", source = "not-matched-by-source", target = "not-matched" }
    for _, c in ipairs(s.clauses) do
      local parts = { "(when " .. MATCH[c.match] }
      if c.cond then
        parts[#parts + 1] = "(and " .. dump_expr(c.cond) .. ")"
      end
      if c.action == "update" then
        local sets = {}
        for n, a in ipairs(c.set) do
          sets[n] = ("(set %s %s)"):format(a.column, dump_expr(a.expr))
        end
        parts[#parts + 1] = "(update " .. table.concat(sets, " ") .. ")"
      elseif c.action == "insert" then
        parts[#parts + 1] = "(insert"
          .. (c.columns and (" (columns " .. table.concat(c.columns, " ") .. ")") or "")
          .. (c.default_values and " default-values" or (" (values " .. dump_list(c.values) .. ")"))
          .. ")"
      else
        parts[#parts + 1] = "(" .. (c.action == "nothing" and "do-nothing" or c.action) .. ")"
      end
      add("%s)", table.concat(parts, " "))
    end
    dump_returning(s, add)
  elseif k == "delete" then
    lines[1] = "(delete "
      .. (s.one_table and "only " or "")
      .. q(s.schema, s.table)
      .. (s.alias and (" as " .. s.alias) or "")
    if s.where then
      add("(where %s)", dump_expr(s.where))
    end
    dump_returning(s, add)
    dump_order_limit(s, add)
  elseif k == "create_table" then
    lines[1] = ("(create-table%s%s%s %s%s%s"):format(
      s.foreign and " foreign" or "",
      s.temp and " temp" or "",
      s.if_not_exists and " if-not-exists" or "",
      q(s.schema, s.name),
      s.without_rowid and " without-rowid" or "",
      s.no_data and " no-data" or ""
    )
    if s.of then
      local under = s.of.under
      add("(of %s%s)", s.of.type, under and " under " .. q(under.schema, under.name) or "")
    end
    for _, c in ipairs(s.columns) do
      local f = { c.name }
      if c.type then
        f[#f + 1] = "type=" .. c.type
      end
      if c.pk then
        f[#f + 1] = "pk" .. (c.pk.order and ("-" .. c.pk.order:lower()) or "")
      end
      if c.autoincrement then
        f[#f + 1] = "autoincrement"
      end
      if c.identity then
        f[#f + 1] = "identity=" .. c.identity.when:gsub(" ", "-") .. seq_options(c.identity.options)
      end
      if c.notnull then
        f[#f + 1] = "not-null"
      end
      if c.unique then
        f[#f + 1] = "unique"
      end
      if c.collate then
        f[#f + 1] = "collate=" .. c.collate
      end
      if c.default then
        f[#f + 1] = "default=" .. dump_expr(c.default) .. " [" .. c.default_sql .. "]"
      end
      if c.fdw_options then
        f[#f + 1] = med_options(c.fdw_options):sub(2)
      end
      add("(column %s)", table.concat(f, " "))
    end
    local function keys(cols)
      local out = {}
      for n, c in ipairs(cols) do
        out[n] = c.name
          .. (c.desc and " desc" or "")
          .. (c.collate and (" collate " .. c.collate) or "")
      end
      return table.concat(out, ", ")
    end
    if s.primary_key then
      add("(primary-key %s)", keys(s.primary_key.columns))
    end
    for _, u in ipairs(s.unique) do
      add("(unique %s%s)", u.nulls_not_distinct and "nulls-not-distinct " or "", keys(u.columns))
    end
    for _, c in ipairs(s.checks) do
      add(
        "(check%s %s [%s]%s)",
        c.name and (" " .. c.name) or "",
        dump_expr(c.expr),
        c.sql,
        c.enforced == false and " not-enforced" or ""
      )
    end
    if s.using then
      add("(using %s)", s.using)
    end
    for _, w in ipairs(s.with) do
      add("(with %s %s)", w.key, w.value)
    end
    if s.server then
      add("(server %s)%s", s.server, med_options(s.options))
    end
  elseif k == "drop_table" then
    lines[1] = "(drop-table"
      .. (s.if_exists and " if-exists" or "")
      .. (s.cascade and " cascade" or "")
      .. " "
      .. q(s.schema, s.name)
  elseif k == "create_view" then
    lines[1] = ("(create-view%s%s %s%s %s"):format(
      s.temp and " temp" or "",
      s.if_not_exists and " if-not-exists" or "",
      q(s.schema, s.name),
      s.of and require("flatql.typedview").header(s)
        or s.columns and (" (" .. table.concat(s.columns, ", ") .. ")")
        or "",
      M.dump_inline(s.select)
        .. (s.check_option and (" with-" .. s.check_option .. "-check-option") or "")
    )
  elseif k == "alter_table" then
    local detail = s.new and (" " .. (s.column and (s.column .. " to ") or "") .. s.new)
      or s.column and (" " .. s.column)
      or s.name and (" " .. s.name)
      or s.def and (" " .. s.def.name)
      or s.check and (" (" .. s.check.sql .. ")")
      or ""
    local key, fk = s.key, s.foreign_key
    if key then
      local cols = {}
      for n, c in ipairs(key.columns) do
        cols[n] = c.name .. (c.desc and " desc" or "")
      end
      detail = (key.name and (" " .. key.name) or "")
        .. (key.origin == "pk" and " primary-key" or " unique")
        .. (key.nulls_not_distinct and " nulls-not-distinct (" or " (")
        .. table.concat(cols, " ")
        .. ")"
        .. (key.deferrable and (" deferrable-" .. key.deferrable) or "")
    elseif fk then
      detail = (fk.name and (" " .. fk.name) or "")
        .. (" (%s) references %s"):format(table.concat(fk.columns, " "), fk.table)
        .. (fk.enforced == false and " not-enforced" or "")
    elseif s.action == "alter_constraint" then
      detail = (" %s %s"):format(s.name, s.enforced and "enforced" or "not-enforced")
    end
    detail = detail .. (s.cascade and s.action == "drop_constraint" and " cascade" or "")
    lines[1] = ("(alter-table%s%s %s %s%s%s"):format(
      s.foreign and " foreign" or s.matview and " matview" or "",
      s.if_exists and " if-exists" or "",
      q(s.schema, s.table),
      s.action,
      detail,
      med_options(s.options)
    )
    if s.default then
      add("(default %s)", dump_expr(s.default))
    end
    if s.type then
      add("(type %s%s)", s.type, s.collate and (" collate " .. s.collate) or "")
    end
    if s.using then
      add("(using %s)", dump_expr(s.using))
    end
    if s.identity then
      add(
        "(identity%s%s)",
        s.identity.when and (" " .. s.identity.when) or "",
        seq_options(s.identity.options)
      )
    end
  elseif k == "create_index" then
    lines[1] = ("(create-index%s%s %s on %s%s"):format(
      s.unique and " unique" or "",
      s.if_not_exists and " if-not-exists" or "",
      q(s.schema, s.name),
      s.table,
      s.using and (" using " .. s.using) or ""
    )
    for _, t in ipairs(s.terms) do
      add(
        "(term %s%s%s)",
        dump_expr(t.expr),
        t.collate and (" collate " .. t.collate) or "",
        t.desc and " desc" or ""
      )
    end
    if s.nulls_not_distinct then
      add("(nulls-not-distinct)")
    end
    if s.where then
      add("(where %s)", dump_expr(s.where))
    end
  elseif k == "drop_index" then
    lines[1] = "(drop-index" .. (s.if_exists and " if-exists" or "") .. " " .. q(s.schema, s.name)
  elseif k == "reindex" or k == "analyze" then
    lines[1] = "(" .. k .. (s.name and (" " .. q(s.schema, s.name)) or "")
  elseif k == "vacuum" then
    lines[1] = "(vacuum" .. (s.name and (" " .. q(s.schema, s.name)) or "")
    if s.into then
      add("(into %s)", dump_expr(s.into))
    end
  elseif k == "drop_view" then
    lines[1] = "(drop-view"
      .. (s.if_exists and " if-exists" or "")
      .. (s.cascade and " cascade" or "")
      .. " "
      .. q(s.schema, s.name)
  elseif k == "use" then
    lines[1] = "(use " .. s.name
  elseif k == "set_session" then
    local value = s.value and dump_expr(s.value)
      or s.document ~= nil and (s.document and "document" or "content")
      or s.what == "collation" and "none"
      or "local"
    lines[1] = "(set-" .. s.what:gsub(" ", "-") .. " " .. (s.type and s.type .. " " or "") .. value
  elseif k == "load" then
    lines[1] = "(load " .. s.name
  elseif k == "create_extension" then
    lines[1] = "(create-extension"
      .. (s.if_not_exists and " if-not-exists" or "")
      .. " "
      .. s.name
      .. (s.version and (" version " .. s.version) or "")
      .. (s.cascade and " cascade" or "")
  elseif k == "alter_extension" then
    lines[1] = "(alter-extension "
      .. q(s.schema, s.name)
      .. " update"
      .. (s.version and (" to " .. s.version) or "")
  elseif k == "drop_extension" then
    lines[1] = "(drop-extension" .. (s.if_exists and " if-exists" or "") .. " " .. s.name
  elseif MED_DUMP[k] then
    lines[1] = MED_DUMP[k](s)
  elseif k == "begin" then
    lines[1] = "(begin"
      .. (s.mode and (" " .. s.mode) or "")
      .. (s.isolation and (" " .. s.isolation) or "")
      .. (s.read_only ~= nil and (s.read_only and " read-only" or " read-write") or "")
      .. (s.diagnostics_size and (" diagnostics-size " .. s.diagnostics_size) or "")
  elseif k == "commit" or k == "rollback" then
    lines[1] = "(" .. k .. (s.chain and " and-chain" or "")
  elseif k == "savepoint" or k == "release" or k == "rollback_to" then
    lines[1] = ("(%s %s"):format(k:gsub("_", "-"), s.name)
  elseif k == "set_constraints" then
    local names = {}
    for n, c in ipairs(s.names or {}) do
      names[n] = (c.schema and (c.schema .. ".") or "") .. c.name
    end
    lines[1] = ("(set-constraints %s %s"):format(
      s.names and table.concat(names, ",") or "all",
      s.mode
    )
  elseif k == "set_isolation" then
    lines[1] = ("(set-isolation %s%s%s%s"):format(
      s.scope,
      s.isolation and (" " .. s.isolation) or "",
      s.read_only ~= nil and (s.read_only and " read-only" or " read-write") or "",
      s.diagnostics_size and (" diagnostics-size " .. s.diagnostics_size) or ""
    )
  elseif k == "attach" then
    lines[1] = ("(attach %s %s"):format(dump_expr(s.file), s.name)
  elseif k == "detach" then
    lines[1] = "(detach " .. s.name
  elseif k == "create_database" then
    lines[1] = "(create-database" .. (s.if_not_exists and " if-not-exists" or "") .. " " .. s.name
  elseif k == "drop_database" then
    lines[1] = "(drop-database" .. (s.if_exists and " if-exists" or "") .. " " .. s.name
  elseif k == "create_schema" then
    lines[1] = "(create-schema" .. (s.if_not_exists and " if-not-exists" or "") .. " " .. s.name
    if s.path then
      add("(path %s)", table.concat(s.path, " "))
    end
    for _, el in ipairs(s.elements) do
      lines[#lines + 1] = "  " .. M.dump(el):gsub("\n", "\n  ")
    end
  elseif k == "drop_schema" then
    lines[1] = "(drop-schema"
      .. (s.if_exists and " if-exists" or "")
      .. (s.cascade and " cascade" or "")
      .. " "
      .. table.concat(s.names, " ")
  elseif k == "pragma" then
    lines[1] = "(pragma "
      .. q(s.schema, s.name)
      .. (s.value ~= nil and (" " .. tostring(s.value)) or "")
  elseif k == "create_routine" then
    local ps = {}
    for j, p in ipairs(s.params) do
      ps[j] = (p.mode and (p.mode .. " ") or "")
        .. (p.name and (p.name .. " ") or "")
        .. p.type
        .. (p.table and " " .. p.semantics .. " " .. p.empty or "")
        .. (p.pass_through and " pass-through" or "")
        .. (p.default and (" default " .. dump_expr(p.default)) or "")
    end
    lines[1] = ("(create-%s%s %s (%s)%s"):format(
      (s.method_kind and s.method_kind .. "-" or "") .. s.routine,
      s.or_replace and " or-replace" or "",
      q(s.schema, s.name)
        .. (s.of and " for " .. s.of.type or s.specific_method and " specific" or ""),
      table.concat(ps, ", "),
      s.returns and (" returns " .. s.returns) or ""
    )
    local text
    local function list(body)
      local out = {}
      for j, st in ipairs(body) do
        out[j] = " " .. text(st)
      end
      return table.concat(out)
    end
    function text(st)
      if st.kind == "return" then
        return ("(return %s)"):format(dump_expr(st.expr))
      elseif st.kind == "if" then
        local out = {}
        for j, c in ipairs(st.cases) do
          out[j] = ("(%s%s)"):format(dump_expr(c.cond.expr), list(c.body))
        end
        out[#out + 1] = st.otherwise and ("(else%s)"):format(list(st.otherwise)) or nil
        return ("(if %s)"):format(table.concat(out, " "))
      elseif st.kind == "while" then
        return ("(while %s%s)"):format(dump_expr(st.cond.expr), list(st.body))
      elseif st.kind == "declare_variable" then
        local out = {}
        for j, v in ipairs(st.vars) do
          out[j] = v.name .. " " .. v.type
        end
        local default = st.default and " default " .. dump_expr(st.default) or ""
        return ("(declare %s%s)"):format(table.concat(out, ", "), default)
      elseif st.kind == "set_variable" then
        local x = st.into[1]
        local at = x.index and "[" .. dump_expr(x.index) .. "]" or ""
        return ("(set %s%s %s)"):format(q(x.qualifier, x.target), at, dump_expr(st.expr))
      end
      return M.dump_inline(st)
    end
    for _, st in ipairs(s.body) do
      add("%s", text(st))
    end
    for _, line in ipairs(s.ptf and require("flatql.parseptf").dump(s.ptf, dump_expr) or {}) do
      add("%s", line)
    end
  elseif k == "call" then
    lines[1] = ("(call %s %s"):format(q(s.schema, s.name), dump_args(s))
  elseif k == "get_diagnostics" then
    lines[1] = "(get-diagnostics"
      .. (s.what and (" " .. s.what) or "")
      .. (s.number and (" " .. dump_expr(s.number)) or "")
    for _, x in ipairs(s.items) do
      add("(%s %s)", q(x.qualifier, x.target), x.item)
    end
  elseif k == "drop_routine" then
    local ns = {}
    for j, x in ipairs(s.names) do
      ns[j] = x.method_kind and x.method_kind ~= "instance" and x.method_kind .. " " or ""
      ns[j] = ns[j] .. q(x.schema, x.name)
      ns[j] = ns[j] .. (x.types and "(" .. table.concat(x.types, ", ") .. ")" or "")
      ns[j] = ns[j] .. (x.of and " for " .. x.of.type or "")
    end
    lines[1] = ("(drop-%s%s%s%s %s"):format(
      s.specific and "specific-" or "",
      s.routine,
      s.if_exists and " if-exists" or "",
      s.cascade and " cascade" or "",
      table.concat(ns, " ")
    )
  elseif k == "declare_cursor" then
    lines[1] = ("(declare-cursor %s%s%s%s %s"):format(
      s.name,
      dump_properties(s),
      s.for_update_of and " for-update-of(" .. table.concat(s.for_update_of, " ") .. ")"
        or s.for_update and " for-update"
        or "",
      s.read_only and " read-only" or "",
      s.statement and "for " .. dump_name(s.statement) or M.dump_inline(s.select)
    )
  elseif k == "fetch" then
    local n = s.count == math.huge and "all" or tostring(s.count)
    lines[1] = ("(%s %s %s %s"):format(s.move and "move" or "fetch", s.dir, n, dump_cursor(s))
    for _, x in ipairs(s.into or {}) do
      add("(into %s)", q(x.qualifier, x.target))
    end
  elseif k == "allocate_cursor" and s.statement then
    lines[1] = ("(allocate %s%s for %s"):format(
      dump_cursor(s),
      dump_properties(s),
      dump_name(s.statement)
    )
  elseif k == "allocate_cursor" then
    lines[1] = ("(allocate %s %s%s"):format(
      s.name,
      s.specific and "specific " or "",
      q(s.schema, s.procedure)
    )
  elseif k == "prepare" then
    lines[1] = "(prepare " .. dump_name(s.name)
    if s.statement then
      lines[1] = lines[1] .. (s.types and " (" .. table.concat(s.types, ", ") .. ")" or "") .. " as"
      add("%s", M.dump_inline(s.statement))
    else
      lines[1] = lines[1] .. " " .. dump_expr(s.text)
      if s.attributes then
        add("(attributes %s)", dump_expr(s.attributes))
      end
    end
  elseif k == "execute_immediate" then
    lines[1] = "(execute-immediate " .. dump_expr(s.text)
  elseif k == "allocate_descriptor" then
    lines[1] = "(allocate-descriptor " .. dump_name(s.name)
    if s.max then
      add("(max %s)", dump_expr(s.max))
    end
  elseif k == "deallocate_descriptor" then
    lines[1] = "(deallocate-descriptor " .. dump_name(s.name)
  elseif k == "get_descriptor" or k == "set_descriptor" then
    lines[1] = ("(%s-descriptor %s"):format(k:match("^%a+"), dump_name(s.name))
    if s.number then
      add("(value %s)", dump_expr(s.number))
    end
    for _, x in ipairs(s.items) do
      local target = x.target and (x.qualifier and x.qualifier .. "." or "") .. x.target
      add("(%s %s)", target or x.item, target and x.item or dump_expr(x.value))
    end
  elseif k == "copy_descriptor" then
    lines[1] = ("(copy-descriptor %s %s"):format(dump_name(s.name), dump_name(s.to))
    if s.number then
      local what = table.concat(s.items, " "):lower()
      add("(%s %s %s)", what, dump_expr(s.number), dump_expr(s.to_number))
    end
  elseif k == "pipe_row" then
    lines[1] = "(pipe-row " .. dump_name(s.name)
  elseif k == "describe" then
    local what = s.cursor and "cursor " .. s.cursor or dump_name(s.statement)
    lines[1] = "(describe " .. (s.input and "input " or "") .. what
    add("(descriptor %s%s)", dump_name(s.descriptor), s.nesting and " nesting" or "")
  elseif k == "execute" then
    lines[1] = "(execute " .. dump_name(s.name)
    if s.into_descriptor then
      add("(into-descriptor %s)", dump_name(s.into_descriptor))
    end
    if s.using_descriptor then
      add("(using-descriptor %s)", dump_name(s.using_descriptor))
    end
    if s.args or s.using then
      add("(%s %s)", s.args and "args" or "using", dump_list(s.args or s.using))
    end
  elseif k == "deallocate" then
    lines[1] = "(deallocate " .. (s.all and "all" or dump_name(s.name))
  elseif k == "open_cursor" then
    lines[1] = "(open " .. dump_cursor(s)
    if s.using then
      add("(using %s)", dump_list(s.using))
    elseif s.using_descriptor then
      add("(using-descriptor %s)", dump_name(s.using_descriptor))
    end
  elseif k == "close_cursor" then
    lines[1] = "(close " .. (s.all and "all" or dump_cursor(s))
  end
  if s.ctes then
    -- (with [recursive] (name (columns) [materialized] select)...) after the first line
    local w = { "  (with" .. (s.ctes.recursive and " recursive" or "") }
    for _, c in ipairs(s.ctes.list) do
      local m = c.materialized == true and " materialized"
        or c.materialized == false and " not-materialized"
        or ""
      w[#w + 1] = ("    (%s%s%s %s)"):format(
        c.name,
        c.columns and (" (" .. table.concat(c.columns, " ") .. ")") or "",
        m,
        M.dump_inline(c.select)
      )
    end
    w[#w] = w[#w] .. ")"
    for j = #w, 1, -1 do
      table.insert(lines, 2, w[j])
    end
  end
  lines[#lines] = lines[#lines] .. ")"
  return table.concat(lines, "\n")
end

return M
