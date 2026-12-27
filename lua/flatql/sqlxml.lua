-- The functions of SQL/XML (9075-14), whose syntax parsexml.lua reads: calls with std and opts, as
-- sqljson.lua's.
local E = require("flatql.error")
local T = require("flatql.types")
local parse = require("flatql.xmlparse")
local values = require("flatql.xmlvalue")
local write = require("flatql.xmlwrite")

local M = {}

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
