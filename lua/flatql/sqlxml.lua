-- The functions of SQL/XML (9075-14), whose syntax parsexml.lua reads: calls with std and opts, as
-- sqljson.lua's.
local E = require("flatql.error")
local T = require("flatql.types")
local map = require("flatql.xmlmap")
local parse = require("flatql.xmlparse")
local values = require("flatql.xmlvalue")
local write = require("flatql.xmlwrite")

local M = {}

local NULL = T.NULL
local unpack = rawget(_G, "unpack") or rawget(table, "unpack") -- 5.1 / 5.2+

-- What a function takes that must be XML.
local function xml(v, what)
  if not T.is_xml(v) then
    E.raise("ERROR", "argument of %s must be type xml, not type %s", what, T.type_name(v))
  end
  return v
end

-- XMLPARSE({DOCUMENT | CONTENT} x [{PRESERVE | STRIP} WHITESPACE]) (6.16)
M.xmlparse = {
  name = "xmlparse",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  affinity = "xml",
  fn = function(ctx, x)
    local o = ctx.opts
    if T.is_blob(x) then
      x = parse.decode(x.s)
      if not x then
        E.raise(
          "ERROR",
          o.document and "invalid XML document: %s" or "invalid XML content: %s",
          "its bytes are not of its encoding, or that is not known"
        )
      end
    elseif type(x) ~= "string" then
      E.raise("ERROR", "argument of XMLPARSE must be type text, not type %s", T.type_name(x))
    end
    return values.of_text(x, o)
  end,
}

local function new_doc()
  return { kind = "document", children = {} }
end

-- The result of a function: a document node, or its children as a sequence, RETURNING SEQUENCE.
local function result(doc, o)
  if not o.sequence then
    return values.of_tree(doc)
  end
  for _, c in ipairs(doc.children) do
    c.parent = nil
  end
  return values.of_items(doc.children)
end

---The values list[from..to] one after the other (10.14): NULLs are left out, NULL when there are
---only such. sequence: RETURNING SEQUENCE.
function M.concat(list, from, to, sequence)
  if sequence then
    local items
    for i = from, to do
      if list[i] ~= NULL then
        items = items or {}
        for _, x in ipairs(values.items(list[i])) do
          items[#items + 1] = x
        end
      end
    end
    return items and values.of_items(items) or NULL
  end
  local doc, before
  for i = from, to do
    if list[i] ~= NULL then
      doc = doc or new_doc()
      before = map.append(doc, doc, list[i], {}, before)
    end
  end
  return doc and values.of_tree(doc) or NULL
end

-- An element with the values list[from..to] as its content (10.13), added to doc; whether the
-- result is NULL instead. name: { prefix, local name, uri }; option: the XML content option.
local function construct(doc, name, attrs, list, from, to, option, o)
  local all_null = to >= from
  for i = from, to do
    all_null = all_null and list[i] == NULL
  end
  if all_null and (option == "null" or option == "absent") then
    return option == "null"
  end
  local e = map.element(doc, name[2], name[1], name[3])
  for _, a in ipairs(attrs or {}) do
    a.parent = e
    e.attrs[#e.attrs + 1] = a
  end
  local before
  for i = from, to do
    if list[i] ~= NULL then
      before = map.append(doc, e, list[i], o, before)
    end
  end
  local nilled = option == "nil" and all_null
  if option == "nil on no content" then
    nilled = true
    for _, c in ipairs(e.children) do
      nilled = nilled and c.kind ~= "element" and c.kind ~= "text"
    end
  end
  if nilled then
    map.nilled(e)
  end
  doc.children[#doc.children + 1] = e
  return false
end

-- What XMLATTRIBUTES and XMLFOREST take: a value without AS is a column, whose name it has (6.14
-- SR 3 d, 6.15 SR 2 c); args: the compiled values. No two attributes may have one name.
local function named(e, args)
  local o, names, seen = e.opts, {}, {}
  for i = 1, o.n do
    local name = o.names[i] or { nil, map.name(args[i].name or e.args[i].name, true) }
    names[i] = name
    if o.attributes then
      local key = (name[3] or "") .. "\0" .. name[2]
      if seen[key] then
        E.raise("ERROR", 'XML attribute name "%s" appears more than once', name[2])
      end
      seen[key] = true
      if args[i].aff == "xml" then
        E.raise("ERROR", "argument of XMLATTRIBUTES must not be type xml")
      end
    end
  end
  return setmetatable({ names = names }, { __index = o })
end

-- XMLELEMENT(NAME n [, XMLATTRIBUTES(...)] [, content ...] [OPTION ...]) (6.14): args are the
-- attributes' values (opts.n), then the contents.
M.xmlelement = {
  name = "xmlelement",
  nargs = -1,
  deterministic = true,
  trusted = true,
  affinity = "xml",
  plan = named,
  fn = function(ctx, ...)
    local o, list, attrs = ctx.opts, { ... }, {}
    local doc = new_doc()
    for i = 1, o.n do
      local v, name = list[i], o.names[i]
      if v ~= NULL then
        if T.is_xml(v) or T.is_collection(v) or T.is_row(v) then
          E.raise("ERROR", "argument of XMLATTRIBUTES must not be type %s", T.type_name(v))
        end
        attrs[#attrs + 1] = {
          kind = "attribute",
          name = name[2],
          prefix = name[1],
          uri = name[3],
          value = map.text(v, o.hex),
        }
        if attrs[#attrs].value:find("[\1-\8\11\12\14-\31]") then
          doc.version = "1.1"
        end
      end
    end
    local null = construct(doc, o.name, attrs, list, o.n + 1, select("#", ...), o.option, o)
    return null and NULL or result(doc, o)
  end,
}

-- XMLFOREST(x [AS n], ... [OPTION ...]) (6.15): an element of each value.
M.xmlforest = {
  name = "xmlforest",
  nargs = -1,
  deterministic = true,
  trusted = true,
  affinity = "xml",
  plan = named,
  fn = function(ctx, ...)
    local o, list = ctx.opts, { ... }
    local doc, some = new_doc(), false
    for i = 1, o.n do
      some = not construct(doc, o.names[i], nil, list, i, i, o.option or "null", o) or some
    end
    return some and result(doc, o) or NULL
  end,
}

-- XMLCONCAT(x, ...) (6.12)
M.xmlconcat = {
  name = "xmlconcat",
  nargs = -1,
  deterministic = true,
  trusted = true,
  affinity = "xml",
  fn = function(ctx, ...)
    local list, n = { ... }, select("#", ...)
    for i = 1, n do
      if list[i] ~= NULL then
        xml(list[i], "XMLCONCAT")
      end
    end
    return M.concat(list, 1, n, ctx.opts.sequence)
  end,
}

-- XMLDOCUMENT(x) (6.13): a document node with x in it, which a value of content is.
M.xmldocument = {
  name = "xmldocument",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  affinity = "xml",
  fn = function(_, x)
    return values.is_content(xml(x, "XMLDOCUMENT")) and x or values.of_tree(values.tree(x))
  end,
}

-- A value of one node.
local function single(node, o)
  local doc = new_doc()
  doc.children[1], node.parent = node, doc
  doc.version = node.value:find("[\1-\8\11\12\14-\31]") and "1.1" or nil
  return result(doc, o)
end

local function characters(x, what)
  if type(x) ~= "string" then
    E.raise("ERROR", "argument of %s must be type text, not type %s", what, T.type_name(x))
  end
  return map.text(x)
end

-- XMLCOMMENT(x) (6.11)
M.xmlcomment = {
  name = "xmlcomment",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  affinity = "xml",
  fn = function(ctx, x)
    x = characters(x, "XMLCOMMENT")
    if x:find("--", 1, true) or x:sub(-1) == "-" then
      E.raise("ERROR", "invalid XML comment")
    end
    return single({ kind = "comment", value = x }, ctx.opts)
  end,
}

-- XMLPI(NAME n [, x]) (6.17)
M.xmlpi = {
  name = "xmlpi",
  nargs = -1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  affinity = "xml",
  fn = function(ctx, x)
    x = x and characters(x, "XMLPI") or ""
    if x:find("?>", 1, true) then
      E.raise("ERROR", 'invalid XML processing instruction: it cannot have "?>" in it')
    end
    local value = x:match("^[ \t\r\n]*(.*)$")
    return single({ kind = "pi", name = ctx.opts.name, value = value }, ctx.opts)
  end,
}

-- XMLTEXT(x) (6.19)
M.xmltext = {
  name = "xmltext",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  affinity = "xml",
  fn = function(ctx, x)
    x = characters(x, "XMLTEXT")
    if x == "" and not ctx.opts.sequence then
      return values.of_tree(new_doc())
    end
    return single({ kind = "text", value = x }, ctx.opts)
  end,
}

-- The declaration a text begins with, and the rest.
local function split(s)
  local d, after = parse.declaration(s, true)
  return d or nil, d and s:sub(after) or s
end

-- XMLSERIALIZE([DOCUMENT | CONTENT] x AS type [ENCODING e] [WITH [NO] BOM] [VERSION v]
-- [{INCLUDING | EXCLUDING} XMLDECLARATION] [[NO] INDENT]) (6.8, 10.15): the text, which a CAST
-- then makes a value of the type; binary: its bytes.
M.xmlserialize = {
  name = "xmlserialize",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(ctx, x)
    local o = ctx.opts
    xml(x, "XMLSERIALIZE")
    if o.document and not values.is_document(x) then
      E.raise("ERROR", "not an XML document")
    end
    if not values.is_content(x) then
      x = values.of_tree(values.tree(x))
    end
    local decl, text = split(x.s)
    local version = o.version or decl and decl.version == "1.1" and "1.1" or "1.0"
    if o.indent then
      text = write.write({ write.unspaced(values.tree(x)) }, true)
    end
    if o.version == "1.0" and values.tree(x).version == "1.1" and text:find("&#%d+;") then
      local ok = pcall(parse.parse, text, {})
      if not ok then
        E.raise("ERROR", "XQuery serialization error: XML 1.0 has not all of its characters")
      end
    end
    local enc = o.binary and write.ENCODINGS[o.encoding or "UTF8"]
    local declared = o.declaration
    if declared == nil then
      -- as it was; needed where what reads it would take another version or encoding
      local own = decl ~= nil and (not enc or decl.version == "1.1" or decl.standalone ~= nil)
      local foreign = enc and enc.name:sub(1, 3) ~= "UTF" or false
      declared = own or version ~= "1.0" or (foreign and o.document == true)
    end
    if declared then
      local parts = { ('<?xml version="%s"'):format(version) }
      if enc then
        parts[#parts + 1] = (' encoding="%s"'):format(enc.name)
      end
      if decl and decl.standalone then
        parts[#parts + 1] = (' standalone="%s"'):format(decl.standalone)
      end
      local kept = not enc and not o.version and not o.indent and decl
      text = (kept and x.s:sub(1, #x.s - #text) or table.concat(parts) .. "?>") .. text
    end
    if not enc then
      return o.bom and "\239\187\191" .. text or text
    end
    local bom = o.bom
    if bom == nil then
      bom = enc.always
    end
    return T.blob((bom and enc.bom or "") .. enc.encode(text))
  end,
}

-- An expression with what it is passed (6.18): ready to be evaluated.
local function planned(e, args)
  local o = e.opts
  for i, how in ipairs(o.passed) do
    if how.how and args[i].aff and args[i].aff ~= "xml" then
      E.raise("ERROR", "BY REF and BY VALUE are only for a value of type xml")
    end
  end
  local query = require("flatql.xqueryrun").prepare(o.query, o)
  return setmetatable({ run = query }, { __index = o })
end

-- The items a value is passed as (6.18 GR 1): BY VALUE they are copies, of which there is only
-- need where the expression could tell, or go up from one.
local function passed(v, how, query, o)
  if not T.is_xml(v) then
    if how.how then
      E.raise("ERROR", "BY REF and BY VALUE are only for a value of type xml")
    end
    local x = require("flatql.xmlatomic").of_sql(v, o.hex)
    if not x then
      E.raise(
        "ERROR",
        "a value of type %s cannot be passed to an XQuery expression",
        T.type_name(v)
      )
    end
    return { x }
  end
  local items = values.items(v)
  if how.ref then
    return items
  end
  local out = items
  for i, x in ipairs(items) do
    if x.kind ~= "atomic" and (query.identity or x.parent) then
      if out == items then
        out = { unpack(items) }
      end
      out[i] = map.detached(x)
    end
  end
  return out
end

-- What an expression gives of the values passed to it; nil when its context item is NULL.
local function evaluated(ctx, list)
  local o = ctx.opts
  local query = o.run
  local env, item = {}, nil
  for i, how in ipairs(o.passed) do
    local v = list[i]
    if how.name then
      env[query.vars[how.name]] = v == NULL and {} or passed(v, how, query, o)
    elseif v == NULL then
      return nil
    else
      local items = passed(v, how, query, o)
      if items[2] then
        E.raise("ERROR", "invalid XQuery context item: a sequence of %d items", #items)
      end
      item = items[1]
    end
  end
  return query.run(env, item, { now = ctx.now, not_pure = ctx.not_pure })
end

-- XMLEXISTS(query [PASSING ...]) (8.4)
M.xmlexists = {
  name = "xmlexists",
  nargs = -1,
  clock = true,
  trusted = true,
  plan = planned,
  fn = function(ctx, ...)
    local items = evaluated(ctx, { ... })
    return items and (items[1] and 1 or 0) or NULL
  end,
}

-- Items that are in no other node, and are others than the ones given (10.18).
local function copied(items)
  local out = {}
  for i, x in ipairs(items) do
    out[i] = x.kind == "atomic" and x or map.detached(x)
  end
  return out
end

-- XMLQUERY(query [PASSING ...] RETURNING ... {NULL | EMPTY} ON EMPTY) (6.18)
M.xmlquery = {
  name = "xmlquery",
  nargs = -1,
  clock = true,
  trusted = true,
  affinity = "xml",
  plan = planned,
  fn = function(ctx, ...)
    local o = ctx.opts
    local items = evaluated(ctx, { ... })
    if not items or o.null and not items[1] then
      return NULL
    elseif not o.sequence then
      return values.of_tree(values.document(items))
    end
    return values.of_items(o.by_ref and items or copied(items))
  end,
}

---A value passed BY REF or BY VALUE to a target of type XML.
---@param v any
---@param how "ref"|"value"
---@return any
function M.passed_by(v, how)
  if v == NULL then
    return v
  elseif not T.is_xml(v) then
    E.raise("ERROR", "BY REF and BY VALUE are only for a value of type xml")
  end
  return how == "ref" and v or values.of_items(copied(values.items(v)))
end

-- CAST(x AS XML... BY {REF | VALUE}), and a parameter or a result BY VALUE: x, or a copy of it.
M.xmlpass = {
  name = "xmlpass",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  affinity = "xml",
  fn = function(ctx, x)
    return M.passed_by(x, ctx.opts.by_ref and "ref" or "value")
  end,
}

-- XMLCAST(x AS type) (6.6) ------------------------------------------------------------------

-- The type of atomic values an SQL type's are (6.6 SR 15, 9.5).
local XS = {
  TEXT = "string",
  JSON = "string",
  DECIMAL = "decimal",
  DECFLOAT = "decimal",
  INTEGER = "integer",
  REAL = "double",
  DATE = "date",
  TIME = "time",
  TIMETZ = "time",
  TIMESTAMP = "dateTime",
  TIMESTAMPTZ = "dateTime",
  INTERVAL = "duration",
  BOOLEAN = "boolean",
}

local function cast_plan(e, args, cx)
  local o = e.opts
  local name, base = o.type, o.type
  local dom = cx.session
    and cx.session.dbs
    and require("flatql.domain").of_cast(cx.session, name, e.home or cx.home)
  while dom do
    base = dom.base
    if dom.ty then
      E.raise("ERROR", "XMLCAST cannot give a value of type %s", name)
    end
    dom = require("flatql.domain").of_cast(cx.session, base, e.home or cx.home)
  end
  local aff = T.affinity(base)
  local x, a = args[1], e.args[1]
  local null = a.kind == "literal" and a.value == NULL
  if T.collection_type(base) or T.row_type(base) or T.ref_type(base) then
    E.raise("ERROR", "XMLCAST cannot give a value of type %s", name)
  elseif aff ~= "XML" and (null or x.aff and x.aff ~= "xml") then
    E.raise("ERROR", "XMLCAST is from or to a value of type xml")
  elseif o.how and (aff ~= "XML" or x.aff and x.aff ~= "xml") then
    E.raise("ERROR", "BY REF and BY VALUE are only for a value of type xml")
  end
  local xs = aff == "BLOB" and (o.hex and "hexBinary" or "base64Binary") or XS[aff] or "string"
  local fields = aff == "INTERVAL" and base:upper()
  if fields and fields:find("DAY") or fields and fields:find("SECOND") then
    xs = "dayTimeDuration"
  elseif fields and (fields:find("YEAR") or fields:find("MONTH")) then
    xs = "yearMonthDuration"
  end
  return {
    name = name,
    aff = aff,
    xs = xs,
    document = aff == "XML" and base:upper():find("DOCUMENT") ~= nil,
    param = x.param,
    copy = o.how == "value",
    hex = o.hex,
    sequence = aff == "XML" and base:upper():find("SEQUENCE") ~= nil,
  }
end

-- An atomic value as SQL's (6.6 GR 4 i).
local function to_sql(x, aff)
  local v = x.v
  if x.type == "boolean" then
    return v
  elseif x.type == "double" then
    if v ~= v or v == math.huge or v == -math.huge then
      E.raise("ERROR", "numeric value out of range: %s", require("flatql.xmlatomic").text(x))
    end
    return T.real(v)
  elseif type(v) == "string" then
    return aff == "BLOB" and T.blob(v) or v
  elseif x.type:find("Duration$") or x.type == "duration" then
    local dt = require("flatql.datetime")
    local days = v.us - math.fmod(v.us, dt.US_DAY)
    return dt.interval(v.m, days / dt.US_DAY, v.us - days)
  elseif x.type == "decimal" or x.type == "integer" then
    return T.cast(require("flatql.xmlatomic").text(x), "DECIMAL")
  end
  -- a date or a time without a zone is the one in UTC, one of a type with a zone in UTC
  local run = require("flatql.xqueryrun")
  local zoned = aff == "TIMESTAMPTZ" or aff == "TIMETZ"
  if not zoned and v.tz then
    x = run.in_zone(run.in_zone(x, 0), nil)
  elseif zoned and not v.tz then
    x = run.in_zone(x, 0)
  end
  if require("flatql.datetime").civil(x.v.d) <= 0 then
    E.raise("ERROR", "invalid datetime format: %s", require("flatql.xmlatomic").text(x))
  end
  return T.cast(require("flatql.xmlatomic").text(x), aff)
end

M.xmlcast = {
  name = "xmlcast",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  plan = cast_plan,
  fn = function(ctx, x)
    local o = ctx.opts
    if o.aff == "XML" then
      if o.copy and T.is_xml(x) then
        return values.of_items(copied(values.items(x)))
      elseif T.is_xml(x) or o.param then
        return x
      elseif T.is_collection(x) or T.is_row(x) then
        E.raise("ERROR", "XMLCAST cannot take a value of type %s", T.type_name(x))
      elseif o.document then
        E.raise("ERROR", "XMLCAST to %s is of a value of type xml", o.name)
      elseif o.sequence then
        return values.of_items({ require("flatql.xmlatomic").of_sql(x, o.hex) })
      end
      local doc = new_doc()
      map.append(doc, doc, x, o)
      return values.of_tree(doc)
    elseif not T.is_xml(x) then
      if o.param then
        return x -- (a parameter is of the type it is cast to, SR 10 a)
      end
      E.raise("ERROR", "XMLCAST is from or to a value of type xml")
    end
    local run = require("flatql.xqueryrun")
    local items = {}
    for _, item in ipairs(values.items(x)) do
      for _, c in ipairs(item.kind == "document" and item.children or { item }) do
        items[#items + 1] = c
      end
    end
    items = run.atomize(items)
    if not items[1] then
      return NULL
    elseif items[2] then
      run.err("XPTY0004", "XMLCAST takes one value, not %d", #items)
    end
    return to_sql(run.cast(items[1], o.xs), o.aff)
  end,
}

---The rows of XMLTABLE (7.1): one for each item the rows' query gives, a column's value what its
---own gives with that item as its context, by XMLCAST; its default when that is nothing.
---@param from table FROM's term, whose json_table is what parsexml.lua read
---@param fs function[] its arguments: PASSING's values, the columns' defaults
---@param convs table[] the columns' types
---@param cx table
---@return fun(row: table): table[] rows for a row of FROM
function M.xmltable(from, fs, convs, cx)
  local spec, prepare = from.json_table, require("flatql.xqueryrun").prepare
  local clock = cx.session and require("flatql.planner").now(cx.session)
  local ctx =
    { opts = setmetatable({ run = prepare(spec.xml.query, spec.xml) }, { __index = spec.xml }) }
  ctx.now = clock
  local columns = {}
  for i, c in ipairs(spec.columns) do
    if c.query then
      local e = { opts = { type = c.type, hex = c.query.hex }, args = { {} }, home = from.home }
      columns[i] = {
        run = prepare(c.query.query, c.query).run,
        cast = { opts = cast_plan(e, { { aff = "xml" } }, cx) },
      }
    end
  end

  -- A column's value for an item: XMLCAST(XMLQUERY(path PASSING BY REF item ...) AS type).
  local function value(i, item, row)
    local c, conv, x = spec.columns[i], convs[i], columns[i]
    local items = x.run({}, item, { now = clock })
    local v
    if not items[1] then
      v = c.default and fs[c.default](row) or NULL
    elseif c.how then
      v = values.of_items(c.how == "ref" and items or copied(items))
    else
      -- In a document texts next to each other are one; an attribute is in none.
      local one = x.cast.opts.aff ~= "XML" and (not items[2] or items[1].kind == "attribute")
      v = one and values.of_items(items) or values.of_tree(values.document(items))
      v = M.xmlcast.fn(x.cast, v)
    end
    v = conv.finish(v)
    if v == NULL and c.notnull then
      E.raise("ERROR", 'null is not allowed in column "%s"', c.name)
    end
    return v
  end

  return function(row)
    local list, rows = {}, {}
    for i = 1, spec.n do
      list[i] = fs[i](row)
    end
    for n, item in ipairs(evaluated(ctx, list) or {}) do
      local out = {}
      for i in ipairs(spec.columns) do
        if columns[i] then
          out[i] = value(i, item, row)
        else
          out[i] = n
        end
      end
      rows[n] = out
    end
    return rows
  end
end

-- table_to_xml() and the others: they read the database as it is when they run.
for name, d in pairs(require("flatql.xmltables").FUNCTIONS) do
  M[name] = {
    name = name,
    nargs = d.nargs,
    trusted = true,
    affinity = "xml",
    plan = function(e, _, cx)
      return { hex = e.opts.hex, session = cx.session }
    end,
    fn = function(ctx, ...)
      local args = { ... }
      for i = 1, d.nargs do
        if args[i] == NULL then
          return NULL
        end
      end
      return values.of_text(d.fn(ctx.opts.session, args, ctx.opts.hex))
    end,
  }
end

-- XMLVALIDATE({DOCUMENT | CONTENT | SEQUENCE} x [ACCORDING TO XMLSCHEMA ...]) (6.20). It reads the
-- catalog: a statement is planned again after a change of it.
M.xmlvalidate = {
  name = "xmlvalidate",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  affinity = "xml",
  plan = function(e, _, cx)
    return require("flatql.xmlvalid").plan(cx.session, e.opts, e.home or cx.home)
  end,
  fn = function(ctx, x)
    return require("flatql.xmlvalid").validate(ctx.opts, xml(x, "XMLVALIDATE"))
  end,
}

-- x IS [NOT] VALID {DOCUMENT | CONTENT | SEQUENCE} [ACCORDING TO XMLSCHEMA ...] (8.5): unknown when
-- no schema is found.
M.is_valid = {
  name = "is valid",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  plan = M.xmlvalidate.plan,
  fn = function(ctx, x)
    local yes = require("flatql.xmlvalid").is_valid(ctx.opts, xml(x, "IS VALID"))
    if yes == nil then
      return NULL
    end
    return yes ~= (ctx.opts.negated == true) and 1 or 0
  end,
}

-- x IS [NOT] CONTENT (8.2)
M.is_content = {
  name = "is content",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(ctx, x)
    local yes = values.is_content(xml(x, "IS CONTENT"))
    return yes ~= (ctx.opts.negated == true) and 1 or 0
  end,
}

-- x IS [NOT] DOCUMENT (8.3)
M.is_document = {
  name = "is document",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(ctx, x)
    local yes = values.is_document(xml(x, "IS DOCUMENT"))
    return yes ~= (ctx.opts.negated == true) and 1 or 0
  end,
}

return M
