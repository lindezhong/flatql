-- Tables, schemas and the catalog as XML and as XML Schema (9075-14 4.10.8 to 4.10.11, 9.2, 9.4 to
-- 9.17), by the functions PostgreSQL has for it (xml.c): the standard has rules and no syntax. The
-- texts are laid out as PostgreSQL's; the types are the standard's, with their lengths, where
-- PostgreSQL's have none.
--
-- A table to map is { name (nil: a query's or a cursor's), schema, columns, rows, visible }: the
-- columns with their declared types, and those that have a mapping, whose types are what kind()
-- gives. A schema is { name, tables }, the catalog a list of schemas.
local E = require("flatql.error")
local T = require("flatql.types")
local map = require("flatql.xmlmap")
local write = require("flatql.xmlwrite")

local M = {}

local NULL = T.NULL
local format = string.format

-- The catalog's name, as information_schema has it.
local CATALOG = "flatql"

local function name(s)
  return map.name(s, true)
end

-- The XML name of several SQL names (9.2).
local function names(...)
  local out = {}
  for i, s in ipairs({ ... }) do
    out[i] = name(s):gsub("%.", "_x002E_")
  end
  return table.concat(out, ".")
end

-- Types (9.4, 9.5) ---------------------------------------------------------------------------

local function simple(base, ...)
  local out = { ('  <xsd:restriction base="%s">\n'):format(base) }
  for _, facet in ipairs({ ... }) do
    out[#out + 1] = ('    <xsd:%s value="%s"/>\n'):format(facet[1], facet[2])
  end
  out[#out + 1] = "  </xsd:restriction>\n"
  return table.concat(out)
end

local DAY = "\\p{Nd}{4}-\\p{Nd}{2}-\\p{Nd}{2}"
local CLOCK = "\\p{Nd}{2}:\\p{Nd}{2}:\\p{Nd}{2}"
local OFFSET = "(\\+|-)\\p{Nd}{2}:\\p{Nd}{2}"

-- A date's or time's pattern: the fraction is as long as what is written has it, not always as
-- the precision (the standard's text has the zeros at its end).
local function when(base, day, precision, zone)
  local fraction = precision > 0 and format("(\\.\\p{Nd}{1,%d})?", precision) or ""
  return simple(base, { "pattern", day .. CLOCK .. fraction .. (zone and OFFSET or "") })
end

local INTEGERS = {
  integer = { "INTEGER", "xsd:long", 9007199254740991, -9007199254740991 },
  bigint = { "BIGINT", "xsd:long", 9007199254740991, -9007199254740991 },
  smallint = { "SMALLINT", "xsd:short", 32767, -32768 },
}

local STRINGS = {
  character = "CHAR",
  ["character varying"] = "VARCHAR",
  ["character large object"] = "CLOB",
  text = "TEXT",
}

local BINARIES = {
  binary = "BINARY",
  ["binary varying"] = "VARBINARY",
  ["binary large object"] = "BLOB",
}

-- A predefined type's name and what is in its xsd:simpleType.
local function predefined(declared, o)
  local r = {} ---@type table<string, any>
  require("flatql.infoschema").put_type(r, declared)
  local t = r.data_type
  local function sized(word, fixed, base)
    local n = r.character_maximum_length
    if not n then
      return word, simple(base)
    end
    return word .. "_" .. n, simple(base, { fixed and "length" or "maxLength", n })
  end
  if INTEGERS[t] then
    local x = INTEGERS[t]
    local most, least = { "maxInclusive", format("%.0f", x[3]) }, format("%.0f", x[4])
    return x[1], simple(x[2], most, { "minInclusive", least })
  elseif STRINGS[t] then
    return sized(STRINGS[t], t == "character", "xsd:string")
  elseif BINARIES[t] then
    return sized(BINARIES[t], t == "binary", o.hex and "xsd:hexBinary" or "xsd:base64Binary")
  elseif t == "numeric" then
    local word = r.declared_data_type == "decimal" and "DECIMAL" or "NUMERIC"
    local p, s = r.numeric_precision, r.numeric_scale
    if not p then
      return word, simple("xsd:decimal")
    end
    word = format("%s_%d_%d", word, p, s)
    if s < 0 then
      return word, simple("xsd:decimal", { "fractionDigits", 0 })
    end
    -- (NUMERIC(2, 5) has values of five digits after the point: their count is in both facets)
    return word, simple("xsd:decimal", { "totalDigits", math.max(p, s) }, { "fractionDigits", s })
  elseif t == "real" or t == "double precision" then
    -- (a REAL has the values of a DOUBLE PRECISION here)
    local p = r.declared_data_type == "float" and r.declared_numeric_precision
    return p and "FLOAT_" .. p or t == "real" and "REAL" or "DOUBLE", simple("xsd:double")
  elseif t == "boolean" then
    return "BOOLEAN", simple("xsd:boolean")
  elseif t == "date" then
    return "DATE", simple("xsd:date", { "pattern", DAY })
  elseif t == "interval" then
    local fields = (r.interval_type or ""):gsub("%s*%b()", "")
    local base = "xsd:duration"
    if fields:find("YEAR") or fields:find("MONTH") then
      base = "xsd:yearMonthDuration"
    elseif fields ~= "" then
      base = "xsd:dayTimeDuration"
    end
    return "INTERVAL" .. (fields ~= "" and "_" .. fields:gsub(" ", "_") or ""), simple(base)
  elseif r.datetime_precision then
    local p, zone = r.datetime_precision, t:find("with time zone", 1, true) ~= nil
    local stamp = t:sub(1, 9) == "timestamp"
    local word = (stamp and "TIMESTAMP_" or "TIME_") .. (zone and "WTZ_" or "") .. p
    if stamp then
      return word, when("xsd:dateTime", DAY .. "T", p, zone)
    end
    return word, when("xsd:time", "", p, zone)
  end
  -- JSON, a DECFLOAT, an extension's type, a column without a type: what the value's text is
  return declared and names(declared:upper()) or "ANY", simple("xsd:string")
end

local kind -- below

-- The type of a domain or of a distinct type (dom of catalog.lua).
local function user_defined(dom, list)
  if dom.structured or dom.ref then
    return nil
  end
  local session = list.session
  local home = require("flatql.descriptor").home_of(session, dom)
  local base = kind(dom.base, home, list)
  if not base then
    return nil
  end
  local word = dom.distinct and "UDT" or "Domain"
  local text = ('  <xsd:restriction base="%s"/>\n'):format(base.name)
  if base.complex then
    text = ('  <xsd:complexContent%s>\n    <xsd:extension base="%s"/>\n  </xsd:complexContent>\n'):format(
      base.mixed and ' mixed="true"' or "",
      base.name
    )
  end
  return {
    name = names(word, CATALOG, home, dom.name),
    text = text,
    complex = base.complex,
    mixed = base.mixed,
  }
end

-- What an array, a multiset or a row has: elements.
local function sequence(elements)
  return "  <xsd:sequence>\n" .. table.concat(elements) .. "  </xsd:sequence>\n"
end

-- A type by its name in SQL: { name, text, complex?, mixed? }, put into list with those it needs
-- (9.7); nil when it, or one it is made of, has no mapping (4.10.8).
function kind(declared, home, list)
  local key = tostring(declared) .. "\0" .. tostring(home)
  if list.by[key] ~= nil then
    return list.by[key] or nil
  end
  local x
  local of, max, word = T.collection_type(declared)
  local row = not of and T.row_type(declared)
  if of then
    local element = kind(of, home, list)
    local upto = max and format("%.0f", max) or "unbounded"
    x = element
      and {
        name = (word == "ARRAY" and (max and "Array_" .. upto or "Array") or "Multiset")
          .. "."
          .. element.name,
        complex = true,
        text = sequence({
          ('    <xsd:element name="element" type="%s" minOccurs="0" maxOccurs="%s" nillable="true"/>\n'):format(
            element.name,
            upto
          ),
        }),
      }
  elseif row then
    local fields = {} ---@type string[]|nil
    for i, t in ipairs(row.types) do
      local field = kind(t, home, list)
      fields = field and fields
      if fields then
        fields[i] = ('    <xsd:element name="%s" type="%s" %s/>\n'):format(
          name(row.names[i]),
          field.name,
          list.o.nulls and 'nillable="true"' or 'minOccurs="0"'
        )
      end
    end
    if fields then
      list.rows = (list.rows or 0) + 1
      x = { name = "Row." .. list.rows, complex = true, text = sequence(fields) }
    end
  else
    local dom = declared and require("flatql.domain").of_cast(list.session, declared, home)
    if dom and not dom.unnamed then
      x = user_defined(dom, list)
    elseif declared and T.affinity(declared) == "XML" then
      x = not declared:upper():find("SEQUENCE")
        and {
          name = "XML",
          complex = true,
          mixed = true,
          text = sequence({
            '    <xsd:any minOccurs="0" maxOccurs="unbounded" processContents="skip"/>\n',
          }),
        }
    else
      x = {}
      x.name, x.text = predefined(declared, list.o)
    end
  end
  list.by[key] = x or false
  if x and not list.named[x.name] then
    list.named[x.name] = true
    list[#list + 1] = x
  end
  return x or nil
end

local function type_list(session, o)
  return { session = session, o = o, by = {}, named = {} }
end

local function shown(x)
  local tag = x.complex and "xsd:complexType" or "xsd:simpleType"
  local mixed = x.mixed and ' mixed="true"' or ""
  return ('<%s name="%s"%s>\n%s</%s>\n\n'):format(tag, x.name, mixed, x.text, tag)
end

-- What is mapped -----------------------------------------------------------------------------

-- The columns that have a mapping, with their types; a warning for one without (9.11 GR 4).
local function visible(list, columns)
  local out = {}
  for i, c in ipairs(columns) do
    local t
    if c.distinct then
      t = user_defined(c.distinct, list)
    else
      t = kind(c.declared, c.home, list)
    end
    if t then
      if c.distinct and not list.named[t.name] then
        list.named[t.name] = true
        list[#list + 1] = t
      end
      out[#out + 1] = { at = i, name = name(c.name), type = t, notnull = c.notnull }
    else
      require("flatql.declare").notify(
        list.session,
        "warning",
        'column cannot be mapped to XML: "%s"',
        c.name
      )
    end
  end
  return out
end

-- The columns of a query, by its plan.
local function planned(session, plan)
  local describe = require("flatql.descriptor").describe
  local never = require("flatql.nullable").never
  local out = {}
  for i, title in ipairs(plan.names) do
    local d = plan.last and plan.last[i] and describe(session, plan.last[i]) or {}
    out[i] =
      { name = title, declared = d.declared, distinct = d.distinct, notnull = never(plan, i) }
  end
  return out
end

-- A text of its own has no parameters.
---@return any
local function no_parameter(e)
  E.raise("ERROR", "there is no parameter %s", e.name or ("$" .. tostring(e.n)))
end

-- A query of a text of its own, planned: it sees nothing of the statement that runs.
local function plan(session, text)
  local list = require("flatql.parser").parse(text)
  if #list ~= 1 or list[1].kind ~= "select" then
    E.raise("ERROR", "invalid query: it is no SELECT")
  end
  local ctes, trigger, body = session.ctes, session.trigger, session.routine_body
  session.ctes, session.trigger, session.routine_body = nil, nil, nil
  local ok, p = pcall(require("flatql.planner").select, session, list[1], no_parameter)
  session.ctes, session.trigger, session.routine_body = ctes, trigger, body
  if not ok then
    error(p, 0)
  end
  return p
end

local quote = require("flatql.catalog").quote_name

-- A table or a view: what is mapped of it, its rows only when asked for.
local function relation(session, schema, def, with_rows)
  local p = plan(session, ("SELECT * FROM %s.%s"):format(quote(schema), quote(def.name)))
  local columns = planned(session, p)
  local by = def.view and {} or def.by_name
  for _, c in ipairs(columns) do
    local own = def.columns and by[c.name:lower()] and def.columns[by[c.name:lower()]]
    if own then
      local dom = own.type and require("flatql.domain").of_cast(session, own.type, schema)
      c.declared, c.distinct, c.home = own.type or nil, nil, schema
      c.notnull = own.notnull or dom and dom.notnull or false
    end
  end
  return { name = def.name, schema = schema, columns = columns, rows = with_rows and p.run() }
end

local function find(session, text, with_rows)
  local parts = require("flatql.sequence").names(text)
  if #parts > 2 or not parts[1] then
    E.raise("ERROR", "invalid name syntax")
  end
  local schema, def = session.dbs:find(parts[2] and parts[1] or nil, parts[2] or parts[1])
  return relation(session, schema, def, with_rows)
end

-- The data (9.10) ----------------------------------------------------------------------------

-- The content of the element of a value that is not NULL (9.8).
local function content(v, o)
  if T.is_xml(v) then
    -- (what is in no namespace stays so inside of a default one)
    return write.write(require("flatql.xmlvalue").items(v), nil, o.targetns)
  elseif T.is_collection(v) or T.is_row(v) then
    if v.ty and v.ty.object then
      E.raise("ERROR", "a value of type %s cannot be mapped to XML", v.ty.title)
    end
    local out = {}
    for i = 1, v.n do
      local tag = v.ty and name(v.ty.names[i]) or "element"
      if v[i] ~= NULL then
        out[#out + 1] = ("<%s>%s</%s>"):format(tag, content(v[i], o), tag)
      elseif not v.ty or o.nulls then
        out[#out + 1] = ('<%s xsi:nil="true"/>'):format(tag)
      end
    end
    return table.concat(out)
  end
  return write.escape(map.text(v, o.hex))
end

-- The start of an element that no other is around. schema: whether a schema is in the result.
local function root(tag, o, schema)
  local out = { "<", tag, ' xmlns:xsi="', map.XSI_NS, '"' }
  local ns = write.escape_attribute(o.targetns)
  if ns ~= "" then
    out[#out + 1] = (' xmlns="%s"'):format(ns)
  end
  if schema and ns ~= "" then
    out[#out + 1] = (' xsi:schemaLocation="%s #"'):format(ns)
  elseif schema then
    out[#out + 1] = ' xsi:noNamespaceSchemaLocation="#"'
  end
  out[#out + 1] = ">\n"
  return table.concat(out)
end

-- A table's elements, into out. inner: they are in the one of a schema.
local function data(out, x, o, schema, inner)
  local function start(tag)
    return inner and "<" .. tag .. ">\n" or root(tag, o, schema)
  end
  local tag = x.name and name(x.name) or o.forest and "row" or "table"
  if not o.forest then
    out[#out + 1] = start(tag) .. "\n"
  end
  if schema then
    out[#out + 1] = schema .. "\n\n"
  end
  schema = nil
  for _, row in ipairs(x.rows) do
    out[#out + 1] = o.forest and start(tag) or "<row>\n"
    for _, c in ipairs(x.visible) do
      local v = row[c.at]
      if v ~= NULL then
        out[#out + 1] = ("  <%s>%s</%s>\n"):format(c.name, content(v, o), c.name)
      elseif o.nulls then
        out[#out + 1] = ('  <%s xsi:nil="true"/>\n'):format(c.name)
      end
    end
    out[#out + 1] = o.forest and "</" .. tag .. ">\n\n" or "</row>\n\n"
  end
  if not o.forest then
    out[#out + 1] = "</" .. tag .. ">\n"
  end
end

-- The element of a schema (9.13) or, with each of its schemas inside, of the catalog (9.16).
local function outer_data(out, title, inside, one, o, schema, inner)
  local tag = name(title)
  out[#out + 1] = (inner and "<" .. tag .. ">\n" or root(tag, o, schema)) .. "\n"
  if schema then
    out[#out + 1] = schema .. "\n\n"
  end
  for _, x in ipairs(inside) do
    one(out, x, o, nil, true)
    out[#out + 1] = "\n"
  end
  out[#out + 1] = "</" .. tag .. ">\n"
end

local function schema_data(out, unit, o, schema, inner)
  outer_data(out, unit.name, unit.tables, data, o, schema, inner)
end

local function catalog_data(out, units, o, schema)
  outer_data(out, CATALOG, units, schema_data, o, schema)
end

-- The schema (9.9, 9.11) -----------------------------------------------------------------------

local function schema_start(o)
  local ns = write.escape_attribute(o.targetns)
  local out = '<xsd:schema\n    xmlns:xsd="' .. map.XSD_NS .. '"'
  if ns ~= "" then
    out = out
      .. ('\n    targetNamespace="%s"\n    xmlns="%s"\n    elementFormDefault="qualified"'):format(
        ns,
        ns
      )
  end
  return out .. ">\n\n"
end

-- The types of a table's rows, and of the table when it is one element (9.9); the name of the type
-- its element has.
local function table_types(out, x, o)
  local function own(word)
    return x.name and names(word, CATALOG, x.schema, x.name) or word
  end
  local row, whole = own("RowType"), own("TableType")
  out[#out + 1] = ('<xsd:complexType name="%s">\n  <xsd:sequence>\n'):format(row)
  for _, c in ipairs(x.visible) do
    local nulls = c.notnull and "" or o.nulls and ' nillable="true"' or ' minOccurs="0"'
    out[#out + 1] = ('    <xsd:element name="%s" type="%s"%s></xsd:element>\n'):format(
      c.name,
      c.type.name,
      nulls
    )
  end
  out[#out + 1] = "  </xsd:sequence>\n</xsd:complexType>\n\n"
  if o.forest then
    return row
  end
  out[#out + 1] = ('<xsd:complexType name="%s">\n  <xsd:sequence>\n'):format(whole)
  out[#out + 1] = ('    <xsd:element name="row" type="%s"'):format(row)
  out[#out + 1] =
    ' minOccurs="0" maxOccurs="unbounded"/>\n  </xsd:sequence>\n</xsd:complexType>\n\n'
  return whole
end

-- The types of a schema and of what it has (9.12), or of the catalog (9.15): one is that of a
-- thing inside, repeated how often an element of one is there.
local function outer_types(out, whole, inside, one, o, model, repeated)
  local elements = {}
  for i, x in ipairs(inside) do
    local of = one(out, x, o)
    elements[i] = ('    <xsd:element name="%s" type="%s"%s/>\n'):format(name(x.name), of, repeated)
  end
  out[#out + 1] = ('<xsd:complexType name="%s">\n  <xsd:%s>\n'):format(whole, model)
  out[#out + 1] = table.concat(elements)
  out[#out + 1] = ("  </xsd:%s>\n</xsd:complexType>\n\n"):format(model)
  return whole
end

local function schema_types(out, unit, o)
  local model = o.forest and "sequence" or "all"
  local repeated = o.forest and ' minOccurs="0" maxOccurs="unbounded"' or ""
  local whole = names("SchemaType", CATALOG, unit.name)
  return outer_types(out, whole, unit.tables, table_types, o, model, repeated)
end

local function catalog_types(out, units, o)
  return outer_types(out, names("CatalogType", CATALOG), units, schema_types, o, "all", "")
end

-- A schema document: the types of the columns, those of x by types, and x's element.
local function document(tag, x, types, list, o)
  local out = { schema_start(o) }
  for _, t in ipairs(list) do
    out[#out + 1] = shown(t)
  end
  local of = types(out, x, o)
  out[#out + 1] = ('<xsd:element name="%s" type="%s"/>\n\n</xsd:schema>'):format(tag, of)
  return table.concat(out)
end

-- The functions --------------------------------------------------------------------------------

-- What each gives: the data, the schema, or the data with the schema in it.
local WHAT = {
  [""] = { data = true },
  schema = { schema = true },
  _and_xmlschema = { data = true, schema = true },
}

-- The schemas, or the one of a name, with the tables that have a column to map (4.10.8).
local function units(session, only, list, with_rows)
  local out = {}
  for _, s in ipairs(require("flatql.infoschema").contents(session.dbs, only)) do
    local unit = { name = s.schema, tables = {} }
    for _, def in ipairs(s.tables) do
      local x = relation(session, s.schema, def, with_rows)
      x.visible = visible(list, x.columns)
      if #x.visible > 0 then
        unit.tables[#unit.tables + 1] = x
      end
    end
    out[#out + 1] = unit
  end
  return out
end

-- What each function maps, by the word it begins with: read(session, args, with_rows, list)
-- gives it, name its element; data and types write it.
local SOURCES = {
  table = { nargs = 4, data = data, types = table_types },
  query = { nargs = 4, data = data, types = table_types },
  cursor = { nargs = 4, data = data, types = table_types },
  schema = { nargs = 4, data = schema_data, types = schema_types },
  database = { nargs = 3, data = catalog_data, types = catalog_types },
}

local function one_table(x, list, o)
  x.visible = visible(list, x.columns)
  return x, x.name and name(x.name) or o.forest and "row" or "table"
end

function SOURCES.table.read(session, args, with_rows, list, o)
  return one_table(find(session, args[1], with_rows), list, o)
end

function SOURCES.query.read(session, args, with_rows, list, o)
  local p = plan(session, args[1])
  local x = { columns = planned(session, p), rows = with_rows and p.run() }
  return one_table(x, list, o)
end

function SOURCES.cursor.read(session, args, with_rows, list, o)
  local cursor = require("flatql.cursor")
  local p = cursor.result(session, args[1])
  local s = { name = args[1], dir = "forward", count = args.count }
  local rows = with_rows and cursor.fetch(session, s, no_parameter).rows
  return one_table({ columns = planned(session, p), rows = rows }, list, o)
end

function SOURCES.schema.read(session, args, with_rows, list)
  local schema = session.dbs:database(args[1])
  if not schema then
    E.raise("ERROR", 'schema "%s" does not exist', args[1])
  end
  return units(session, schema, list, with_rows)[1], name(schema)
end

function SOURCES.database.read(session, _, with_rows, list)
  local out = {}
  for _, unit in ipairs(units(session, nil, list, with_rows)) do
    out[#out + 1] = #unit.tables > 0 and unit or nil
  end
  return out, name(CATALOG)
end

local function text(v, what)
  if type(v) ~= "string" then
    E.raise("ERROR", "the %s must be a character string", what)
  end
  return v
end

local function truth(v, what)
  if type(v) == "boolean" then
    return v
  elseif v == 0 or v == 1 then
    return v == 1 -- (a comparison's)
  end
  E.raise("ERROR", "the argument %s must be a boolean", what)
end

-- table_to_xml(t, nulls, tableforest, targetns) and the others.
local function mapped(session, source, what, args, hex)
  local n = #args
  local o = {
    nulls = truth(args[n - 2], "nulls"),
    forest = truth(args[n - 1], "tableforest"),
    targetns = text(args[n], "target namespace"),
    hex = hex,
  }
  if source ~= "database" then
    text(args[1], source == "query" and "query" or source .. "'s name")
  end
  if source == "cursor" and what.data then
    args.count = args[2]
    if type(args.count) ~= "number" or args.count % 1 ~= 0 then
      E.raise("ERROR", "the argument count must be an integer")
    end
  end
  local list = type_list(session, o)
  local s = SOURCES[source]
  local x, tag = s.read(session, args, what.data, list, o)
  local schema = what.schema and document(tag, x, s.types, list, o)
  if not what.data then
    return schema
  end
  local out = {}
  s.data(out, x, o, schema or nil)
  return table.concat(out)
end

---The functions, by name: { nargs, fn(session, args, hex) }, fn giving a text.
M.FUNCTIONS = {}
for source, s in pairs(SOURCES) do
  for word, what in pairs(WHAT) do
    if not (source == "cursor" and what.data and what.schema) then -- (PostgreSQL has none)
      M.FUNCTIONS[source .. "_to_xml" .. word] = {
        nargs = s.nargs + (source == "cursor" and what.data and 1 or 0),
        fn = function(session, args, hex)
          return mapped(session, source, what, args, hex)
        end,
      }
    end
  end
end

return M
