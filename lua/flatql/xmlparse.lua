-- XML text to a tree (9075-14 10.16; W3C's XML 1.0 and 1.1, Namespaces in XML 1.0 and 1.1). No
-- validation. Of a DTD the internal subset is read: its entities are replaced and its attributes'
-- defaults given; an external one is never read, neither from a file nor from the network.
--
-- A node is a table (XQuery's data model):
--   kind      "document", "element", "attribute", "text", "comment" or "pi"
--   parent    the node it is in; none for the root
--   name, prefix, uri    of an element or an attribute: local name, prefix or nil, namespace or nil
--   attrs     an element's attributes, in order; decls its namespace declarations { prefix, uri },
--             the prefix "" for the default one
--   children  of an element or a document
--   value     of the others: their text; name a pi's target
-- A document has version ("1.0" or "1.1"), standalone and decl (whether the text had an XML
-- declaration) too. Texts that touch are one node, CDATA sections are text.
local E = require("flatql.error")
local U8 = require("flatql.utf8util")

local M = {}

local byte, find, sub, match, gsub = string.byte, string.find, string.sub, string.match, string.gsub

M.XML_NS = "http://www.w3.org/XML/1998/namespace"
M.XMLNS_NS = "http://www.w3.org/2000/xmlns/"

local MAX_DEPTH = 2000 -- of elements in each other
local MAX_GROWTH, GROWTH = 1000000, 5 -- what entities may add: bytes, and times the text's length

-- XML 1.0 (fifth edition) and 1.1: the characters beyond ASCII a name begins with, then those it
-- may have besides.
local START = {
  { 0xC0, 0xD6 },
  { 0xD8, 0xF6 },
  { 0xF8, 0x2FF },
  { 0x370, 0x37D },
  { 0x37F, 0x1FFF },
  { 0x200C, 0x200D },
  { 0x2070, 0x218F },
  { 0x2C00, 0x2FEF },
  { 0x3001, 0xD7FF },
  { 0xF900, 0xFDCF },
  { 0xFDF0, 0xFFFD },
  { 0x10000, 0xEFFFF },
}
local MORE = { { 0xB7, 0xB7 }, { 0x300, 0x36F }, { 0x203F, 0x2040 } }

local function within(ranges, cp)
  for _, r in ipairs(ranges) do
    if cp >= r[1] and cp <= r[2] then
      return true
    end
  end
  return false
end

---Whether a code point may begin a name (a colon may not), and whether it may be in one.
---@param cp integer
---@return boolean start, boolean inside
function M.name_char(cp)
  if cp < 128 then
    local c = string.char(cp)
    local start = find(c, "^[A-Za-z_]") ~= nil
    return start, start or find(c, "^[0-9.%-]") ~= nil
  end
  local start = within(START, cp)
  return start, start or within(MORE, cp)
end

---Whether a text is a name without a colon (NCName).
---@param s string
---@return boolean
function M.ncname(s)
  if find(s, "^[A-Za-z_][A-Za-z0-9_.%-]*$") then
    return true
  elseif s == "" or not find(s, "[\128-\255]") or not U8.valid(s) then
    return false
  end
  local i, first = 1, true
  while i <= #s do
    local cp, nxt = U8.read(s, i)
    local start, inside = M.name_char(cp)
    if not (first and start or not first and inside) then
      return false
    end
    i, first = nxt, false
  end
  return true
end

---A qualified name's prefix (nil without one) and local name; nothing when it is no name.
---@param s string
---@return string? prefix, string? name
function M.qname(s)
  local prefix, name = match(s, "^([^:]+):([^:]+)$")
  if prefix then
    if M.ncname(prefix) and M.ncname(name) then
      return prefix, name
    end
    return nil, nil
  end
  return nil, M.ncname(s) and s or nil
end

-- A character reference's text: &#38; or &#x26; without its & and ;.
local function char_ref(ref, v11)
  local hex = match(ref, "^#x(%x+)$")
  local dec = not hex and match(ref, "^#(%d+)$")
  local cp = hex and #hex < 12 and tonumber(hex, 16) or dec and #dec < 12 and tonumber(dec)
  if
    not cp
    or cp > 0x10FFFF
    or cp >= 0xD800 and cp <= 0xDFFF
    or cp == 0xFFFE
    or cp == 0xFFFF
    or cp == 0
    or cp < 32 and not v11 and cp ~= 9 and cp ~= 10 and cp ~= 13
  then
    return nil
  end
  return U8.encode(cp)
end

-- The XML declaration a text begins with: { version, encoding, standalone } and where the rest
-- begins; nil and 1 without one; false for one that is wrong. entity: as an external entity's,
-- which may leave out the version, not the encoding.
local function declaration(s, entity)
  if not find(s, "^<%?xml[ \t\r\n]") then
    return nil, 1
  end
  local stop = find(s, "?>", 6, true)
  if not stop then
    return false, 1
  end
  local rest = sub(s, 6, stop - 1)
  local d = {}
  for _, name in ipairs({ "version", "encoding", "standalone" }) do
    local q, value, after =
      match(rest, "^[ \t\r\n]+" .. name .. "[ \t\r\n]*=[ \t\r\n]*(['\"])(.-)%1()")
    if q then
      d[name], rest = value, sub(rest, after)
    end
  end
  local known = not d.version or find(d.version, "^1%.[0-9]+$")
  if
    not known
    or not find(rest, "^[ \t\r\n]*$")
    or not d.version and not (entity and d.encoding)
    or d.encoding and not find(d.encoding, "^[A-Za-z][A-Za-z0-9._%-]*$")
    or d.standalone and d.standalone ~= "yes" and d.standalone ~= "no"
  then
    return false, 1
  end
  return d, stop + 2
end
M.declaration = declaration

-- UTF-16, big-endian or not, as UTF-8; nil when it is none.
local function from_utf16(s, big)
  if #s % 2 == 1 then
    return nil
  end
  local out, n, i = {}, 0, 1
  while i < #s do
    local a, b = byte(s, i, i + 1)
    local cp = big and a * 256 + b or b * 256 + a
    i = i + 2
    if cp >= 0xDC00 and cp <= 0xDFFF then
      return nil
    elseif cp >= 0xD800 and cp <= 0xDBFF then
      a, b = byte(s, i, i + 1)
      local low = b and (big and a * 256 + b or b * 256 + a)
      if not low or low < 0xDC00 or low > 0xDFFF then
        return nil
      end
      cp = 0x10000 + (cp - 0xD800) * 1024 + low - 0xDC00
      i = i + 2
    end
    n = n + 1
    out[n] = U8.encode(cp)
  end
  return table.concat(out)
end

---A binary string's XML as text: by its byte order mark, else its declaration's encoding, else
---UTF-8. The declaration's encoding, no longer true, is taken out of it. Nil when the bytes are
---not of the encoding, or it is not known.
---@param s string
---@return string?
function M.decode(s)
  local text
  if sub(s, 1, 2) == "\254\255" then
    text = from_utf16(sub(s, 3), true)
  elseif sub(s, 1, 2) == "\255\254" then
    text = from_utf16(sub(s, 3), false)
  elseif sub(s, 1, 4) == "\0<\0?" then
    text = from_utf16(s, true)
  elseif sub(s, 1, 4) == "<\0?\0" then
    text = from_utf16(s, false)
  else
    text = sub(s, 1, 3) == "\239\187\191" and sub(s, 4) or s
    local d = declaration(text, true)
    local enc = d and d.encoding and d.encoding:upper()
    if enc == "ISO-8859-1" or enc == "LATIN1" then
      text = gsub(text, "[\128-\255]", function(c)
        return U8.encode(byte(c))
      end)
    elseif enc == "US-ASCII" or enc == "ASCII" then
      text = not find(text, "[\128-\255]") and text or nil
    elseif enc and enc ~= "UTF-8" and enc ~= "UTF8" then
      return nil
    end
  end
  if not text or not U8.valid(text) then
    return nil
  end
  local d, after = declaration(text, true)
  if d and d.encoding then
    text = ('<?xml version="%s"%s?>'):format(
      d.version or "1.0",
      d.standalone and (' standalone="%s"'):format(d.standalone) or ""
    ) .. sub(text, after)
  end
  return text
end

local PREDEFINED = { lt = "<", gt = ">", amp = "&", quot = '"', apos = "'" }
local SPACE = "^[ \t\n]+"

---@param text string the XML, in UTF-8
---@param o { document: boolean?, strip: boolean? } document: a whole document, else content, which
---may be one too; strip: STRIP WHITESPACE
---@return table document
function M.parse(text, o)
  local document = o.document
  local src -- what is read: the text, or an entity's

  local function fail(pos, msg, ...)
    msg = msg:format(...)
    if pos then
      local _, line = gsub(sub(text, 1, pos), "\n", "")
      msg = ("%s at line %d"):format(msg, line + 1)
    end
    if o.document then
      E.raise("ERROR", "invalid XML document: %s", msg)
    end
    E.raise("ERROR", "invalid XML content: %s", msg)
  end

  if not U8.valid(text) then
    fail(nil, "it is not UTF-8")
  end
  if sub(text, 1, 3) == "\239\187\191" then
    text = sub(text, 4)
  end
  local decl, start = declaration(text, not document)
  if decl == false then
    fail(nil, "its XML declaration is wrong")
  end
  local version = decl and decl.version == "1.1" and "1.1" or "1.0"
  local v11 = version == "1.1"
  if find(text, "\r", 1, true) then
    text = gsub(text, "\r\n?", "\n")
    if v11 then
      text = gsub(text, "\r\194\133", "\n")
    end
    decl, start = declaration(text, not document)
  end
  if v11 then
    text = gsub(gsub(text, "\194\133", "\n"), "\226\128\168", "\n")
  end
  local bad = find(text, "[%z\1-\8\11\12\14-\31]")
    or v11 and (find(text, "\127", 1, true) or find(text, "\194[\128-\159]"))
    or find(text, "\239\191[\190\191]")
  if bad then
    fail(bad, "a character that XML has not")
  end

  local doc = { kind = "document", children = {}, version = version, decl = decl and true or nil }
  doc.standalone = decl and decl.standalone or nil

  local names = {} -- the names met: { prefix or false, local name }
  local function name_of(s, pos)
    local n = names[s]
    if not n then
      local prefix, name = M.qname(s)
      if not name then
        fail(pos, "%q is no name", s)
      end
      n = { prefix or false, name }
      names[s] = n
    end
    return n
  end

  -- The DTD's entities { text } or { external }, and its attributes by element and name:
  -- { list = names in order, [name] = { kind, default } }.
  local entities, attlists = {}, {}
  local grown, limit = 0, MAX_GROWTH + GROWTH * #text

  local function entity(name, pos)
    local e = entities[name]
    if not e then
      fail(pos, "no entity %q", name)
    elseif e.external then
      fail(pos, "the entity %q is external, which is not read", name)
    elseif e.open then
      fail(pos, "the entity %q has itself in it", name)
    end
    grown = grown + #e.text + 1
    if grown > limit then
      fail(pos, "its entities are too long")
    end
    return e
  end

  -- An attribute's value of what is between its quotes.
  local function attribute_value(raw, pos)
    if find(raw, "<", 1, true) then
      fail(pos, "a < in an attribute's value")
    end
    raw = gsub(raw, "[\t\n]", " ")
    if not find(raw, "&", 1, true) then
      return raw
    end
    local out, n, i = {}, 0, 1
    while true do
      local amp = find(raw, "&", i, true)
      n = n + 1
      out[n] = sub(raw, i, amp and amp - 1 or #raw)
      if not amp then
        break
      end
      local ref, after = match(raw, "^([^;&%s]+);()", amp + 1)
      if not ref then
        fail(pos, "an & that begins no reference")
      end
      n = n + 1
      if byte(ref) == 35 then
        out[n] = char_ref(ref, v11) or fail(pos, "no character &%s;", ref)
      elseif PREDEFINED[ref] then
        out[n] = PREDEFINED[ref]
      else
        local e = entity(ref, pos)
        e.open = true
        out[n] = attribute_value(e.text, pos)
        e.open = nil
      end
      i = after
    end
    return table.concat(out)
  end

  local function space(i)
    local _, stop = find(src, SPACE, i)
    return stop and stop + 1 or i
  end

  local buffer, nbuffer = {}, 0 -- the text read last, to go into one node
  local function flush(into)
    if nbuffer > 0 then
      local value = table.concat(buffer, "", 1, nbuffer)
      nbuffer = 0
      if value ~= "" then
        into.children[#into.children + 1] = { kind = "text", value = value, parent = into }
      end
    end
  end

  local function comment(i, into)
    local stop = find(src, "--", i + 4, true)
    if not stop or byte(src, stop + 2) ~= 62 then
      fail(i, "a comment that has no end, or -- in it")
    end
    if into then
      flush(into)
      into.children[#into.children + 1] =
        { kind = "comment", value = sub(src, i + 4, stop - 1), parent = into }
    end
    return stop + 3
  end

  local function instruction(i, into)
    local stop = find(src, "?>", i + 2, true)
    local target, value = match(src, "^([^%s?]+)[ \t\n]*()", i + 2)
    if not stop or not target or not M.ncname(target) then
      fail(i, "a processing instruction that has no end or no name")
    elseif target:lower() == "xml" then
      fail(i, "an XML declaration that is not at the beginning")
    elseif value <= stop and value == i + 2 + #target and value ~= stop then
      fail(i, "a processing instruction that has no name")
    end
    if into then
      flush(into)
      into.children[#into.children + 1] =
        { kind = "pi", name = target, value = sub(src, value, stop - 1), parent = into }
    end
    return stop + 2
  end

  -- The namespaces in scope where the parser is: prefix, "" for the default one, to URI or false.
  local scope = { xml = M.XML_NS, [""] = false }

  -- What an element declared goes out of scope: { prefix, what it was before }, ...
  local function undo(before)
    for k = #before, 1, -1 do
      scope[before[k][1]] = before[k][2]
    end
  end

  local depth = 0

  -- An element's start tag at i: the element, where the tag ends, whether it is the whole one,
  -- what its end undoes.
  local function start_tag(i, parent)
    local raw, p = match(src, "^([^%s/>=<&'\"]+)()", i + 1)
    if not raw then
      fail(i, "a < that begins no tag")
    end
    local own = name_of(raw, i)
    local el = { kind = "element", parent = parent, children = {}, attrs = {}, raw = raw }
    local found, seen, empty = {}, {}, false
    while true do
      local q = space(p)
      local c = byte(src, q)
      if c == 62 then
        p = q + 1
        break
      elseif c == 47 and byte(src, q + 1) == 62 then
        p, empty = q + 2, true
        break
      elseif q == p then
        fail(q, "the tag of %q is not closed", raw)
      end
      local name, quote, at = match(src, "^([^%s/>=<&'\"]+)[ \t\n]*=[ \t\n]*(['\"])()", q)
      local stop = quote and find(src, quote, at, true)
      if not stop then
        fail(q, "an attribute of %q without a name or a value", raw)
      elseif seen[name] then
        fail(q, "the attribute %q is there twice", name)
      end
      seen[name] = true
      found[#found + 1] = { name, attribute_value(sub(src, at, stop - 1), q) }
      p = stop + 1
    end
    local defs = attlists[raw]
    for _, a in ipairs(defs and found or {}) do
      local d = defs[a[1]]
      if d and d.kind ~= "CDATA" then
        a[2] = gsub(gsub(gsub(a[2], " +", " "), "^ ", ""), " $", "")
      end
    end
    for _, name in ipairs(defs and defs.list or {}) do
      if not seen[name] and defs[name].default then
        found[#found + 1] = { name, defs[name].default }
      end
    end
    -- its namespaces, then the names
    local before = {}
    for _, a in ipairs(found) do
      local prefix = a[1] == "xmlns" and "" or match(a[1], "^xmlns:(.*)$")
      if prefix then
        local uri = a[2]
        if prefix ~= "" and not M.ncname(prefix) then
          fail(i, "%q is no name", a[1])
        elseif
          prefix == "xmlns"
          or (prefix == "xml") ~= (uri == M.XML_NS)
          or uri == M.XMLNS_NS
          or uri == "" and prefix ~= "" and not v11
        then
          fail(i, "the namespace prefix %q cannot be declared so", prefix)
        end
        el.decls = el.decls or {}
        before[#before + 1] = { prefix, scope[prefix] }
        scope[prefix] = uri ~= "" and uri or false
        if prefix ~= "xml" then
          el.decls[#el.decls + 1] = { prefix, uri }
        end
        a.decl = true
      end
    end
    el.name, el.prefix = own[2], own[1] or nil
    el.uri = scope[own[1] or ""] or nil
    if own[1] and not el.uri then
      fail(i, "the namespace prefix %q is not declared", own[1])
    end
    local expanded = {}
    for _, a in ipairs(found) do
      if not a.decl then
        local n = name_of(a[1], i)
        local uri = n[1] and scope[n[1]] or nil
        if n[1] and not uri then
          fail(i, "the namespace prefix %q is not declared", n[1])
        end
        local key = (uri or "") .. "\0" .. n[2]
        if expanded[key] then
          fail(i, "the attribute %q is there twice", a[1])
        end
        expanded[key] = true
        el.attrs[#el.attrs + 1] = {
          kind = "attribute",
          name = n[2],
          prefix = n[1] or nil,
          uri = uri,
          value = a[2],
          parent = el,
        }
      end
    end
    return el, p, empty, before
  end

  -- What is in base, from i to the end of src.
  local function content(i, base)
    local cur, stack = base, {}
    local top = document and base == doc
    while true do
      local at = find(src, "[<&]", i)
      local stop = at and at - 1 or #src
      if stop >= i then
        local piece = sub(src, i, stop)
        if top and cur == doc then
          if find(piece, "[^ \t\n]") then
            fail(i, "text outside its element")
          end
        else
          if find(piece, "]]>", 1, true) then
            fail(i, "]]> in text")
          end
          nbuffer = nbuffer + 1
          buffer[nbuffer] = piece
        end
      end
      if not at then
        break
      end
      local c = byte(src, at + 1)
      if byte(src, at) == 38 then
        local ref, after = match(src, "^([^;&<%s]+);()", at + 1)
        if not ref then
          fail(at, "an & that begins no reference")
        elseif top and cur == doc then
          fail(at, "a reference outside its element")
        end
        if byte(ref) == 35 or PREDEFINED[ref] then
          nbuffer = nbuffer + 1
          buffer[nbuffer] = PREDEFINED[ref]
            or char_ref(ref, v11)
            or fail(at, "no character &%s;", ref)
        else
          local e, outer = entity(ref, at), src
          e.open, src = true, e.text
          content(1, cur)
          e.open, src = nil, outer
        end
        i = after
      elseif c == 47 then
        local raw, after = match(src, "^([^%s>]*)[ \t\n]*>()", at + 2)
        if cur == base or raw ~= cur.raw then
          fail(at, "the end tag of %q, which is not open", raw or "")
        end
        flush(cur)
        cur.raw, cur = nil, cur.parent
        undo(table.remove(stack))
        depth = depth - 1
        i = after
      elseif c == 33 then
        if sub(src, at, at + 3) == "<!--" then
          i = comment(at, cur)
        elseif sub(src, at, at + 8) == "<![CDATA[" and not (top and cur == doc) then
          local close = find(src, "]]>", at + 9, true)
          if not close then
            fail(at, "a CDATA section that has no end")
          end
          nbuffer = nbuffer + 1
          buffer[nbuffer] = sub(src, at + 9, close - 1)
          i = close + 3
        else
          fail(at, "a declaration that cannot be here")
        end
      elseif c == 63 then
        i = instruction(at, cur)
      else
        flush(cur)
        if top and cur == doc then
          if doc.root then
            fail(at, "more than one element at its top")
          end
        end
        local el, after, empty, before = start_tag(at, cur)
        if top and cur == doc then
          doc.root = el
        end
        cur.children[#cur.children + 1] = el
        i = after
        if empty then
          el.raw = nil
          undo(before)
        else
          depth = depth + 1
          if depth > MAX_DEPTH then
            fail(at, "its elements are too deep in each other")
          end
          stack[#stack + 1] = before
          cur = el
        end
      end
    end
    if cur ~= base then
      fail(#src, "the element %q has no end", cur.raw)
    end
  end

  -- The DTD ------------------------------------------------------------------------------

  local subset
  -- PUBLIC "x" "y" or SYSTEM "y" at i: where it ends, nil without one.
  local function external(i, public_only)
    local kind = match(src, "^(%u+)[ \t\n]", i)
    if kind ~= "SYSTEM" and kind ~= "PUBLIC" then
      return nil
    end
    local p = space(i + 6)
    for k = 1, kind == "PUBLIC" and 2 or 1 do
      local after = match(src, "^'[^']*'()", p) or match(src, '^"[^"]*"()', p)
      if not after then
        if k == 2 and public_only then
          break
        end
        fail(i, "a DTD's %s without its literal", kind)
      end
      p = space(after)
    end
    return p
  end

  local function entity_decl(i)
    local p = space(i + 8) ---@type any
    local parameter = match(src, "^%%[ \t\n]+()", p)
    p = parameter or p
    local name, after = match(src, "^([^%s\"'%%<>&;]+)[ \t\n]+()", p)
    if p == i + 8 or not name or not M.ncname(name) then
      fail(i, "an entity's declaration without a name")
    end
    local quote = match(src, "^['\"]", after)
    local e
    if quote then
      local stop = find(src, quote, after + 1, true)
      if not stop then
        fail(i, "the entity %q has no end", name)
      end
      local value = sub(src, after + 1, stop - 1)
      if find(value, "%", 1, true) then
        fail(i, "a %% in the entity %q", name)
      end
      value = gsub(value, "&(#[^;&]*);?", function(ref)
        return char_ref(ref, v11) or fail(i, "no character &%s;", ref)
      end)
      e, p = { text = value }, space(stop + 1)
    else
      p = external(after) or fail(i, "the entity %q has no value", name)
      e = { external = true }
      local unparsed = match(src, "^NDATA[ \t\n]+[^%s>]+[ \t\n]*()", p)
      p = not parameter and unparsed or p
    end
    if byte(src, p) ~= 62 then
      fail(i, "the declaration of the entity %q is not closed", name)
    end
    local key = parameter and "%" .. name or name
    if not entities[key] and not PREDEFINED[key] then
      entities[key] = e
    end
    return p + 1
  end

  local KINDS = {
    CDATA = true,
    ID = true,
    IDREF = true,
    IDREFS = true,
    ENTITY = true,
    ENTITIES = true,
    NMTOKEN = true,
    NMTOKENS = true,
  }

  local function attlist_decl(i)
    local el, p = match(src, "^[ \t\n]+([^%s>]+)()", i + 9)
    if not el or not M.qname(el) and not select(2, M.qname(el)) then
      fail(i, "an attribute list without an element's name")
    end
    local defs = attlists[el] or { list = {} }
    attlists[el] = defs
    while true do
      p = space(p)
      if byte(src, p) == 62 then
        return p + 1
      end
      local name, at = match(src, "^([^%s>]+)[ \t\n]+()", p)
      local kind = name and match(src, "^%u+", at)
      local after = name and match(src, "^%([^()]*%)()", at)
      if not after and kind == "NOTATION" then
        after = match(src, "^NOTATION[ \t\n]+%([^()]*%)()", at)
      elseif not after and KINDS[kind] then
        after = at + #kind
      end
      after = after and match(src, "^[ \t\n]+()", after)
      if not after or not select(2, M.qname(name)) then
        fail(i, "a wrong attribute in the list of %q", el)
      end
      local d = { kind = kind or "enumeration" }
      local word, stop = match(src, "^#(%u+)()", after)
      if word == "REQUIRED" or word == "IMPLIED" then
        p = stop
      else
        after = word == "FIXED" and space(stop) or after
        local quote = match(src, "^['\"]", after)
        local close = quote and find(src, quote, after + 1, true)
        if word and word ~= "FIXED" or not close then
          fail(i, "the attribute %q has a wrong default", name)
        end
        d.default = attribute_value(sub(src, after + 1, close - 1), i)
        if d.kind ~= "CDATA" then
          d.default = gsub(gsub(gsub(d.default, " +", " "), "^ ", ""), " $", "")
        end
        p = close + 1
      end
      if not defs[name] then
        defs[name] = d
        defs.list[#defs.list + 1] = name
      end
    end
  end

  -- Declarations from i on, to the ] of the subset or the end of a parameter entity.
  function subset(i, inner)
    while true do
      i = space(i)
      local c = byte(src, i)
      if not c then
        if not inner then
          fail(#src, "a DTD that has no end")
        end
        return i
      elseif c == 93 and not inner then
        return i + 1
      elseif c == 37 then
        local name, after = match(src, "^([^;%s]+);()", i + 1)
        if not name then
          fail(i, "a wrong declaration in the DTD")
        end
        local e, outer = entity("%" .. name, i), src
        e.open, src = true, e.text
        subset(1, true)
        e.open, src = nil, outer
        i = after
      elseif sub(src, i, i + 3) == "<!--" then
        i = comment(i)
      elseif sub(src, i, i + 1) == "<?" then
        i = instruction(i)
      elseif sub(src, i, i + 7) == "<!ENTITY" then
        i = entity_decl(i)
      elseif sub(src, i, i + 8) == "<!ATTLIST" then
        i = attlist_decl(i)
      else
        local after = match(src, "^<!ELEMENT[ \t\n]+[^%s>]+[ \t\n]+EMPTY[ \t\n]*>()", i)
          or match(src, "^<!ELEMENT[ \t\n]+[^%s>]+[ \t\n]+ANY[ \t\n]*>()", i)
          or match(src, "^<!ELEMENT[ \t\n]+[^%s>]+[ \t\n]+%([^<>\"']*[)*+?][ \t\n]*>()", i)
        if not after and find(src, "^<!NOTATION[ \t\n]+[^%s>]+[ \t\n]", i) then
          local p = external(match(src, "^<!NOTATION[ \t\n]+[^%s>]+[ \t\n]+()", i), true)
          after = p and byte(src, p) == 62 and p + 1
        end
        i = after or fail(i, "a wrong declaration in the DTD")
      end
    end
  end

  local function doctype(i)
    local name, p = match(src, "^<!DOCTYPE[ \t\n]+([^%s>%[]+)[ \t\n]*()", i)
    if not name or not select(2, M.qname(name)) then
      fail(i, "a DTD without a name")
    end
    p = external(p) or p
    if byte(src, p) == 91 then
      p = space(subset(p + 1))
    end
    if byte(src, p) ~= 62 then
      fail(i, "a DTD that has no end")
    end
    return p + 1
  end

  src = text
  -- What may be before a DTD; content with one is a document (XQuery's document nodes).
  local before = space(start)
  while true do
    if sub(src, before, before + 3) == "<!--" then
      before = space(comment(before))
    elseif find(src, "^<%?", before) then
      before = space(instruction(before))
    else
      break
    end
  end
  if sub(src, before, before + 8) == "<!DOCTYPE" then
    document = true
    src = sub(src, 1, before - 1)
    content(start, doc)
    src = text
    content(doctype(before), doc)
    doc.dtd = true
  else
    content(start, doc)
  end
  if document and not doc.root then
    fail(nil, "it has no element")
  end
  flush(doc)
  doc.root = nil
  if o.strip then
    M.strip(doc)
  end
  return doc
end

---Takes away the texts that are only spaces (10.16 GR 8), but in elements xml:space="preserve".
---@param doc table
function M.strip(doc)
  local function go(node, strip)
    for _, a in ipairs(node.attrs or {}) do
      if a.name == "space" and a.uri == M.XML_NS then
        if a.value == "preserve" then
          strip = false
        elseif a.value == "default" then
          strip = true
        end
      end
    end
    local kept, n = {}, 0
    for _, c in ipairs(node.children) do
      if not (strip and c.kind == "text" and not find(c.value, "[^ \t\r\n]")) then
        n = n + 1
        kept[n] = c
        if c.kind == "element" then
          go(c, strip)
        end
      end
    end
    node.children = kept
  end
  go(doc, true)
end

return M
