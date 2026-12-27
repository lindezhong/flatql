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
  local doc
  for i = from, to do
    if list[i] ~= NULL then
      doc = doc or new_doc()
      map.append(doc, doc, list[i], {})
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
  for i = from, to do
    if list[i] ~= NULL then
      map.append(doc, e, list[i], o)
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
