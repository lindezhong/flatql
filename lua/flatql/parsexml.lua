-- The syntax of SQL/XML (ISO/IEC 9075-14), for parser.lua, whose helpers it gets as p: call nodes
-- with std and opts, as sqlxml.lua describes them. Made at the first use (parser.lua
-- later_parsers).
local T = require("flatql.types")
local write = require("flatql.xmlwrite")

local M = {}

-- The words that end a type's name in XMLSERIALIZE.
local AFTER_TYPE = {}
for w in ("ENCODING VERSION INCLUDING EXCLUDING INDENT NO WITH"):gmatch("%S+") do
  AFTER_TYPE[w] = true
end

function M.new(p)
  local is_kw, is_word, is_op = p.is_kw, p.is_word, p.is_op
  local accept_word, expect_word = p.accept_word, p.expect_word
  local expect_kw, advance, peek, parse_expr = p.expect_kw, p.advance, p.peek, p.parse_expr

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
      o.bom = not (accept_word("NO") or p.accept_kw("NO"))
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
    c.line, c.col = e.line, e.col
    return c
  end

  ---Whether IS is followed by a predicate of XML.
  function P.is_next()
    return is_word("DOCUMENT") and not (is_op("(", 1) or is_op(".", 1))
  end

  ---left IS [NOT] DOCUMENT, the cursor at the word.
  function P.is(left, negated)
    local t = peek()
    advance(1)
    return node("is document", { left }, "is_document", { negated = negated or nil }, t)
  end

  return P
end

return M
