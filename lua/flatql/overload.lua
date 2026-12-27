-- Overloaded routines (the standard's T341; 9075-2 9.6, 9.7, 10.4): which of the routines of
-- one name a call is of. Those its number of arguments fits are told apart by the arguments'
-- types, along each one's type precedence list; a parameter marker and NULL decide nothing.
-- With one that fits, its arguments are converted, whatever their types (the standard
-- refuses those not in the list). Expressions have no declared types elsewhere in flatql:
-- M.type_of finds them, of expressions that are compiled already.
local E = require("flatql.error")
local T = require("flatql.types")

local NULL = T.NULL
local lower = string.lower
local M = {}

-- Type designators -----------------------------------------------------------------------

-- The names of the types that have several; TEXT is a CLOB that goes to the shorter ones too.
local SAME = {
  INT = "INTEGER",
  INT4 = "INTEGER",
  INT2 = "SMALLINT",
  TINYINT = "SMALLINT",
  INT8 = "BIGINT",
  NUMERIC = "DECIMAL",
  DEC = "DECIMAL",
  FLOAT4 = "REAL",
  FLOAT8 = "DOUBLE",
  ["DOUBLE PRECISION"] = "DOUBLE",
  ["CHAR VARYING"] = "VARCHAR",
  ["CHAR LARGE OBJECT"] = "CLOB",
  ["BINARY VARYING"] = "VARBINARY",
  ["BINARY LARGE OBJECT"] = "BLOB",
  BOOL = "BOOLEAN",
  JSONB = "JSON",
}
-- The numeric types, each with precedence over those after it (9.7 SR 9; DECFLOAT the last, as
-- Db2's).
local NUMBERS = { "SMALLINT", "INTEGER", "BIGINT", "DECIMAL", "REAL", "DOUBLE", "DECFLOAT" }
-- An XML type; those of documents and content have one designator, XML (9075-14 6.1).
local SEQUENCE = "XML(SEQUENCE)"
-- The other types' precedence lists.
local LISTS = {
  CHAR = { "CHAR", "VARCHAR", "CLOB" },
  VARCHAR = { "VARCHAR", "CLOB" },
  TEXT = { "CLOB", "VARCHAR", "CHAR" },
  BINARY = { "BINARY", "VARBINARY", "BLOB" },
  VARBINARY = { "VARBINARY", "BLOB" },
  DATE = { "DATE", "TIMESTAMP", "TIMESTAMPTZ" }, -- (F054)
  TIMESTAMP = { "TIMESTAMP", "TIMESTAMPTZ" },
  TIMESTAMPTZ = { "TIMESTAMPTZ", "TIMESTAMP" },
  TIME = { "TIME", "TIMETZ" },
  TIMETZ = { "TIMETZ", "TIME" },
  ["INTERVAL YEAR"] = { "INTERVAL YEAR", "INTERVAL" },
  ["INTERVAL DAY"] = { "INTERVAL DAY", "INTERVAL" },
  INTERVAL = { "INTERVAL", "INTERVAL DAY", "INTERVAL YEAR" },
  XML = { "XML", SEQUENCE }, -- (9075-14 4.2.4: each to the other, which looks at the value)
  [SEQUENCE] = { SEQUENCE, "XML" },
}
local KNOWN = { CLOB = true, BLOB = true, BOOLEAN = true, JSON = true, XML = true, ANY = true }
local NUMBER = {} -- a numeric type's place
for k, t in ipairs(NUMBERS) do
  local list = {}
  for j = k, #NUMBERS do
    list[#list + 1] = NUMBERS[j]
  end
  LISTS[t], NUMBER[t] = list, k
end
local RANK = {}
for t, list in pairs(LISTS) do
  RANK[t] = {}
  for k, to in ipairs(list) do
    RANK[t][to] = k
  end
end

-- What messages call them (PostgreSQL's names).
local SHOWN = {
  DECIMAL = "numeric",
  DOUBLE = "double precision",
  CHAR = "character",
  VARCHAR = "character varying",
  CLOB = "text",
  TIMESTAMPTZ = "timestamp with time zone",
  TIMETZ = "time with time zone",
}

-- The type of an expression known by its affinity only.
local BY_AFFINITY = {
  integer = "INTEGER",
  real = "DOUBLE",
  decimal = "DECIMAL",
  decfloat = "DECFLOAT",
  text = "TEXT",
  json = "JSON",
  date = "DATE",
  time = "TIME",
  timetz = "TIMETZ",
  timestamp = "TIMESTAMP",
  timestamptz = "TIMESTAMPTZ",
  interval = "INTERVAL",
  xml = "XML",
}

-- The distinct types met (Catalog:domain's), by their designators.
local DISTINCT = {}

---The distinct type of a designator, or nil.
---@param t string?
---@return table?
function M.distinct(t)
  return t and DISTINCT[t]
end

local function key_of(dom)
  if dom.structured then
    DISTINCT[dom.key] = dom
  elseif dom.ref then
    DISTINCT[dom.key] = dom
    if dom.plain ~= dom then
      key_of(dom.plain)
    end
  elseif dom.fields then -- (a row type's: Catalog.row_of)
    for _, d in pairs(dom.fields) do
      if d.key then
        key_of(d)
      end
    end
  elseif dom.element then -- (a collection type's: Catalog.collection_of)
    key_of(dom.element)
  else
    DISTINCT[dom.key] = dom
  end
  return dom.key
end

M.key = key_of

---What messages call a type, by its designator.
---@param t string?
---@return string
function M.name(t)
  local of, kind = M.element_type(t)
  if of then
    return M.name(of) .. (kind == "MULTISET" and " multiset" or "[]")
  end
  local row = T.row_type(t)
  if row and row.object then
    return row.title
  elseif row then
    local out = {}
    for i, u in ipairs(row.types) do
      out[i] = row.names[i] .. " " .. M.name(u)
    end
    return "ROW(" .. table.concat(out, ", ") .. ")"
  end
  return t and (DISTINCT[t] and DISTINCT[t].name or SHOWN[t] or lower(t)) or "unknown"
end

local builtin

---The designator of a type (its length and precision do not count), a domain's its base
---type's, a distinct type's its own; nil for a name that is no type's of flatql.
---@param session table
---@param name string? as declared
---@param d table? the unit a domain is looked for in first
---@param sc string?
---@param home string? the session's name of the database whose object names it
---@return string?
local function designator(session, name, d, sc, home)
  if type(name) ~= "string" or name == "" then
    return nil
  end
  local dom = d and d.catalog and d.catalog:domain(sc, name)
    or require("flatql.domain").of_cast(session, name, home)
  if dom and dom.key then
    return key_of(dom)
  elseif dom then
    return designator(session, dom.base, d, sc)
  end
  local of, _, collection = T.collection_type(name)
  if of then
    return (designator(session, of, d, sc, home) or of:upper()) .. " " .. collection
  end
  local row = T.row_type(name)
  if row and row.object then
    return name
  elseif row then
    local types = {}
    for i, t in ipairs(row.types) do
      types[i] = designator(session, t, d, sc, home) or t:upper()
    end
    return T.make_row_type(row.names, types).name
  end
  if require("flatql.xtype").resolve(session.realm, name) then
    return (name:upper():gsub("%s*%b()", ""))
  end
  return builtin(name)
end

-- The designator of a type that is no database's.
function builtin(name)
  local of, _, collection = T.collection_type(name)
  if of then
    return (builtin(of) or of:upper()) .. " " .. collection
  end
  local row = T.row_type(name)
  if row and row.object then
    return name
  elseif row then
    local types = {}
    for i, t in ipairs(row.types) do
      types[i] = builtin(t) or t:upper()
    end
    return T.make_row_type(row.names, types).name
  end
  name = require("flatql.charset").split(name) -- (no part of a signature)
  local u = name:upper():gsub("%s+", " ")
  local kind = T.datetime_type(name)
  if kind == "INTERVAL" then
    local from = u:match("^INTERVAL (%a+)")
    return not from and "INTERVAL"
      or (from == "YEAR" or from == "MONTH") and "INTERVAL YEAR"
      or "INTERVAL DAY"
  elseif kind then
    return kind
  end
  if u == SEQUENCE then
    return u
  end
  if u:find("^ ?XML ?%(") then -- (a schema's name in it may have parentheses)
    return "XML"
  end
  local precision = tonumber(u:match("%(%s*(%d+)"))
  u = u:gsub("%s*%b()%s*", " "):gsub("^ ", ""):gsub(" $", "")
  u = u:gsub("^NATIONAL ", ""):gsub("^NCLOB$", "CLOB"):gsub("^NCHAR", "CHAR")
  u = u:gsub("^CHARACTER", "CHAR")
  if u == "FLOAT" then
    return precision and precision <= 24 and "REAL" or "DOUBLE"
  end
  u = SAME[u] or u
  return (LISTS[u] or KNOWN[u]) and u or nil
end

M.designator = designator
M.builtin = builtin

---A routine's parameters' type designators.
---@param session table
---@param r table routine.find's
---@param params table[]
---@return string[]
function M.signature(session, r, params)
  local out = {}
  for k, p in ipairs(params) do
    out[k] = M.parameter(session, p.type, r.d, r.sc)
  end
  return out
end

---The designator of a parameter's type.
---@param session table
---@param name string
---@param d table?
---@param sc string?
---@return string
function M.parameter(session, name, d, sc)
  local t = designator(session, name, d, sc)
  return t == "TEXT" and "CLOB" or t or (name:upper():gsub("%s*%b()", ""))
end

---How messages write a list of types: (integer, text); unknown where there is none.
---@param types table [k] = designator
---@param n integer
---@param names table? the arguments' names
---@return string
function M.shown(types, n, names)
  local out = {}
  for k = 1, n do
    local t = types[k]
    out[k] = (names and names[k] and names[k] .. " => " or "") .. M.name(t)
  end
  return "(" .. table.concat(out, ", ") .. ")"
end

-- The types of expressions ---------------------------------------------------------------

-- What calls and queries were planned as, by their nodes: a routine (routine.find's), a
-- subquery's columns.
local CHOSEN = setmetatable({}, { __mode = "k" })
local COLUMNS = setmetatable({}, { __mode = "k" })

---@param node table? a call, or a FROM's function
---@param r table?
function M.note(node, r)
  if node then
    CHOSEN[node] = r
  end
end

---@param node table a call planned before
---@return table? r
function M.noted(node)
  return CHOSEN[node]
end

---@param node table a subquery, or the SELECT of an IN or a quantified comparison
---@param cols table[] its plan's
function M.note_columns(node, cols)
  COLUMNS[node] = cols
end

---@param node table
---@return table[]? cols
function M.columns(node)
  return COLUMNS[node]
end

-- What the calls of a distinct type's functions give (distinct.lua), by their nodes.
local CASTS = setmetatable({}, { __mode = "k" })

---@param node table a call planned before
---@return string? t
function M.noted_cast(node)
  return CASTS[node]
end

---@param node table a call
---@param t string? the designator of its type
function M.note_cast(node, t)
  CASTS[node] = t
end

-- The types functions give; "=" the type of their arguments, "c" the first one's, of varying
-- length.
local GIVES = {}
for t, names in pairs({
  INTEGER = [[length char_length character_length octet_length unicode instr position
    width_bucket ntile cardinality array_max_cardinality json_array_length json_error_position json_valid]],
  BIGINT = [[count row_number rank dense_rank random changes total_changes last_insert_rowid
    nextval currval lastval setval unixepoch regr_count]],
  DECIMAL = "date_part extract",
  DOUBLE = [[acos acosh asin asinh atan atan2 atanh cos cosh degrees exp ln log log10 log2 pi pow
    power radians sin sinh sqrt tan tanh total julianday percent_rank cume_dist median
    percentile percentile_cont covar_pop covar_samp corr regr_slope regr_intercept regr_r2
    regr_avgx regr_avgy regr_sxx regr_syy regr_sxy]],
  VARCHAR = [[char concat concat_ws format printf hex quote soundex strftime typeof unistr
    unistr_quote date time datetime timediff group_concat string_agg listagg json_type
    json_pretty col_description obj_description sqlite_version merge_action]],
  BLOB = "randomblob unhex zeroblob",
  BOOLEAN = "glob like every some any bool_and bool_or",
  DATE = "current_date make_date",
  TIME = "localtime make_time",
  TIMETZ = "current_time",
  TIMESTAMP = "localtimestamp make_timestamp",
  TIMESTAMPTZ = "current_timestamp make_timestamptz",
  INTERVAL = "age make_interval justify_days justify_hours justify_interval",
  ["="] = [[abs ceil ceiling floor round sign trunc mod coalesce ifnull nullif greatest least
    likely unlikely likelihood min max any_value first_value last_value nth_value lead lag
    value_of percentile_disc date_trunc trim_array]],
  c = "lower upper substr substring trim ltrim rtrim btrim replace lpad rpad overlay",
}) do
  for name in names:gmatch("%S+") do
    GIVES[name] = t
  end
end
-- How many arguments count for "=" (the rest are places, digits, fields).
local FIRST = {
  round = 1,
  trunc = 1,
  likelihood = 1,
  nth_value = 1,
  nullif = 1,
  percentile_disc = 1,
  trim_array = 1,
}

local COMPARES = {
  ["="] = true,
  ["=="] = true,
  ["<>"] = true,
  ["!="] = true,
  ["<"] = true,
  ["<="] = true,
  [">"] = true,
  [">="] = true,
  AND = true,
  OR = true,
}
local TRUTH = {
  is = true,
  isnull = true,
  between = true,
  inlist = true,
  like = true,
  exists = true,
  quantified = true,
  period = true,
}

-- The type of a value.
local function of_value(v)
  if v == nil or v == NULL then
    return nil
  elseif type(v) == "number" then
    return math.abs(v) <= 2147483647 and "INTEGER" or "BIGINT"
  elseif type(v) == "string" then
    return "CHAR"
  elseif type(v) == "boolean" then
    return "BOOLEAN"
  elseif T.is_blob(v) then
    return "BINARY"
  elseif T.is_datetime(v) then
    return v.k == "interval" and "INTERVAL" or v.k:upper()
  elseif T.is_collection(v) then
    return v.t and v.t .. " " .. T.typeof(v):upper()
  elseif T.is_row(v) then
    return v.ty.key or v.ty.name
  end
  return BY_AFFINITY[T.typeof(v)]
end

---The type of the elements of an array whose first value that is not NULL is v.
---@param v any
---@return string?
function M.value_type(v)
  local t = of_value(v)
  return t == "CHAR" and "TEXT" or t == "BINARY" and "BLOB" or t
end

---The type of the elements of an array or multiset type's designator (INTEGER ARRAY) and which of
---the two it is, "ARRAY" or "MULTISET"; nil for another's.
---@param t string?
---@return string? of, string? kind
function M.element_type(t)
  if t and t:sub(-6) == " ARRAY" then
    return t:sub(1, -7), "ARRAY"
  elseif t and t:sub(-9) == " MULTISET" then
    return t:sub(1, -10), "MULTISET"
  end
  return nil
end
local element_type = M.element_type

---The distinct type of a designator, or of the elements of a collection's or a row's fields at any
---depth (the first); nil when there is none.
---@param t string?
---@return table?
function M.distinct_in(t)
  while element_type(t) do
    t = element_type(t)
  end
  local row = T.row_type(t)
  for _, u in ipairs(row and not row.object and row.types or {}) do
    local dom = M.distinct_in(u)
    if dom then
      return dom
    end
  end
  return M.distinct(t)
end

---The nearest type two structured types are both subtypes of (9075-2 4.7.3.4), nil when they are of
---two families.
---@param a string? a designator
---@param b string?
---@return string?
function M.supertype(a, b)
  local x, y = M.distinct(a), M.distinct(b)
  if x and y and x.ref and y.ref then
    return a == b and a or require("flatql.reference").supertype(x, y)
  elseif not (x and y and x.structured and y.structured) then
    return nil
  end
  local t
  for k, p in ipairs(x.ty.path) do
    if not y.ty.path[k] or y.ty.path[k].key ~= p.key then
      break
    end
    t = p.key
  end
  return t
end

---Whether a value of a type is one of another as it is: a subtype's (9075-2 4.7.3.4), or a
---reference to one's, whatever the scopes (4.9.1).
---@param from string?
---@param to string?
---@return boolean
function M.is_under(from, to)
  local x, y = M.distinct(from), M.distinct(to)
  if x and y and x.ref and y.ref then
    return require("flatql.reference").above(x, y) ~= nil
  end
  return to ~= nil and M.supertype(from, to) == to
end

---What Catalog:domain gives for a designator with a distinct type in it.
---@param t string
---@return table?
function M.typed(t)
  local of, kind = element_type(t)
  local dom = of and M.typed(of)
  local row = M.distinct_in(t) and T.row_type(t)
  if row then
    local doms, types = {}, {}
    for i, u in ipairs(row.types) do
      doms[i] = M.typed(u)
      types[i] = doms[i] and doms[i].name or u
    end
    return require("flatql.catalog").row_of(T.make_row_type(row.names, types), doms)
  end
  return dom and require("flatql.catalog").collection_of(dom, dom.name .. " " .. kind)
    or M.distinct(t)
end

---The type whose values those of a type are: a distinct type's source type, of a collection's
---elements too.
---@param session table
---@param t string?
---@return string?
function M.plain(session, t)
  local of, kind = element_type(t)
  if of then
    return M.plain(session, of) .. " " .. kind
  end
  local row = T.row_type(t)
  if row and M.distinct_in(t) then
    local types = {}
    for i, u in ipairs(row.types) do
      types[i] = M.plain(session, u)
    end
    return T.make_row_type(row.names, types).name
  end
  local dom = M.distinct(t)
  return dom and designator(session, dom.base) or t
end

---The type a value is an array or a multiset of: for a distinct type whose source type is one, that
---(9075-2 4.10.1, 6.36 SR 2, 6.39 SR 1), else t.
---@param session table
---@param t string?
---@return string?
function M.collection(session, t)
  local dom = M.distinct(t)
  local source = dom and designator(session, dom.base)
  return source and element_type(source) and source or t
end

local common

-- The row type of values of two: field by field, of one degree; a field keeps a name that both
-- have, else it is f and its place (9.5 SR 3; implementation-dependent). ANY: of no known type.
local function common_row(a, b)
  if a.n ~= b.n then
    return nil
  end
  local names, types = {}, {}
  for i = 1, a.n do
    local x, y = a.types[i], b.types[i]
    types[i] = common({ x ~= "ANY" and x or nil, y ~= "ANY" and y or nil }, 2)
    if not types[i] and not (x == "ANY" and y == "ANY") then
      return nil
    end
    types[i] = types[i] or "ANY"
    names[i] = lower(a.names[i]) == lower(b.names[i]) and a.names[i] or "f" .. i
  end
  return T.make_row_type(names, types).name
end

-- The type of values of several (9075-2 9.5), nil when there is none; a NULL does not count.
function common(types, n)
  local t
  for k = 1, n do
    local u = types[k]
    if u and t and u ~= t then
      if NUMBER[u] and NUMBER[t] then
        t = NUMBER[u] > NUMBER[t] and u or t
      elseif (u == SEQUENCE or t == SEQUENCE) and (u == "XML" or t == "XML") then
        t = SEQUENCE -- (9075-14 10.3)
      elseif element_type(u) and element_type(t) then
        local a, kind = element_type(t)
        local b, other = element_type(u)
        t = kind == other and common({ a, b }, 2) or nil
        if not t then
          return nil
        end
        t = t .. " " .. kind
      elseif T.row_type(u) and T.row_type(t) then
        t = common_row(T.row_type(t), T.row_type(u))
        if not t then
          return nil
        end
      elseif RANK[t] and RANK[t][u == "TEXT" and "CLOB" or u] then
        t = u
      elseif not (RANK[u] and RANK[u][t == "TEXT" and "CLOB" or t]) then
        t = M.supertype(t, u)
        if not t then
          return nil
        end
      end
    else
      t = u or t
    end
  end
  return t
end

local type_of -- below

-- The type of a column of a query: a SELECT's expression, a compound's SELECTs' columns.
local function of_column(session, m)
  local t = m.distinct and key_of(m.distinct) or designator(session, m.type)
  if t then
    return t
  elseif m.of then
    return of_column(session, m.of)
  elseif m.rows then
    local types = {}
    for k, row in ipairs(m.rows) do
      types[k] = type_of(row[m.at], m.cx)
    end
    return common(types, #m.rows) or BY_AFFINITY[m.aff]
  elseif m.parts then
    local types = {}
    for k, p in ipairs(m.parts) do
      types[k] = of_column(session, p)
    end
    return common(types, #m.parts) or BY_AFFINITY[m.aff]
  end
  return m.t or m.ast and type_of(m.ast, m.cx) or BY_AFFINITY[m.aff]
end

M.of_column = of_column

local function of_binary(e, cx)
  local op = e.op
  if COMPARES[op] then
    return "BOOLEAN"
  elseif op == "->" then
    return "JSON"
  elseif op == "->>" then
    return "VARCHAR"
  end
  local a, b = type_of(e.left, cx), type_of(e.right, cx)
  if op == "||" then
    a, b = M.collection(cx.session, a), M.collection(cx.session, b)
  end
  if op == "||" and (element_type(a) or element_type(b)) then
    return common({ a, b }, 2)
  elseif op == "||" then
    local binary = RANK.BINARY
    return a and b and binary[a] and binary[b] and "VARBINARY" or "VARCHAR"
  elseif a and b and NUMBER[a] and NUMBER[b] then
    local wide = math.max(NUMBER[a], NUMBER[b])
    return wide == NUMBER.DECFLOAT and "DECFLOAT"
      or wide >= NUMBER.REAL and "DOUBLE"
      or NUMBERS[math.max(wide, NUMBER.INTEGER)]
  end
  local ia, ib = a and a:find("^INTERVAL"), b and b:find("^INTERVAL")
  if op == "*" or op == "/" then
    return ia and a or ib and b or nil
  elseif a == "DATE" and b == "DATE" then
    return "INTEGER"
  elseif a == "DATE" and b and NUMBER[b] or b == "DATE" and a and NUMBER[a] then
    return "DATE"
  elseif ia and ib then
    return a == b and a or "INTERVAL"
  elseif ia or ib then
    local t = ia and b or a
    return t == "DATE" and "TIMESTAMP" or t
  elseif a and a == b and op == "-" then
    return "INTERVAL"
  end
  return nil
end

-- The predicates that are calls with std (parser.lua, parsejson.lua, parsexml.lua).
local PREDICATES = {
  json_exists = true,
  ["is json"] = true,
  is_normalized = true,
  overlaps = true,
  ["is document"] = true,
  ["is content"] = true,
  ["is valid"] = true,
}

local function of_call(e, cx)
  local r = CHOSEN[e]
  local t = cx.match and require("flatql.rowpattern").type_of(e, cx)
  if t then
    return t
  elseif e.std == "measure" then
    local m = cx.win and require("flatql.planner").measure_of(e, cx)
    return m and type_of(m.ast, m.cx)
  elseif e.std == "translate" then
    return "TEXT"
  elseif CASTS[e] then
    return CASTS[e]
  elseif r then
    return designator(cx.session, r.row[5], r.d, r.sc)
  end
  local name, args = lower(e.name), e.args or {}
  local d = cx.realm and cx.realm:descriptor("functions", name)
  if d and d.returns then
    return designator(cx.session, d.returns)
  end
  if e.opts and e.opts.returning then
    local to = e.opts.returning
    return designator(cx.session, type(to) == "table" and to.type or to)
  elseif e.std and PREDICATES[name] then
    return "BOOLEAN"
  elseif name == "json_serialize" then
    return "TEXT" -- (no RETURNING)
  elseif name:find("^json") and not GIVES[name] then
    return "JSON"
  elseif name == "xmlagg" then
    return (e.opts or {}).sequence and SEQUENCE or "XML"
  elseif e.std and (name:find("^xml") or name:find("_to_xml")) then
    return name == "xmlserialize" and "VARCHAR"
      or name == "xmlexists" and "BOOLEAN"
      or e.opts.sequence and SEQUENCE
      or "XML"
  elseif name == "iif" or name == "if" then
    local types, n = {}, 0
    for k = 2, #args do
      if k % 2 == 0 or k == #args then
        n = n + 1
        types[n] = type_of(args[k], cx)
      end
    end
    return common(types, n)
  end
  t = GIVES[name] or GIVES[name:match("^(%S+) within group$")]
  local first = args[1] and type_of(args[1], cx)
  if t == "c" then
    return first and RANK.BINARY[first] and "VARBINARY" or "VARCHAR"
  elseif t == "=" then
    local types, n = { first }, FIRST[name] or #args
    for k = 2, n do
      types[k] = type_of(args[k], cx)
    end
    return common(types, n)
  elseif name == "array_agg" then
    return first and first .. " ARRAY"
  elseif name == "collect" then
    return first and first .. " MULTISET"
  elseif name == "fusion" or name == "intersection" then
    return first
  elseif name == "sum" or name == "avg" then
    if first and NUMBER[first] then
      return first == "DECFLOAT" and first
        or NUMBER[first] >= NUMBER.REAL and "DOUBLE"
        or (name == "avg" or first == "DECIMAL") and "DECIMAL"
        or "BIGINT"
    end
    return first and first:find("^INTERVAL") and first or nil
  elseif name:find("^var_") or name:find("^stddev_") then
    if first and NUMBER[first] then
      return first == "DECFLOAT" and first or NUMBER[first] >= NUMBER.REAL and "DOUBLE" or "DECIMAL"
    end
    return nil
  end
  return t
end

---The type of a row value: ROW(x, ...), whose fields are f1, f2, ... (PostgreSQL's names), or a
---subquery's row, whose fields have its columns' names (9075-2 7.15 SR 6). ANY: a field of no known
---type (NULL, a parameter marker).
---@param names string[]?
---@param types table [i] = designator or nil
---@param n integer
---@return string
function M.row_of(names, types, n)
  local fields, of = {}, {}
  for i = 1, n do
    local t = types[i]
    fields[i] = names and names[i] or "f" .. i
    of[i] = (t == "CHAR" or t == "VARCHAR") and "TEXT" or t or "ANY"
  end
  return T.make_row_type(fields, of).name
end

---The declared type of an expression, its designator; nil when it has none (a parameter
---marker, NULL) or none is known. The expression is compiled already.
---@param e table
---@param cx table
---@return string?
function type_of(e, cx)
  local session, k = cx.session, e.kind
  if k == "literal" then
    return of_value(e.value)
  elseif k == "param" then
    local typing = session.typing -- (a prepared text's: paramtype.lua)
    local p = e.ptype or typing and typing[e.index]
    return p and p.key or nil
  elseif k == "cast" then
    return designator(session, e.type, nil, nil, e.home or cx.home)
  elseif k == "column" or k == "colref" or k == "routine_param" then
    local renaming = session.renaming
    session.renaming = nil -- (its tokens are noted once)
    local ok, x = pcall(require("flatql.planner").compile, e, cx)
    session.renaming = renaming
    if not ok then
      return nil
    end
    local own = x.distinct or x.meta and x.meta.distinct
    return x.t
      or own and key_of(own)
      or designator(session, x.type)
      or x.meta and of_column(session, x.meta)
      or x.const and of_value(x.value)
      or BY_AFFINITY[x.aff]
      or x.gives
  elseif k == "binary" then
    return e.deref and type_of(e.deref, cx) or of_binary(e, cx)
  elseif k == "unary" then
    return e.op:upper() == "NOT" and "BOOLEAN" or type_of(e.expr, cx)
  elseif TRUTH[k] then
    return "BOOLEAN"
  elseif k == "collate" then
    return type_of(e.expr, cx)
  elseif k == "array" then
    local of = M.array_elements(e.list, cx, e.multiset)
    return of and of .. (e.multiset and " MULTISET" or " ARRAY")
  elseif k == "element" then
    return (element_type(M.collection(session, type_of(e.expr, cx))))
  elseif k == "multiset" then
    return require("flatql.sqlmultiset").type_of(e, cx)
  elseif k == "assign_element" or k == "assign_field" then
    return type_of(e.of, cx)
  elseif k == "vector" then
    local types = {}
    for i, x in ipairs(e.list) do
      types[i] = type_of(x, cx)
    end
    return M.row_of(nil, types, #e.list)
  elseif k == "field" then
    return require("flatql.sqlrow").type_of(e, cx)
  elseif k == "compiled" then
    return e.x.t or designator(cx.session, e.x.type)
  elseif k == "case" then
    local types, n = {}, #e.whens
    for i, w in ipairs(e.whens) do
      types[i] = type_of(w["then"], cx)
    end
    if e["else"] then
      n = n + 1
      types[n] = type_of(e["else"], cx)
    end
    return common(types, n)
  elseif k == "call" then
    if e.multiset then
      return type_of(e.multiset, cx) -- (ELEMENT(m): planner.lua call)
    elseif e.accessor and e.accessor.is_element then
      return type_of(e.accessor.element, cx) -- (planner.lua accessor)
    elseif e.accessor and e.accessor.field then
      return e.accessor.field.t -- (sqlrow.lua)
    end
    return of_call(e, cx)
  elseif k == "subquery" then
    local cols = COLUMNS[e]
    if cols and (#cols > 1 or e.whole) then
      local types = {}
      for i, m in ipairs(cols) do
        types[i] = of_column(session, m)
      end
      local row = M.row_of(cols.names, types, #cols)
      return e.whole and row .. " MULTISET" or row -- (TABLE(SELECT ...))
    end
    local t = cols and cols[1] and of_column(session, cols[1]) or nil
    return t and e.array and t .. (e.array == "multiset" and " MULTISET" or " ARRAY") or t
  elseif k == "select_column" then
    local cols = COLUMNS[e.sub]
    return cols and cols[e.index] and of_column(session, cols[e.index])
  end
  return nil
end
M.type_of = type_of
M.common = common

---The type of the elements of ARRAY[list] or MULTISET[list] (9075-2 6.38 SR 2, 6.41 SR 3), nil
---when none says it (NULLs, parameter markers). A string literal is of the others' type
---(PostgreSQL's unknown).
---@param list table[]
---@param cx table
---@param multiset boolean?
---@return string?
function M.array_elements(list, cx, multiset)
  local types, n, literal = {}, 0, false
  for _, e in ipairs(list) do
    if e.kind == "literal" and type(e.value) == "string" then
      literal = true
    else
      local t = type_of(e, cx)
      if t then
        n = n + 1
        types[n] = t
      end
    end
  end
  if n == 0 then
    return literal and "TEXT" or nil
  end
  local t = common(types, n)
  if not t then
    for k = 2, n do
      if not common({ types[1], types[k] }, 2) then
        E.raise(
          "ERROR",
          "%s types %s and %s cannot be matched",
          multiset and "MULTISET" or "ARRAY",
          M.name(types[1]),
          M.name(types[k])
        )
      end
    end
  end
  return (t == "CHAR" or t == "VARCHAR" or t == "CLOB") and "TEXT" or t
end

-- The maximum cardinality of a column of a query.
local function column_cardinality(m)
  local _, max = T.collection_type(m.type)
  if m.type then
    return max
  elseif m.of then
    return column_cardinality(m.of)
  end
  return m.ast and M.max_cardinality(m.ast, m.cx) or nil
end

---The maximum cardinality of an array expression's declared type (ARRAY_MAX_CARDINALITY), nil
---when it names none.
---@param e table compiled already
---@param cx table
---@return integer?
function M.max_cardinality(e, cx)
  local k = e.kind
  if k == "array" then
    return e.list and #e.list
  elseif k == "cast" then
    local dom = require("flatql.domain").of_cast(cx.session, e.type, e.home or cx.home)
    return (select(2, T.collection_type(dom and dom.base or e.type)))
  elseif k == "binary" and e.op == "||" then
    local a, b = M.max_cardinality(e.left, cx), M.max_cardinality(e.right, cx)
    return a and b and a + b
  elseif k == "call" and lower(e.name) == "trim_array" then
    return M.max_cardinality(e.args[1], cx)
  elseif k == "element" then
    local x = e.expr
    if x.kind == "array" then
      return x.list and x.list[1] and M.max_cardinality(x.list[1], cx)
    end
    return nil
  elseif k == "column" or k == "colref" or k == "routine_param" then
    local x = require("flatql.planner").compile(e, cx)
    local _, max = T.collection_type(x.distinct and x.distinct.base or x.type)
    return max or not x.type and x.meta and column_cardinality(x.meta) or nil
  elseif k == "subquery" and not e.array then
    local cols = COLUMNS[e]
    return cols and cols[1] and column_cardinality(cols[1]) or nil
  end
  return nil
end

-- Choosing -------------------------------------------------------------------------------

---The parameter each argument of a call is for, or nil when they do not fit the parameters:
---too many, a name that is none's, one without a value or a default.
---@param params table[]
---@param e table { args, arg_names? }
---@return integer[]?
function M.places(params, e)
  local args, names, at, given = e.args or {}, e.arg_names or {}, {}, {}
  for k in ipairs(args) do
    local p = not names[k] and k or nil
    for j, x in ipairs(names[k] and params or {}) do
      p = x.name and lower(x.name) == lower(names[k]) and j or p
    end
    if not p or p > #params or given[p] then
      return nil
    end
    at[k], given[p] = p, true
  end
  for j, x in ipairs(params) do
    if not given[j] and not x.default then
      return nil
    end
  end
  return at
end

local precedence

---The place of the type t in the type precedence list of from (9075-2 9.7), nil when it is not
---in it; an array's or a multiset's is that of its elements (SR 16), a row's its fields' last.
---@param from string
---@param t string
---@return integer?
function precedence(from, t)
  if t == "ANY" then
    return 100
  end
  local a, kind = element_type(from)
  local b, other = element_type(t)
  if a and b and kind == other then
    return precedence(a, b)
  end
  local r, s = T.row_type(from), T.row_type(t)
  if r and s then
    local worst = r.n == s.n and 1 or nil
    for i = 1, worst and r.n or 0 do
      local p = r.types[i] == "ANY" and 1 or precedence(r.types[i], s.types[i])
      worst = p and worst and math.max(p, worst) or nil
    end
    return worst
  end
  local x, y = M.distinct(from), M.distinct(t)
  if x and y and x.ref and y.ref then -- (SR 17)
    local n = require("flatql.reference").above(x, y)
    return n and n + 1
  elseif t ~= from and M.supertype(from, t) == t then -- (SR 4: a supertype, the nearest first)
    return #M.distinct(from).ty.path - #M.distinct(t).ty.path + 1
  end
  local ranks = RANK[from]
  return ranks and ranks[t] or t == from and 1 or nil
end
M.precedence = precedence

---The one of several routines that fit a call's arguments in number (9075-2 9.6 SR 6, 10.4 SR
---10; a procedure's too, as PostgreSQL's): list { r, params, types, at }..., in the path's
---order; types the arguments'. Nil without one, and false when several are left.
---@param list table[]
---@param types table [k] = designator or nil
---@param n integer how many arguments
---@return table|false|nil
function M.pick(list, types, n)
  local left = {}
  local function to(c, k)
    local p = c.params[c.at[k]]
    return p.mode ~= "out" and c.types[c.at[k]] or nil
  end
  local function rank(k, t)
    return precedence(types[k], t)
  end
  for _, c in ipairs(list) do
    local ok = true
    for k = 1, n do
      ok = ok and (not types[k] or not to(c, k) or rank(k, to(c, k)) ~= nil)
    end
    left[#left + 1] = ok and c or nil
  end
  for k = 1, n do
    local best
    for _, c in ipairs(types[k] and left or {}) do
      local x = to(c, k) and rank(k, to(c, k))
      best = x and (not best or x < best) and x or best
    end
    local kept = {}
    for _, c in ipairs(left) do
      if not best or not to(c, k) or rank(k, to(c, k)) == best then
        kept[#kept + 1] = c
      end
    end
    left = kept
  end
  -- Those of the first database of the path that has one; of the same types for the
  -- arguments given, the one with the fewest parameters.
  local first = left[1]
  for _, c in ipairs(left) do
    if c.r.schema == left[1].r.schema and c ~= first then
      for k = 1, n do
        if to(c, k) ~= to(first, k) then
          return false
        end
      end
      if #c.params == #first.params then
        return false
      end
      first = #c.params < #first.params and c or first
    end
  end
  return first
end

---No routine, or several, for the arguments of a call.
---@param found false|nil
---@param what string
---@param name string
---@param types table
---@param e table
function M.fail(found, what, name, types, e)
  local shown = name .. M.shown(types, #(e.args or {}), e.arg_names)
  if found == nil then
    E.raise("ERROR", "%s %s does not exist", what, shown)
  end
  E.raise("ERROR", "%s %s is not unique: CAST its arguments", what, shown)
end

return M
