-- The syntax of SQL/XML (ISO/IEC 9075-14), for parser.lua, whose helpers it gets as p: call nodes
-- with std and opts, as sqlxml.lua describes them. Made at the first use (parser.lua
-- later_parsers).
local T = require("flatql.types")
local map = require("flatql.xmlmap")
local names = require("flatql.xmlparse")
local write = require("flatql.xmlwrite")

local M = {}

-- The words that end a type's name in XMLSERIALIZE.
local AFTER_TYPE = {}
for w in ("ENCODING VERSION INCLUDING EXCLUDING INDENT NO WITH"):gmatch("%S+") do
  AFTER_TYPE[w] = true
end

local function copy(t)
  local c = {}
  for k, v in pairs(t) do
    c[k] = v
  end
  return c
end

local HEX = " hex" -- (where a scope has whether XMLBINARY is HEX: no prefix)

function M.new(p)
  local is_kw, is_word, is_op = p.is_kw, p.is_word, p.is_op
  local accept_kw, accept_word, accept_op = p.accept_kw, p.accept_word, p.accept_op
  local expect_kw, expect_word, expect_op = p.expect_kw, p.expect_word, p.expect_op
  local advance, peek, parse_expr = p.advance, p.peek, p.parse_expr

  local P = {}

  local function node(fname, args, std, o, t)
    return {
      kind = "call",
      name = fname,
      args = args,
      distinct = false,
      star = false,
      std = std,
      opts = o,
      syntax = true,
      line = t.line,
      col = t.col,
    }
  end

  local function type_ends()
    local t = peek()
    return not t.quoted and AFTER_TYPE[t.value:upper()] or false
  end

  -- A string literal's text.
  local function text()
    local t = peek()
    if t.type ~= "string" then
      p.syntax()
    end
    advance(1)
    return t.value, t
  end

  -- An XML value; a text is made one (PostgreSQL's).
  local function xml_arg()
    local t, x = peek(), parse_expr()
    if x.kind ~= "literal" or type(x.value) ~= "string" then
      return x
    end
    p.nonstd("a text where XML is wanted")
    return { kind = "cast", expr = x, type = "XML", line = t.line, col = t.col }
  end

  local parse = {}

  -- XMLPARSE(DOCUMENT | CONTENT x [PRESERVE | STRIP WHITESPACE]
  function parse.xmlparse(fname, t)
    local o = {}
    if accept_word("DOCUMENT") then
      o.document = true
    else
      expect_word("CONTENT")
    end
    local x = parse_expr()
    if is_word("WHITESPACE", 1) and (is_word("PRESERVE") or is_word("STRIP")) then
      o.strip = is_word("STRIP") or nil
      advance(2)
    else
      p.nonstd("XMLPARSE without PRESERVE or STRIP WHITESPACE")
    end
    return node(fname, { x }, "xmlparse", o, t)
  end

  -- XMLSERIALIZE([DOCUMENT | CONTENT] x AS type ...
  function parse.xmlserialize(fname, t)
    local o = {}
    if (is_word("DOCUMENT") or is_word("CONTENT")) and not is_kw("AS", 1) then
      o.document = is_word("DOCUMENT") or nil
      advance(1)
    end
    local x = xml_arg()
    expect_kw("AS")
    local tt = peek()
    local ty = p.type_name(type_ends)
    if not ty then
      p.syntax()
    end
    local tytok = { pos = tt.pos, stop = peek(-1).stop, quoted = tt.quoted }
    local aff, known = T.affinity(ty), require("flatql.overload").builtin(ty)
    if known and aff ~= "TEXT" and aff ~= "BLOB" then
      p.fail_at(tt, "ERROR", "cannot cast XMLSERIALIZE result to %s", ty:lower())
    end
    o.binary = aff == "BLOB" or nil
    local et = peek()
    if accept_word("ENCODING") then
      if not o.binary then
        p.fail_at(et, "ERROR", "XMLSERIALIZE has an ENCODING only as a binary string")
      end
      local n = p.name(true)
      o.encoding = n:upper()
      if not write.ENCODINGS[o.encoding] then
        p.fail_at(et, "UNSUPPORTED", "the encoding %s is not supported", n)
      end
    end
    if is_kw("WITH") or is_word("WITH") then
      advance(1)
      o.bom = not (accept_word("NO") or accept_kw("NO"))
      expect_word("BOM")
    end
    if accept_word("VERSION") then
      local v, vt = text()
      if v ~= "1.0" and v ~= "1.1" then
        p.fail_at(vt, "ERROR", "XML has no version '%s'", v)
      end
      o.version = v
    end
    if is_word("XMLDECLARATION", 1) and (is_word("INCLUDING") or is_word("EXCLUDING")) then
      o.declaration = is_word("INCLUDING")
      advance(2)
    end
    if is_word("INDENT", 1) and (is_word("NO") or is_kw("NO")) then
      advance(2)
    elseif accept_word("INDENT") then
      o.indent = true
    end
    return node(fname, { x }, "xmlserialize", o, t), ty, tytok
  end

  -- [RETURNING {CONTENT | SEQUENCE}] (11.4): whether it is a sequence.
  local function returning()
    if not (accept_kw("RETURNING") or accept_word("RETURNING")) then
      return nil
    elseif accept_word("SEQUENCE") then
      return true
    end
    expect_word("CONTENT")
    return nil
  end

  -- [BY {REF | VALUE}] (11.5): "ref" or "value".
  local function mechanism()
    if not (is_kw("BY") and (is_word("REF", 1) or is_kw("REF", 1) or is_word("VALUE", 1))) then
      return nil
    end
    advance(1)
    local ref = not accept_word("VALUE")
    advance(ref and 1 or 0)
    return ref and "ref" or "value"
  end

  ---XMLAGG's, at the end of its call.
  function P.aggregate_options(e)
    e.opts = { sequence = returning() }
  end

  -- A schema's or an element's namespace: 'uri', "" for none by NO NAMESPACE; nil for neither.
  -- word: what is before the URI.
  local function namespace(word)
    if (is_word("NO") or is_kw("NO")) and is_word("NAMESPACE", 1) then
      advance(2)
      return ""
    elseif accept_word(word) then
      return (text())
    end
    return nil
  end

  -- [ACCORDING TO XMLSCHEMA what [element clause]] (11.6), the cursor at XMLSCHEMA: { uri,
  -- location? } or { schema?, name, tok }, with namespace? and element?.
  local function schema_named()
    expect_word("XMLSCHEMA")
    local a = {}
    if accept_word("ID") then
      a.tok = peek()
      a.schema, a.name = p.qualified()
    else
      a.uri = namespace("URI") or p.syntax()
      a.location = accept_word("LOCATION") and text() or nil
    end
    a.namespace = namespace("NAMESPACE")
    if accept_word("ELEMENT") then
      a.element = p.name(true)
    end
    return a
  end

  ---The XML type's modifier (6.1), the cursor after "(": DOCUMENT(UNTYPED), SEQUENCE and the like.
  function P.modifier()
    local word
    for _, w in ipairs({ "DOCUMENT", "CONTENT", "SEQUENCE" }) do
      word = word or accept_word(w) and w
    end
    if not word then
      p.syntax()
    elseif word ~= "SEQUENCE" and accept_op("(") then
      if is_word("XMLSCHEMA") then
        word = require("flatql.xmlschema").modifier(word, schema_named())
      elseif accept_word("UNTYPED") then
        word = word .. "(UNTYPED)"
      else
        expect_word("ANY")
        word = word .. "(ANY)"
      end
      expect_op(")")
    end
    return word
  end

  -- The namespaces in scope where the parser is (10.12): prefix, or "" for the default one, to URI.
  local GLOBAL = {
    xml = names.XML_NS,
    xs = map.XSD_NS,
    xsi = map.XSI_NS,
    sqlxml = map.SQLXML_NS,
  }
  local scope = GLOBAL -- (never changed in place)

  -- For another text: what failed may have left its own.
  function P.reset()
    scope = GLOBAL
  end

  -- XMLNAMESPACES('uri' AS prefix | DEFAULT 'uri' | NO DEFAULT, ...) (11.3), the cursor at it: in
  -- scope from now on.
  local function namespaces()
    advance(1)
    expect_op("(")
    local seen, inner = {}, copy(scope)
    repeat
      local t, prefix, uri, ut = peek(), "", false, nil ---@type table, string, any, any
      if accept_word("NO") or accept_kw("NO") then
        expect_kw("DEFAULT")
      elseif accept_kw("DEFAULT") then
        uri, ut = text()
        uri = uri ~= "" and uri
      else
        uri, ut = text()
        expect_kw("AS")
        t = peek()
        prefix = p.name(true)
        if not names.ncname(prefix) or prefix == "xml" or prefix == "xmlns" then
          p.fail_at(t, "SYNTAX", '"%s" cannot be an XML namespace prefix', prefix)
        elseif uri == "" then
          p.fail_at(ut, "SYNTAX", "an XML namespace prefix needs a URI")
        end
      end
      if uri == names.XML_NS or uri == names.XMLNS_NS then
        p.fail_at(ut, "SYNTAX", "the XML namespace %s cannot be declared", uri)
      elseif seen[prefix] then
        local what = prefix == "" and "the default XML namespace"
          or ('the prefix "%s"'):format(prefix)
        p.fail_at(t, "SYNTAX", "%s is declared twice", what)
      end
      seen[prefix], inner[prefix] = true, uri
    until not accept_op(",")
    expect_op(")")
    scope = inner
  end

  -- XMLBINARY [USING] {BASE64 | HEX} (11.3).
  local function binary()
    advance(1)
    accept_kw("USING")
    local hex = accept_word("HEX")
    if not hex then
      expect_word("BASE64")
    end
    scope = copy(scope)
    scope[HEX] = hex
  end

  ---The cursor at the word before <XML lexically scoped options> (11.3): they are read, then what
  ---fn reads is in their scope. verb: the word is a statement's (INSERT WITH ... INTO), which fn
  ---is to find where they end.
  function P.scoped(fn, verb)
    local outer, word = scope, peek()
    advance(verb and 2 or 1)
    local seen = {}
    repeat
      local t = peek()
      local w = t.value:upper()
      if seen[w] then
        p.fail_at(t, "SYNTAX", "%s is there twice", w)
      end
      seen[w] = true
      if w == "XMLBINARY" then
        binary()
      else
        namespaces()
      end
      local more = is_op(",") and p.xml_options(1)
      advance(more and 1 or 0)
    until not more
    if verb then
      p.put_back(word)
    end
    local ok, r = pcall(fn) -- (what fails may be read again, as something else)
    scope = outer
    if not ok then
      error(r, 0)
    end
    return r
  end

  local function at_call(word)
    return is_word(word) and is_op("(", 1)
  end

  -- An identifier as a name with its namespace: { prefix, local name, uri }.
  local function qname(s, t, attribute)
    local prefix, name = names.qname(s)
    if not name or attribute and (s == "xmlns" or prefix == "xmlns") then
      p.fail_at(t, "SYNTAX", '"%s" cannot be the name of an XML %s', s, attribute or "element")
    end
    local uri = scope[prefix or ""] ---@type any
    if attribute and not prefix then
      uri = nil
    elseif prefix and not uri then
      p.fail_at(t, "SYNTAX", 'the XML namespace prefix "%s" is not declared', prefix)
    end
    return { prefix, name, uri or nil }
  end

  -- x [AS n], ...: values into args, names into list, false for one that is the column's.
  local function named_values(args, list, attribute)
    repeat
      local t, x = peek(), parse_expr()
      args[#args + 1] = x
      if accept_kw("AS") then
        local nt = peek()
        list[#args] = qname(p.name(true), nt, attribute)
      elseif x.kind == "column" then
        list[#args] = false
      else
        local what = attribute and "attribute" or "element"
        p.fail_at(t, "SYNTAX", "unnamed XML %s value must be a column reference", what)
      end
    until not accept_op(",")
  end

  -- [OPTION {NULL | EMPTY | ABSENT | NIL} ON NULL | NIL ON NO CONTENT]
  local function content_option()
    if not accept_word("OPTION") then
      return nil
    end
    for _, w in ipairs({ "NULL", "EMPTY", "ABSENT", "NIL" }) do
      if accept_kw(w) or accept_word(w) then
        expect_kw("ON")
        if w == "NIL" and (accept_kw("NO") or accept_word("NO")) then
          expect_word("CONTENT")
          return "nil on no content"
        end
        expect_kw("NULL")
        return w:lower()
      end
    end
    p.syntax()
  end

  -- XMLELEMENT(NAME n [, XMLNAMESPACES(...)] [, XMLATTRIBUTES(...)] [, content ...] [OPTION ...]
  function parse.xmlelement(fname, t)
    expect_word("NAME")
    local nt = peek()
    local name = p.name(true)
    local o, args, outer = { n = 0, names = {}, hex = scope[HEX] or nil }, {}, scope
    local more = accept_op(",")
    if more and at_call("XMLNAMESPACES") then
      namespaces()
      more = accept_op(",")
    end
    if more and at_call("XMLATTRIBUTES") then
      advance(2)
      named_values(args, o.names, "attribute")
      expect_op(")")
      o.n, o.attributes = #args, true
      more = accept_op(",")
    end
    while more do
      args[#args + 1] = parse_expr()
      more = accept_op(",")
    end
    o.name = qname(name, nt)
    if #args > o.n then
      local ot = peek()
      o.option = content_option()
      for i = 1, o.n do
        local a = o.names[i]
        if a and a[2] == "nil" and a[3] == map.XSI_NS then
          p.fail_at(ot, "SYNTAX", "an XML element with xsi:nil has no content")
        end
      end
    end
    o.sequence = returning()
    scope = outer
    return node(fname, args, "xmlelement", o, t)
  end

  -- XMLFOREST([XMLNAMESPACES(...),] x [AS n], ... [OPTION ...]
  function parse.xmlforest(fname, t)
    local o, args, outer = { names = {}, hex = scope[HEX] or nil }, {}, scope
    if at_call("XMLNAMESPACES") then
      namespaces()
      expect_op(",")
    end
    named_values(args, o.names)
    o.n, o.option = #args, content_option()
    o.sequence = returning()
    scope = outer
    return node(fname, args, "xmlforest", o, t)
  end

  function parse.xmlconcat(fname, t)
    local args = {}
    repeat
      args[#args + 1] = xml_arg()
    until not accept_op(",")
    return node(fname, args, "xmlconcat", { sequence = returning() }, t)
  end

  local function according()
    if not accept_word("ACCORDING") then
      return nil
    end
    expect_kw("TO")
    return schema_named()
  end

  -- XMLVALIDATE({DOCUMENT | CONTENT | SEQUENCE} x [ACCORDING ...]) (6.20)
  function parse.xmlvalidate(fname, t)
    local o = {}
    for _, w in ipairs({ "DOCUMENT", "CONTENT", "SEQUENCE" }) do
      o.what = o.what or accept_word(w) and w:lower() or nil
    end
    if not o.what then
      p.syntax()
    end
    local x = xml_arg()
    o.according = according()
    return node(fname, { x }, "xmlvalidate", o, t)
  end

  function parse.xmldocument(fname, t)
    local x = xml_arg()
    return node(fname, { x }, "xmldocument", { sequence = returning() }, t)
  end

  function parse.xmlcomment(fname, t)
    local x = parse_expr()
    return node(fname, { x }, "xmlcomment", { sequence = returning() }, t)
  end

  function parse.xmltext(fname, t)
    local x = parse_expr()
    return node(fname, { x }, "xmltext", { sequence = returning() }, t)
  end

  -- XMLPI(NAME n [, x]
  function parse.xmlpi(fname, t)
    expect_word("NAME")
    local nt = peek()
    local name = p.name(true)
    if name:lower() == "xml" then
      p.fail_at(nt, "ERROR", 'invalid XML processing instruction: its name cannot be "%s"', name)
    elseif not names.ncname(name) then
      p.fail_at(nt, "SYNTAX", '"%s" cannot be the name of an XML processing instruction', name)
    end
    local args = accept_op(",") and { parse_expr() } or {}
    return node(fname, args, "xmlpi", { name = name, sequence = returning() }, t)
  end

  -- The text o.query read as XQuery in the scope here, into o.ns: its errors are the statement's,
  -- at the token qt.
  local function static(o, qt)
    o.ns = {}
    for k, v in pairs(scope) do
      if k ~= HEX then
        o.ns[k] = v
      end
    end
    local ok, err = pcall(require("flatql.xquery").parse, o.query, o)
    if not ok then
      if type(err) ~= "table" or not err.code then
        error(err, 0)
      end
      p.fail_at(qt, err.code, "%s", err.message)
    end
  end

  -- An XQuery expression, a literal, and [PASSING BY {REF | VALUE} x [AS name] [BY ...], ...]
  -- (6.18): into args and o, whose passed has a { name, ref } of each; its errors are the
  -- statement's. The mechanism that is PASSING's.
  local function query(args, o)
    local qt = peek()
    o.query = text()
    o.hex, o.passed = scope[HEX] or nil, {}
    local vars, item, default = {}, false, nil
    if accept_word("PASSING") or accept_kw("PASSING") then
      default = mechanism()
      if not default then
        p.nonstd("PASSING without BY REF or BY VALUE")
      end
      repeat
        local t, x = peek(), parse_expr()
        local as ---@type string?
        if accept_kw("AS") then
          local nt = peek()
          as = p.name(true)
          if not names.ncname(as) then
            p.fail_at(nt, "SYNTAX", '"%s" cannot be the name of an XQuery variable', as)
          elseif vars[as] then
            p.fail_at(nt, "SYNTAX", "two XQuery variables have the name %s", as)
          end
          vars[as], vars[#vars + 1] = true, as
        elseif item then
          p.fail_at(t, "SYNTAX", "an XQuery expression has one context item")
        end
        item = item or not as
        args[#args + 1] = x
        local how = mechanism()
        o.passed[#args] = { name = as, ref = (how or default) == "ref", how = how }
      until not accept_op(",")
    end
    for i in ipairs(vars) do
      vars[vars[i]] = nil
    end
    o.vars = vars
    static(o, qt)
    return default or item and "value" or vars[1] and "value"
  end

  -- XMLEXISTS(query [PASSING ...]) (8.4)
  function parse.xmlexists(fname, t)
    local args, o = {}, {}
    query(args, o)
    return node(fname, args, "xmlexists", o, t)
  end

  -- XMLQUERY(query [PASSING ...] [RETURNING {CONTENT | SEQUENCE [BY {REF | VALUE}]}]
  -- {NULL | EMPTY} ON EMPTY) (6.18)
  function parse.xmlquery(fname, t)
    local args, o = {}, {}
    local default = query(args, o)
    local rt = peek()
    o.sequence = returning()
    if o.sequence then
      local how = mechanism() or default
      if not how then
        p.fail_at(rt, "SYNTAX", "RETURNING SEQUENCE needs BY REF or BY VALUE")
      end
      o.by_ref = how == "ref" or nil
    end
    o.null = accept_kw("NULL") or nil
    if not o.null then
      expect_word("EMPTY")
    end
    expect_kw("ON")
    expect_word("EMPTY")
    return node(fname, args, "xmlquery", o, t)
  end

  ---[BY {REF | VALUE}] of what a type names: a parameter, a result (9075-14 12.8); ty: that of
  ---type XML, nil: a target, whose type is not known here.
  function P.mechanism(ty)
    local t = peek()
    local how = mechanism()
    if how and ty and T.affinity(ty) ~= "XML" and require("flatql.overload").builtin(ty) then
      p.fail_at(t, "ERROR", "BY REF and BY VALUE are only for a value of type xml")
    end
    return how
  end

  ---x of a CAST(x AS type BY {REF | VALUE}) (6.5), the cursor at BY: the value passed so.
  function P.passed(x, ty, t)
    local how = P.mechanism(ty) or p.syntax()
    return node("xmlpass", { x }, "xmlpass", { by_ref = how == "ref" or nil }, t)
  end

  -- XMLCAST(x AS type [BY REF | BY VALUE]) (6.6)
  function parse.xmlcast(fname, t)
    local x = parse_expr()
    expect_kw("AS")
    local tt = peek()
    local ty = p.type_name(function()
      return is_kw("BY")
    end)
    if not ty then
      p.syntax()
    end
    local tytok = { pos = tt.pos, stop = peek(-1).stop, quoted = tt.quoted }
    local o = { type = ty, hex = scope[HEX] or nil, how = mechanism() }
    return node(fname, { x }, "xmlcast", o, t), ty, tytok
  end

  -- A column of XMLTABLE's: name FOR ORDINALITY | type [BY {REF | VALUE}] [DEFAULT x]
  -- [PATH 'query'], the last two in any order, and PostgreSQL's [NOT] NULL; its default into args.
  -- passing: the mechanism of PASSING.
  local function table_column(args, passing)
    local t = peek()
    local c = { name = p.name(true), t = t }
    if accept_kw("FOR") then
      expect_word("ORDINALITY")
      c.type = "INTEGER"
      return c
    end
    local tt = peek()
    c.type = p.type_name(function()
      return is_word("PATH") or is_kw("BY") or is_kw("DEFAULT") or is_kw("NOT") or is_kw("NULL")
    end)
    if not c.type then
      p.syntax()
    end
    c.tytok = { pos = tt.pos, stop = peek(-1).stop, quoted = tt.quoted }
    local mt, how = peek(), mechanism()
    if T.affinity(c.type) == "XML" and c.type:upper():find("SEQUENCE") then
      c.how = how or passing
      if not c.how then
        p.fail_at(mt, "SYNTAX", "a column of type XML(SEQUENCE) needs BY REF or BY VALUE")
      end
    elseif how then
      p.fail_at(mt, "SYNTAX", "only a column of type XML(SEQUENCE) has BY REF or BY VALUE")
    end
    local o, qt = { query = c.name, vars = {}, passed = {} }, t
    local seen = {}
    while true do
      local ot = peek()
      local w = ot.value
      if accept_word("PATH") then
        o.query, qt = text()
      elseif accept_kw("DEFAULT") then
        args[#args + 1] = parse_expr(5) -- (not NOT NULL)
        c.default = #args
      elseif is_kw("NULL") or is_kw("NOT") then
        p.nonstd("[NOT] NULL in XMLTABLE")
        c.notnull, w = accept_kw("NOT"), "NULL"
        expect_kw("NULL")
      else
        break
      end
      w = w:upper()
      if seen[w] then
        p.fail_at(ot, "SYNTAX", "conflicting or redundant options for the column %s", c.name)
      end
      seen[w] = true
    end
    o.hex = scope[HEX] or nil
    static(o, qt)
    c.query = o
    return c
  end

  ---XMLTABLE after its "(" (7.1): its arguments (PASSING's values, the columns' defaults) and
  ---what sqlxml.lua xmltable takes: { xml = the rows' query, columns }.
  function P.xml_table()
    local args, s, outer = {}, { xml = {}, columns = {} }, scope
    if at_call("XMLNAMESPACES") then
      namespaces()
      expect_op(",")
    end
    local passing = query(args, s.xml)
    s.n = #args
    expect_word("COLUMNS")
    local names_of, ordinality = {}, false
    repeat
      local c = table_column(args, passing)
      local name = c.name:lower()
      if names_of[name] then
        p.fail_at(c.t, "SYNTAX", 'column name "%s" is not unique', c.name)
      elseif not c.query and ordinality then
        p.fail_at(c.t, "SYNTAX", "only one FOR ORDINALITY column is allowed")
      end
      names_of[name], ordinality = true, ordinality or not c.query
      s.columns[#s.columns + 1] = c
    until not accept_op(",")
    expect_op(")")
    scope = outer
    return args, s
  end

  local function text_literal(what)
    local t = peek()
    if t.type ~= "string" then
      p.fail_at(t, "SYNTAX", "expected %s, a character string literal", what)
    end
    advance(1)
    return t.value
  end

  ---CREATE XMLSCHEMA [IF NOT EXISTS] [db.]x [LOCATION 'uri'] AS 'text', after XMLSCHEMA: flatql's
  ---own, as the standard leaves to it how a schema is registered.
  function P.create_schema()
    local s = { kind = "create_xmlschema" }
    p.nonstd("CREATE XMLSCHEMA")
    if is_word("IF") then
      advance(1)
      expect_kw("NOT")
      expect_kw("EXISTS")
      s.if_not_exists = true
    end
    s.schema, s.name = p.qualified()
    if accept_word("LOCATION") then
      s.location = text_literal("a URI")
    end
    expect_kw("AS")
    s.text = text_literal("a schema document")
    return s
  end

  -- table_to_xml(t, nulls, tableforest, targetns) and the others (xmltables.lua): PostgreSQL's
  -- functions for the mappings of clause 9.
  for name, d in pairs(require("flatql.xmltables").FUNCTIONS) do
    parse[name] = function(fname, t)
      p.nonstd(name:upper())
      local args = {}
      repeat
        args[#args + 1] = parse_expr()
      until not accept_op(",")
      if #args ~= d.nargs then
        p.fail_at(t, "ERROR", "wrong number of arguments to function %s()", name)
      end
      return node(fname, args, name, { hex = scope[HEX] or nil }, t)
    end
  end

  ---A function's call after its "(", the cursor then at its ")"; the type its result is made one
  ---of and where that is. Nil when the name is no function's here.
  ---@param fname string
  ---@param t table its token
  function P.call(fname, t)
    local e, ty, tytok = parse[fname:lower()](fname, t)
    if not is_op(")") then
      p.syntax()
    end
    advance(1)
    return e, ty, tytok
  end

  ---The call converted to the type it names, as a value stored is (10.2).
  function P.returned(e, ty, tytok)
    local c = { kind = "cast", expr = e, type = ty, tytok = tytok, assign = true }
    if e.std == "xmlcast" then
      c.assign, c.within = nil, true
    end
    c.line, c.col = e.line, e.col
    return c
  end

  ---Whether IS is followed by a predicate of XML.
  function P.is_next()
    if is_word("VALID") then
      return is_word("DOCUMENT", 1) or is_word("CONTENT", 1) or is_word("SEQUENCE", 1)
    end
    return (is_word("DOCUMENT") or is_word("CONTENT")) and not (is_op("(", 1) or is_op(".", 1))
  end

  ---left IS [NOT] DOCUMENT | CONTENT, or VALID {DOCUMENT | CONTENT | SEQUENCE} [ACCORDING ...],
  ---the cursor at the word.
  function P.is(left, negated)
    local t = peek()
    advance(1)
    local what = t.value:lower()
    if what == "valid" then
      local o = { negated = negated or nil, what = peek().value:lower() }
      advance(1)
      o.according = according()
      return node("is valid", { left }, "is_valid", o, t)
    end
    return node("is " .. what, { left }, "is_" .. what, { negated = negated or nil }, t)
  end

  return P
end

return M
