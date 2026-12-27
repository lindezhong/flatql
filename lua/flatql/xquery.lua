-- The expressions of XMLQUERY, XMLEXISTS and XMLTABLE (9075-14 6.18): a subset of XQuery 1.0
-- (W3C, XQuery 1.0: An XML Query Language, Appendix A), which 6.18 SR 6 leaves to the
-- implementation. This reads the text; xqueryrun.lua evaluates it.
--
-- Here: FLWOR expressions (for, let, where, order by), some and every, if, or and and, comparisons,
-- to, arithmetic, union, intersect, except, instance of, treat, castable, cast, paths with all
-- axes but namespace, predicates, literals, variables, function calls, constructors; a prolog of
-- namespace declarations. Not: typeswitch, validate, ordered { }, functions, variables, modules
-- and schemas of one's own, collations but the codepoint one; an error says so.
--
-- A node is { op = name, ... }:
--   literal  item            (an atomic value, xmlatomic.lua)
--   seq      [1..n]
--   var      slot
--   context
--   call     name, [1..n]    (of the namespace fn)
--   path     root ("/" or nil), [1..n]: steps
--   step     axis, test, preds;  filter: expr, preds (a primary with predicates; a step too)
--   and, or, to, arith (sign), general, value, node (sign: comparisons), union, intersect,
--   except, neg, pos         a, b
--   instance, treat, castable, cast    a, type (a sequence type, or an atomic one's name), many
--   if       a, b, c
--   some, every    bindings { slot, expr, type }, cond
--   element  name, attrs { { name, [1..n] } }, decls { { prefix, uri } }, [1..n]: contents
--   attribute, pi    name, [1..n];  text, comment, document    [1..n]
--   flwor    clauses { { op = "for", slot, at, expr }, { op = "let", ... }, where, order }, result
-- A constructor's contents are texts and expressions (enclosed: in braces); its name is
-- { prefix, local name, uri } or an expression.
-- A test is { kind = "element" | "attribute" | "text" ... | "node", name, uri }: name nil for any,
-- uri nil for any and false for none.
local A = require("flatql.xmlatomic")
local E = require("flatql.error")
local U8 = require("flatql.utf8util")
local names = require("flatql.xmlparse")

local M = {}

local find, match, sub = string.find, string.match, string.sub

M.FN_NS = "http://www.w3.org/2005/xpath-functions"
M.XSD_NS = "http://www.w3.org/2001/XMLSchema"
local LOCAL_NS = "http://www.w3.org/2005/xquery-local-functions"
local CODEPOINT = M.FN_NS .. "/collation/codepoint"

-- XQuery's own prefixes (its 4.12), beside SQL's (9075-14 Table 2).
local PREDECLARED = {
  xml = names.XML_NS,
  xs = M.XSD_NS,
  xsi = "http://www.w3.org/2001/XMLSchema-instance",
  fn = M.FN_NS,
  ["local"] = LOCAL_NS,
  sqlxml = "http://standards.iso.org/iso/9075/2003/sqlxml",
}

local AXES = {
  child = true,
  descendant = true,
  attribute = true,
  self = true,
  ["descendant-or-self"] = true,
  ["following-sibling"] = true,
  following = true,
  parent = true,
  ancestor = true,
  ["preceding-sibling"] = true,
  preceding = true,
  ["ancestor-or-self"] = true,
}

-- The kind tests, and what an item type may be besides.
local KINDS = {
  node = "node",
  text = "text",
  comment = "comment",
  ["processing-instruction"] = "pi",
  element = "element",
  attribute = "attribute",
  ["document-node"] = "document",
}
-- Names that are no function's.
local RESERVED = { item = true, ["if"] = true, typeswitch = true, ["empty-sequence"] = true }
for k in pairs(KINDS) do
  RESERVED[k] = true
end
RESERVED["schema-element"], RESERVED["schema-attribute"] = true, true

local GENERAL =
  { ["="] = true, ["!="] = true, ["<"] = true, ["<="] = true, [">"] = true, [">="] = true }
local VALUE = { eq = "=", ne = "!=", lt = "<", le = "<=", gt = ">", ge = ">=" }

---Reads an expression.
---@param text string
---@param o { ns: table?, vars: table? } the namespaces declared around it (prefix, "" for the
---default one, to URI); the variables it is given, a list of names
---@return table { body, vars = { name = slot }, slots = n, identity, prolog... }
function M.parse(text, o)
  local pos = 1
  local ns = setmetatable({}, { __index = PREDECLARED }) ---@type table<string, any>
  for k, v in pairs(o.ns or {}) do
    ns[k] = v
  end
  local fn_ns = M.FN_NS
  local out = { vars = {}, slots = 0, identity = false, keep_space = false }
  local scope = {}
  -- While a tag's attributes are read for its namespaces (direct_element), a prefix need not be
  -- declared.
  local lenient = false

  local function fail(code, what, ...)
    E.raise("ERROR", "invalid XQuery expression: %s (%s)", what:format(...), code)
  end

  local function unsupported(what)
    E.raise("UNSUPPORTED", "XQuery: %s", what .. " is not supported")
  end

  -- Spaces and comments (: ... :), which may have others in them.
  local function skip()
    while true do
      pos = match(text, "^[ \t\r\n]*()", pos)
      if sub(text, pos, pos + 1) ~= "(:" then
        return
      end
      local depth, at = 1, pos + 2
      while depth > 0 do
        local a, b = find(text, "[(:][:)]", at) ---@type integer?, any
        if not a then
          fail("XPST0003", "a comment that has no end")
        end
        local two = sub(text, a --[[@as integer]], b)
        if two == "(:" then
          depth, at = depth + 1, b + 1
        elseif two == ":)" then
          depth, at = depth - 1, b + 1
        else
          at = a + 1
        end
      end
      pos = at
    end
  end

  local function syntax()
    skip()
    local near = match(text, "^[%w_%-%.\128-\255]+", pos) or sub(text, pos, pos)
    if near == "" then
      fail("XPST0003", "it ends too early")
    end
    fail("XPST0003", 'syntax error at "%s"', near)
  end

  -- An operator or a bracket.
  local function op(s)
    skip()
    if sub(text, pos, pos + #s - 1) == s then
      pos = pos + #s
      return true
    end
    return false
  end

  local function expect(s)
    if not op(s) then
      syntax()
    end
  end

  local function name_at(p)
    return match(text, "^([%a_\128-\255][%w_%-%.\128-\255]*)()", p)
  end

  -- Whether words are next, one after the other; read when they are.
  local function word(...)
    skip()
    local start = pos
    for i = 1, select("#", ...) do
      skip()
      local w, after = name_at(pos)
      if
        w ~= select(i, ...)
        or sub(text, after, after) == ":"
          and sub(text, after, after + 1) ~= "::"
          and sub(text, after, after + 1) ~= ":="
          and find(text, "^:[%a_]", after)
      then
        pos = start
        return false
      end
      pos = after
    end
    return true
  end

  local function expect_word(w)
    if not word(w) then
      syntax()
    end
  end

  -- Words that may be a name instead, but for what follows them.
  local function word_before(w, pattern)
    skip()
    local start = pos
    if word(w) then
      skip()
      if find(text, pattern, pos) then
        return true
      end
    end
    pos = start
    return false
  end

  local function ncname()
    local s, after = name_at(pos)
    if not s then
      syntax()
    elseif not names.ncname(s) then
      fail("XPST0003", '"%s" is no name', s)
    end
    pos = after
    return s
  end

  local function uri_of(prefix, code)
    local uri = ns[prefix]
    if not uri and lenient then
      return ""
    elseif not uri then
      fail(code or "XPST0081", 'the namespace prefix "%s" is not declared', prefix)
    end
    return uri
  end

  -- prefix:name or name: prefix (or nil) and local name.
  local function qname()
    skip()
    local a = ncname()
    if find(text, "^:[%a_\128-\255]", pos) then
      pos = pos + 1
      return a, ncname()
    end
    return nil, a
  end

  -- &lt; &#65; and the like.
  local ENTITIES = { lt = "<", gt = ">", amp = "&", quot = '"', apos = "'" }
  local function references(s)
    return (
      s:gsub("&([^;]*);?", function(r)
        local n = match(r, "^#(%d+)$")
        local h = match(r, "^#x(%x+)$")
        local c = ENTITIES[r] ---@type string|false|nil
        if n or h then
          local cp = n and tonumber(n) or tonumber(h, 16)
          c = cp
            and cp > 0
            and cp < 0x110000
            and not (cp >= 0xD800 and cp < 0xE000)
            and U8.encode(cp)
        end
        if not c or not find(s, "&" .. r .. ";", 1, true) then
          fail(c == nil and "XPST0003" or "XQST0090", "&%s is no character", r)
        end
        return c
      end)
    )
  end

  local function string_literal()
    skip()
    local q = sub(text, pos, pos)
    if q ~= '"' and q ~= "'" then
      return nil
    end
    local parts, at = {}, pos + 1
    while true do
      local close = find(text, q, at, true)
      if not close then
        fail("XPST0003", "a string that has no end")
      end
      parts[#parts + 1] = sub(text, at, close - 1)
      if sub(text, close + 1, close + 1) ~= q then
        pos = close + 1
        return references(table.concat(parts, q))
      end
      at = close + 2
    end
  end

  local function expect_string()
    return string_literal() or syntax()
  end

  local function number_literal()
    skip()
    local s = match(text, "^%d+%.?%d*", pos) or match(text, "^%.%d+", pos)
    if not s then
      return nil
    end
    local exp = match(text, "^[eE][+-]?%d+", pos + #s)
    local all = s .. (exp or "")
    pos = pos + #all
    if find(text, "^[%a_\128-\255]", pos) then
      fail("XPST0003", 'a number is not followed by "%s"', sub(text, pos, pos))
    end
    local t = exp and "double" or s:find(".", 1, true) and "decimal" or "integer"
    return { op = "literal", item = A.read(all, t) }
  end

  -- Variables: a name's slot, which the expression in its scope sees.
  local function declare(prefix, name)
    local key = prefix and "{" .. uri_of(prefix) .. "}" .. name or name
    out.slots = out.slots + 1
    scope = setmetatable({ [key] = out.slots }, { __index = scope })
    return out.slots
  end

  local function variable_name()
    expect("$")
    return qname()
  end

  local function var()
    local prefix, name = variable_name()
    local key = prefix and "{" .. uri_of(prefix) .. "}" .. name or name
    local s, slot = scope, nil
    while s and not slot do
      slot = rawget(s, key)
      local mt = getmetatable(s)
      s = mt and mt.__index
    end
    if not slot then
      fail("XPST0008", "there is no variable $%s", (prefix and prefix .. ":" or "") .. name)
    end
    return { op = "var", slot = slot }
  end

  local expr, single, direct -- below
  local depth = 0

  -- Sequence types ------------------------------------------------------------------------

  -- An atomic type's name, without its xs:.
  local function atomic_type(code)
    local prefix, name = qname()
    local uri = prefix and uri_of(prefix) or ns[""]
    if lenient then
      return "string"
    elseif uri ~= M.XSD_NS or not (A.PARENT[name] or name == "anyAtomicType") then
      fail(code, "there is no type %s", (prefix and prefix .. ":" or "") .. name)
    end
    return name
  end

  -- What is in a kind test's parentheses, "(" read.
  local function kind_test(word_)
    local test = { kind = KINDS[word_] }
    if op(")") then
      return test
    end
    if word_ == "element" or word_ == "attribute" then
      if not op("*") then
        local prefix, name = qname()
        test.name = name
        test.uri = prefix and uri_of(prefix) or word_ == "element" and ns[""] or false
      end
      if op(",") then
        test.type = atomic_type("XPST0008")
        test.nillable = op("?") or nil
      end
    elseif word_ == "processing-instruction" then
      test.name = string_literal() or ncname()
    elseif word_ == "document-node" then
      if not word("element") then
        unsupported("schema-element()")
      end
      expect("(")
      test.element = kind_test("element")
    end
    expect(")")
    return test
  end

  -- A sequence type: { kind | atomic | item | empty, many = "" | "?" | "*" | "+" }.
  local function sequence_type()
    skip()
    local t
    local w, after = name_at(pos)
    local paren = w and match(text, "^[ \t\r\n]*%(()", after)
    if paren and w == "empty-sequence" then
      pos = paren
      expect(")")
      return { empty = true, many = "*" }
    elseif paren and w == "item" then
      pos = paren
      expect(")")
      t = { item = true }
    elseif paren and KINDS[w] then
      pos = paren
      t = kind_test(w)
    elseif paren then
      unsupported(w .. "()")
    else
      t = { atomic = atomic_type("XPST0051") }
    end
    t.many = match(text, "^[%?%*%+]", pos) or ""
    pos = pos + #t.many
    return t
  end

  -- Paths -----------------------------------------------------------------------------------

  local function predicates()
    local list
    while op("[") do
      list = list or {}
      list[#list + 1] = expr()
      expect("]")
    end
    return list
  end

  -- A name test, for an axis whose nodes are of a kind.
  local function name_test(kind)
    skip()
    if sub(text, pos, pos) == "*" then
      pos = pos + 1
      if sub(text, pos, pos) == ":" then
        pos = pos + 1
        return { kind = kind, name = ncname() }
      end
      return { kind = kind }
    end
    local a = ncname()
    if sub(text, pos, pos + 1) == ":*" then
      pos = pos + 2
      return { kind = kind, uri = uri_of(a) }
    elseif find(text, "^:[%a_\128-\255]", pos) then
      pos = pos + 1
      return { kind = kind, uri = uri_of(a), name = ncname() }
    end
    return { kind = kind, name = a, uri = kind == "element" and ns[""] or false }
  end

  local function function_call(prefix, name)
    local uri = prefix and uri_of(prefix) or fn_ns
    local node = { op = "call", name = name, prefix = prefix }
    if not op(")") then
      repeat
        node[#node + 1] = single()
      until not op(",")
      expect(")")
    end
    if lenient then
      return node
    elseif uri == M.XSD_NS then
      if not A.PARENT[name] or #node ~= 1 then
        fail("XPST0017", "there is no function %s:%s of %d arguments", prefix or "", name, #node)
      elseif name == "QName" then
        unsupported("xs:QName()")
      end
      return { op = "cast", a = node[1], type = name, optional = true }
    end
    local run = require("flatql.xqueryrun")
    local f = uri == M.FN_NS and run.FUNCTIONS[name]
    if not f or #node < f[1] or #node > f[2] then
      local shown = (prefix and prefix .. ":" or "") .. name
      if uri == M.FN_NS and not f and run.UNSUPPORTED[name] then
        unsupported("the function " .. shown .. "()")
      end
      fail("XPST0017", "there is no function %s of %d arguments", shown, #node)
    end
    return node
  end

  -- Constructors --------------------------------------------------------------------------

  -- { expr }, the cursor after "{", into a list of contents; nothing for { }.
  local function enclosed(list)
    if not op("}") then
      list[#list + 1] = { op = "enclosed", a = expr() }
      expect("}")
    end
  end

  -- An attribute's value: texts and enclosed expressions, into list.
  local function attribute_value(list)
    skip()
    local q = sub(text, pos, pos)
    if q ~= '"' and q ~= "'" then
      syntax()
    end
    pos = pos + 1
    local parts = {}
    local function flush()
      if parts[1] then
        list[#list + 1], parts = table.concat(parts), {}
      end
    end
    while true do
      local plain = match(text, "^[^{}&<" .. q .. "]+", pos)
      if plain then
        parts[#parts + 1] = plain:gsub("\r\n", " "):gsub("[\t\r\n]", " ")
        pos = pos + #plain
      end
      local two = sub(text, pos, pos + 1)
      local c = sub(two, 1, 1)
      if two == q .. q or two == "{{" or two == "}}" then
        parts[#parts + 1], pos = c, pos + 2
      elseif c == q then
        pos = pos + 1
        flush()
        return
      elseif c == "&" then
        local r = match(text, "^&[^;&<]*;", pos) or "&"
        parts[#parts + 1], pos = references(r), pos + #r
      elseif c == "{" then
        pos = pos + 1
        flush()
        enclosed(list)
      else
        syntax()
      end
    end
  end

  -- A tag's attributes, the cursor after its name: the namespaces it declares, and the others.
  local function attributes()
    local decls, list = {}, {}
    while find(text, "^[ \t\r\n]+[%a_\128-\255]", pos) do
      skip()
      local prefix, name = qname()
      expect("=")
      local value = {}
      attribute_value(value)
      if prefix == "xmlns" or not prefix and name == "xmlns" then
        local uri = value[1] or ""
        if type(uri) ~= "string" or value[2] then
          fail("XQST0022", "a namespace declaration has an expression")
        end
        local key = prefix and name or ""
        if key == "xmlns" or key == "xml" or uri == names.XML_NS or prefix and uri == "" then
          fail("XQST0070", 'the namespace prefix "%s" cannot be declared so', key)
        end
        for _, d in ipairs(decls) do
          if d[1] == key then
            fail("XQST0071", "a namespace is declared twice")
          end
        end
        decls[#decls + 1] = { key, uri }
      else
        value.name = { prefix, name }
        list[#list + 1] = value
      end
    end
    return decls, list
  end

  -- An element, the cursor after its "<".
  local function direct_element()
    local prefix, name = qname()
    local outer, start = ns, pos
    if not lenient and find(text, "xmlns", pos, true) then
      lenient = true
      local decls = attributes()
      lenient = false
      ns, pos = setmetatable({}, { __index = outer }), start
      for _, d in ipairs(decls) do
        ns[d[1]] = d[2] ~= "" and d[2] or false
      end
    end
    local node = { op = "element" }
    node.decls, node.attrs = attributes()
    node.name = { prefix, name, prefix and uri_of(prefix) or ns[""] or nil }
    local seen = {}
    for _, a in ipairs(node.attrs) do
      a.name[3] = a.name[1] and uri_of(a.name[1]) or nil
      local key = (a.name[3] or "") .. " " .. a.name[2]
      if seen[key] and not lenient then
        fail("XQST0040", "two attributes have the name %s", a.name[2])
      end
      seen[key] = true
    end
    skip()
    if op("/>") then
      ns = outer
      return node
    end
    expect(">")
    -- texts, with what they were written as: only literal spaces are none (boundary space)
    local parts, kept = {}, false
    local function flush()
      if parts[1] then
        local s = table.concat(parts)
        if kept or out.keep_space or find(s, "[^ \t\r\n]") then
          node[#node + 1] = s
        end
      end
      parts, kept = {}, false
    end
    while true do
      local plain = match(text, "^[^{}&<]+", pos)
      if plain then
        parts[#parts + 1] = plain:gsub("\r\n?", "\n")
        pos = pos + #plain
      end
      local two = sub(text, pos, pos + 1)
      local c = sub(two, 1, 1)
      if two == "{{" or two == "}}" then
        parts[#parts + 1], pos = c, pos + 2
      elseif c == "{" then
        pos = pos + 1
        flush()
        enclosed(node)
      elseif c == "&" then
        local r = match(text, "^&[^;&<]*;", pos) or "&"
        parts[#parts + 1], pos, kept = references(r), pos + #r, true
      elseif find(text, "^<!%[CDATA%[", pos) then
        local close = find(text, "]]>", pos, true)
        if not close then
          fail("XPST0003", "a CDATA section that has no end")
        end
        parts[#parts + 1] = sub(text, pos + 9, close - 1):gsub("\r\n?", "\n")
        pos, kept = close + 3, true
      elseif two == "</" then
        flush()
        pos = pos + 2
        local p, n = qname()
        if p ~= prefix or n ~= name then
          fail("XQST0118", "the end tag %s is not %s", n, name)
        end
        skip()
        expect(">")
        ns = outer
        return node
      elseif c == "<" then
        flush()
        node[#node + 1] = direct()
      else
        syntax()
      end
    end
  end

  -- A direct constructor, the cursor at its "<".
  function direct()
    depth = depth + 1
    if depth > 150 then
      fail("XPST0003", "it is nested too deeply")
    end
    local node
    if sub(text, pos, pos + 3) == "<!--" then
      local close = find(text, "--", pos + 4, true)
      if not close or sub(text, close + 2, close + 2) ~= ">" then
        fail("XPST0003", "a comment that has no end, or -- in it")
      end
      node = { op = "comment", (sub(text, pos + 4, close - 1):gsub("\r\n?", "\n")) }
      pos = close + 3
    elseif sub(text, pos, pos + 1) == "<?" then
      pos = pos + 2
      local name = ncname()
      local close = find(text, "?>", pos, true)
      local value = close and match(sub(text, pos, close - 1), "^[ \t\r\n]+(.*)$") or ""
      if not close or value == "" and pos ~= close and find(sub(text, pos, pos), "[^ \t\r\n]") then
        fail("XPST0003", "a processing instruction that has no end")
      end
      node = { op = "pi", name = { nil, name }, (value:gsub("\r\n?", "\n")) }
      pos = close + 2
    else
      pos = pos + 1
      node = direct_element()
    end
    depth = depth - 1
    return node
  end

  -- element name { ... }, element { name } { ... }, text { ... } and the like (XQuery 3.7.3): nil,
  -- and nothing read, when it is none.
  local COMPUTED = {
    element = "element",
    attribute = "attribute",
    text = "text",
    comment = "comment",
    ["processing-instruction"] = "pi",
    document = "document",
  }
  local function computed()
    local start = pos
    local w, after = name_at(pos)
    local kind = w and COMPUTED[w]
    if not kind then
      return nil
    end
    pos = after
    skip()
    local node = { op = kind }
    if kind == "element" or kind == "attribute" or kind == "pi" then
      if op("{") then
        node.name = expr()
        expect("}")
        node.ns, node.default = ns, kind == "element" and ns[""] or nil
      elseif name_at(pos) then
        local prefix, name = qname()
        skip()
        if sub(text, pos, pos) == "{" then -- (else it is no constructor: element eq 1)
          node.name =
            { prefix, name, prefix and uri_of(prefix) or kind == "element" and ns[""] or nil }
        end
        if kind == "pi" and prefix then
          syntax()
        end
      end
      if not node.name then
        pos = start
        return nil
      end
    end
    if not op("{") then
      if node.name then
        syntax()
      end
      pos = start
      return nil
    end
    enclosed(node)
    if kind == "element" then
      node.attrs, node.decls = {}, {}
    end
    return node
  end

  local function primary()
    skip()
    local c = sub(text, pos, pos)
    if c == '"' or c == "'" then
      return { op = "literal", item = A.new("string", string_literal()) }
    elseif c == "$" then
      return var()
    elseif c == "(" then
      pos = pos + 1
      if op(")") then
        return { op = "seq" }
      end
      local e = expr()
      expect(")")
      return { op = "seq", e } -- (its steps are no more those of the path around it)
    elseif find(text, "^%.?%d", pos) then
      return number_literal()
    elseif c == "." and sub(text, pos, pos + 1) ~= ".." then
      pos = pos + 1
      return { op = "context" }
    elseif c == "<" and find(text, "^<[%a_!?\128-\255]", pos) then
      return direct()
    end
    local made = computed()
    if made then
      return made
    end
    local start = pos
    if name_at(pos) then
      local prefix, name = qname()
      local paren = match(text, "^[ \t\r\n]*%(()", pos)
      if paren and sub(text, paren, paren) ~= ":" and (prefix or not RESERVED[name]) then
        pos = paren
        return function_call(prefix, name)
      elseif not prefix then
        local brace = find(text, "^[ \t\r\n]*{", pos)
        if name == "ordered" or name == "unordered" or name == "validate" and brace then
          if brace then
            unsupported(name .. " { }")
          end
        end
      end
    end
    pos = start
    return nil
  end

  local function step()
    skip()
    local two = sub(text, pos, pos + 1)
    if two == ".." then
      pos = pos + 2
      return { op = "step", axis = "parent", test = { kind = "node" }, preds = predicates() }
    elseif sub(text, pos, pos) == "@" then
      pos = pos + 1
      skip()
      local w, after = name_at(pos)
      local paren = w and KINDS[w] and match(text, "^[ \t\r\n]*%(()", after)
      local test
      if paren then
        pos = paren
        test = kind_test(w)
      else
        test = name_test("attribute")
      end
      return { op = "step", axis = "attribute", test = test, preds = predicates() }
    end
    local w, after = name_at(pos)
    local axis = "child"
    if w and AXES[w] and match(text, "^[ \t\r\n]*::", after) then
      axis = w
      pos = match(text, "^[ \t\r\n]*::()", after)
      skip()
      w, after = name_at(pos)
    elseif w == "namespace" and match(text, "^[ \t\r\n]*::", after) then
      unsupported("the axis namespace")
    else
      local p = primary()
      if p then
        local preds = predicates()
        return preds and { op = "filter", expr = p, preds = preds } or p
      elseif not w and sub(text, pos, pos) ~= "*" then
        syntax()
      end
    end
    local paren = w and KINDS[w] and match(text, "^[ \t\r\n]*%(()", after)
    local test
    if paren then
      pos = paren
      test = kind_test(w)
      if w == "attribute" and axis == "child" then
        axis = "attribute"
      end
    else
      test = name_test(axis == "attribute" and "attribute" or "element")
    end
    return { op = "step", axis = axis, test = test, preds = predicates() }
  end

  local function starts_step()
    skip()
    return find(text, "^[%a_\128-\255%*@%.%$%(\"'%d]", pos) ~= nil
      or find(text, "^<[%a_!?\128-\255]", pos) ~= nil
  end

  local function any_node(axis)
    return { op = "step", axis = axis, test = { kind = "node" } }
  end

  local function path()
    skip()
    local node = { op = "path" }
    if sub(text, pos, pos + 1) == "//" then
      pos = pos + 2
      node.root = true
      node[1] = any_node("descendant-or-self")
      node[2] = step()
    elseif sub(text, pos, pos) == "/" then
      pos = pos + 1
      node.root = true
      if not starts_step() then
        return node
      end
      node[1] = step()
    else
      node[1] = step()
    end
    while true do
      skip()
      if sub(text, pos, pos + 1) == "//" then
        pos = pos + 2
        node[#node + 1] = any_node("descendant-or-self")
      elseif sub(text, pos, pos) == "/" then
        pos = pos + 1
      else
        break
      end
      node[#node + 1] = step()
    end
    if not node.root and #node == 1 and node[1].op ~= "step" then
      return node[1]
    end
    return node
  end

  -- Operators, those that bind most first -----------------------------------------------

  local function unary()
    skip()
    local sign
    while find(text, "^[+-]", pos) do
      sign = (sub(text, pos, pos) == "-") ~= (sign or false)
      pos = pos + 1
      skip()
    end
    local a = path()
    if sign == nil then
      return a
    end
    return { op = "neg", a = a, plus = not sign or nil }
  end

  local function cast()
    local a = unary()
    if word("cast", "as") then
      a = { op = "cast", a = a, type = atomic_type("XPST0051"), optional = op("?") or nil }
      if a.type == "anyAtomicType" then
        fail("XPST0080", "there is no cast to xs:anyAtomicType")
      end
    end
    return a
  end

  local function castable()
    local a = cast()
    if word("castable", "as") then
      a = { op = "castable", a = a, type = atomic_type("XPST0051"), optional = op("?") or nil }
    end
    return a
  end

  local function treat()
    local a = castable()
    if word("treat", "as") then
      a = { op = "treat", a = a, type = sequence_type() }
    end
    return a
  end

  local function instance()
    local a = treat()
    if word("instance", "of") then
      a = { op = "instance", a = a, type = sequence_type() }
    end
    return a
  end

  local function intersect()
    local a = instance()
    while true do
      local w = word("intersect") and "intersect" or word("except") and "except"
      if not w then
        return a
      end
      out.identity = true
      a = { op = w, a = a, b = instance() }
    end
  end

  local function union()
    local a = intersect()
    while word("union") or op("|") do
      out.identity = true
      a = { op = "union", a = a, b = intersect() }
    end
    return a
  end

  local function multiplicative()
    local a = union()
    while true do
      local w = op("*") and "*"
        or word("div") and "div"
        or word("idiv") and "idiv"
        or word("mod") and "mod"
      if not w then
        return a
      end
      a = { op = "arith", sign = w, a = a, b = union() }
    end
  end

  local function additive()
    local a = multiplicative()
    while true do
      local w = op("+") and "+" or op("-") and "-"
      if not w then
        return a
      end
      a = { op = "arith", sign = w, a = a, b = multiplicative() }
    end
  end

  local function range()
    local a = additive()
    if word("to") then
      a = { op = "to", a = a, b = additive() }
    end
    return a
  end

  local function comparison()
    local a = range()
    skip()
    local two, one = sub(text, pos, pos + 1), sub(text, pos, pos)
    if two == "<<" or two == ">>" then
      pos = pos + 2
      out.identity = true
      return { op = "node", sign = two, a = a, b = range() }
    elseif word("is") then
      out.identity = true
      return { op = "node", sign = "is", a = a, b = range() }
    end
    local sign = GENERAL[two] and two or GENERAL[one] and one
    if sign then
      pos = pos + #sign
      return { op = "general", sign = sign, a = a, b = range() }
    end
    for w, s in pairs(VALUE) do
      if word(w) then
        return { op = "value", sign = s, a = a, b = range() }
      end
    end
    return a
  end

  local function conjunction()
    local a = comparison()
    while word("and") do
      a = { op = "and", a = a, b = comparison() }
    end
    return a
  end

  local function disjunction()
    local a = conjunction()
    while word("or") do
      a = { op = "or", a = a, b = conjunction() }
    end
    return a
  end

  -- Clauses -------------------------------------------------------------------------------

  -- $x [as type] [at $i] in | := expr: into list; its variables are in scope after it.
  local function binding(list, kind)
    local prefix, name = variable_name()
    local b = { op = kind }
    if word("as") then
      b.type = sequence_type()
    end
    local ap, an
    if kind == "for" and word("at") then
      ap, an = variable_name()
      if ap == prefix and an == name then
        fail("XQST0089", "two variables of a for are $%s", name)
      end
    end
    if kind == "let" then
      expect(":=")
    else
      expect_word("in")
    end
    b.expr = single()
    b.slot = declare(prefix, name)
    if an then
      b.at = declare(ap, an)
    end
    list[#list + 1] = b
  end

  local function order_by()
    local specs = {}
    repeat
      local spec = { expr = single() }
      if word("descending") then
        spec.desc = true
      else
        word("ascending")
      end
      if word("empty") then
        spec.greatest = word("greatest") or not word("least") and syntax() or false
      end
      if word("collation") and expect_string() ~= CODEPOINT then
        fail("XQST0076", "there is only the codepoint collation")
      end
      specs[#specs + 1] = spec
    until not op(",")
    return { op = "order", specs = specs }
  end

  local function flwor()
    local clauses, outer = {}, scope
    while true do
      local kind = word_before("for", "^%$") and "for" or word_before("let", "^%$") and "let"
      if not kind then
        break
      end
      repeat
        binding(clauses, kind)
      until not op(",")
    end
    if word("where") then
      clauses[#clauses + 1] = { op = "where", expr = single() }
    end
    if word("stable", "order", "by") or word("order", "by") then
      clauses[#clauses + 1] = order_by()
    end
    expect_word("return")
    local node = { op = "flwor", clauses = clauses, result = single() }
    scope = outer
    return node
  end

  function single()
    depth = depth + 1
    if depth > 150 then
      fail("XPST0003", "it is nested too deeply")
    end
    skip()
    local start, node = pos, nil
    if word_before("for", "^%$") or word_before("let", "^%$") then
      pos = start
      node = flwor()
    else
      local q = word_before("some", "^%$") and "some" or word_before("every", "^%$") and "every"
      if q then
        local outer, list = scope, {}
        repeat
          binding(list, "in")
        until not op(",")
        expect_word("satisfies")
        node = { op = q, bindings = list, cond = single() }
        scope = outer
      elseif word_before("if", "^%(") then
        expect("(")
        node = { op = "if", a = expr() }
        expect(")")
        expect_word("then")
        node.b = single()
        expect_word("else")
        node.c = single()
      elseif word_before("typeswitch", "^%(") then
        unsupported("typeswitch")
      else
        node = disjunction()
      end
    end
    depth = depth - 1
    return node
  end

  function expr()
    local e = single()
    if not op(",") then
      return e
    end
    local node = { op = "seq", e }
    repeat
      node[#node + 1] = single()
    until not op(",")
    return node
  end

  -- The prolog ----------------------------------------------------------------------------

  if word("xquery", "version") then
    if expect_string() ~= "1.0" then
      fail("XQST0031", "only XQuery 1.0 is supported")
    end
    if word("encoding") then
      expect_string()
    end
    expect(";")
  end
  local seen = {}
  local function once(what, code)
    if seen[what] then
      fail(code, "%s is declared twice", what)
    end
    seen[what] = true
  end
  while true do
    if word("declare", "namespace") then
      skip()
      local prefix = ncname()
      expect("=")
      local uri = expect_string()
      if prefix == "xml" or prefix == "xmlns" or uri == names.XML_NS then
        fail("XQST0070", 'the namespace prefix "%s" cannot be declared so', prefix)
      end
      once("the namespace prefix " .. prefix, "XQST0033")
      ns[prefix] = uri ~= "" and uri or false
    elseif word("declare", "default", "element", "namespace") then
      once("the default namespace of elements", "XQST0066")
      local uri = expect_string()
      ns[""] = uri ~= "" and uri or false
    elseif word("declare", "default", "function", "namespace") then
      once("the default namespace of functions", "XQST0066")
      fn_ns = expect_string() --[[@as string]]
    elseif word("declare", "default", "collation") then
      if expect_string() ~= CODEPOINT then
        fail("XQST0038", "there is only the codepoint collation")
      end
    elseif word("declare", "boundary-space") then
      once("boundary-space", "XQST0068")
      out.keep_space = word("preserve") or not word("strip") and syntax() or false
    elseif word("declare", "ordering") then
      if not (word("ordered") or word("unordered")) then
        syntax()
      end
    elseif word("declare", "default", "order", "empty") then
      out.empty_greatest = word("greatest") or not word("least") and syntax() or false
    elseif word_before("declare", "^%a") then
      unsupported("declare " .. (name_at(pos) or ""))
    elseif word("import", "schema") or word("import", "module") or word("module", "namespace") then
      unsupported("a module or a schema of an expression")
    else
      break
    end
    expect(";")
  end

  for _, name in ipairs(o.vars or {}) do
    out.vars[name] = declare(nil, name)
  end
  out.body = expr()
  skip()
  if pos <= #text then
    syntax()
  end
  return out
end

return M
