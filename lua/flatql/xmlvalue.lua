-- XML values (9075-14 4.2): { s = text } or { doc = tree } types.XML_MT, one made of the other when
-- it is asked for. A value read of a text keeps the text as it was written, as PostgreSQL's does;
-- the standard writes it anew. raw: a text from a file, of which nothing is known yet: it is read,
-- and may turn out to be no XML, at its first use.
--
-- Those are the values of type XML(CONTENT) and XML(DOCUMENT), a document node. One of
-- XML(SEQUENCE) may be any XQuery sequence: { seq = items }, its items nodes of trees and atomic
-- values (xmlatomic.lua); a sequence of only a document node is a value of the first kind.
local E = require("flatql.error")
local T = require("flatql.types")
local parse = require("flatql.xmlparse")
local write = require("flatql.xmlwrite")

local M = {}

local MT = T.XML_MT
local unpack = rawget(_G, "unpack") or rawget(table, "unpack") -- 5.1 / 5.2+

-- Spaces around a document are no text of it (10.16), whichever way it was read: whether it was
-- parsed as one is not kept in a file.
local function unpadded(doc)
  local out, elements = {}, 0
  for _, c in ipairs(doc.children) do
    if c.kind == "element" then
      elements = elements + 1
    elseif c.kind == "text" and c.value:find("[^ \t\r\n]") then
      return
    end
    if c.kind ~= "text" then
      out[#out + 1] = c
    end
  end
  if elements == 1 then
    doc.children = out
  end
end

-- The trees of the texts used last, which several functions of a row, and several uses of one
-- value, share: of two lots, the older one goes.
local LOT = 64
local young, old, count = {}, {}, 0

---The document node of a value: its children are the content.
---@param v table
---@return table
function M.tree(v)
  local doc = rawget(v, "doc") or young[v] or old[v]
  if not doc and rawget(v, "seq") then
    doc = M.document(v.seq)
  elseif not doc then
    doc = parse.parse(v.s, {})
    unpadded(doc)
  end
  if not rawget(v, "doc") and not young[v] then
    count = count + 1
    if count > LOT then
      young, old, count = {}, young, 1
    end
    young[v] = doc
  end
  return doc
end

---The text of a value made of a tree (types.XML_MT).
---@param v table
---@return string
function M.text(v)
  local doc = M.tree(v)
  local s = write.write({ doc })
  if doc.version == "1.1" and s:find("&#%d+;") then
    s = '<?xml version="1.1"?>' .. s
  end
  return s
end

---A value of a text.
---@param s string
---@param o { document: boolean?, strip: boolean? }? xmlparse.lua's
---@return table
function M.of_text(s, o)
  local doc = parse.parse(s, o or {})
  if o and o.strip then
    return setmetatable({ doc = doc }, MT)
  end
  return setmetatable({ s = s }, MT)
end

---A value of a document node.
---@param doc table
---@return table
function M.of_tree(doc)
  return setmetatable({ doc = doc }, MT)
end

---A document node with a sequence's items in it (6.13, and what is written of a sequence, 10.15).
---@param items table[]
---@return table
function M.document(items)
  local doc = { kind = "document", children = {} }
  require("flatql.xmlmap").append(doc, doc, setmetatable({ seq = items }, MT), {})
  return doc
end

---A value of a sequence.
---@param items table[]
---@return table
function M.of_items(items)
  if items[1] and not items[2] and items[1].kind == "document" then
    return M.of_tree(items[1])
  end
  return setmetatable({ seq = items }, MT)
end

---The items of a value.
---@param v table
---@return table[]
function M.items(v)
  return rawget(v, "seq") or { M.tree(v) }
end

---Whether a value is a document node, not another sequence (8.2).
---@param v table
---@return boolean
function M.is_content(v)
  return not rawget(v, "seq")
end

-- A sequence in a file, and wherever values are JSON: a list of {"element": "<a/>"},
-- {"xs:integer": "1"} and the like; an attribute is written as an element a that has only it, a
-- QName as {uri}prefix:name.

local function atomic()
  return require("flatql.xmlatomic")
end

---@param v table
---@return string
function M.json_text(v)
  local quote = require("flatql.jsonvalue").quote
  local out = {}
  for i, x in ipairs(M.items(v)) do
    local kind, s = x.kind, x.value
    if kind == "document" then
      s = M.of_tree(x).s
    elseif kind == "element" then
      s = write.write({ x })
    elseif kind == "pi" then
      s = x.name .. (s ~= "" and " " .. s or "")
    end
    if kind == "attribute" then
      s = write.write({ { kind = "element", name = "a", attrs = { x }, children = {} } })
    elseif kind == "atomic" then
      kind, s = "xs:" .. x.type, atomic().text(x)
      s = x.type == "QName" and x.v[3] and "{" .. x.v[3] .. "}" .. s or s
    end
    out[i] = ("{%s:%s}"):format(quote(kind), quote(s))
  end
  return "[" .. table.concat(out, ",") .. "]"
end

local function not_stored()
  E.raise("ERROR", "invalid XML content: a file's sequence is a list of items by their kinds")
end

-- An atomic value of its type's name and text.
local function of_atomic(name, s)
  if name == "QName" then
    local uri, prefix, local_name = s:match("^{([^}]*)}(.-):?([^:]+)$")
    if not uri then
      prefix, local_name = s:match("^(.-):?([^:]+)$")
    end
    if not local_name then
      not_stored()
    end
    return atomic().new(name, { prefix ~= "" and prefix or nil, local_name, uri })
  elseif not atomic().PARENT[name] then
    not_stored()
  end
  return atomic().read(s, name) or not_stored()
end

---The value of that JSON.
---@param node table json.lua's tree
---@return table
function M.of_json(node)
  if node.t ~= "a" then
    not_stored()
  end
  local items = {}
  for i = 1, node.n do
    local x = node[i]
    local kind = x.t == "o" and x.keys[1] ---@type any
    local s = kind and x.map[kind].t == "s" and x.map[kind].v
    if not s then
      not_stored()
    elseif kind == "document" then
      items[i] = M.tree(M.of_text(s))
    elseif kind == "element" or kind == "attribute" then
      local e = M.tree(M.of_text(s)).children[1]
      if e and e.kind == "element" and kind == "attribute" then
        e = e.attrs[1]
      end
      if not e or e.kind ~= kind then
        not_stored()
      end
      e.parent = nil
      items[i] = e
    elseif kind == "pi" then
      local name, value = s:match("^(%S+) ?(.*)$")
      items[i] = { kind = kind, name = name or not_stored(), value = value }
    elseif kind == "text" or kind == "comment" then
      items[i] = { kind = kind, value = s }
    elseif kind:find("^xs:") then
      items[i] = of_atomic(kind:sub(4), s)
    else
      not_stored()
    end
  end
  return M.of_items(items)
end

---A value to be stored: none of its nodes is in another one, as after it is read from a file.
---@param v table
---@return table
function M.alone(v)
  local out
  for i, x in ipairs(rawget(v, "seq") or {}) do
    if x.parent then
      out = out or { unpack(v.seq) }
      out[i] = require("flatql.xmlmap").detached(x)
    end
  end
  return out and M.of_items(out) or v
end

---A text from a file, not looked at.
---@param s string
---@return table
function M.raw(s)
  return setmetatable({ s = s, raw = true }, MT)
end

---Whether a value is a document (8.3): one element, with only comments and processing instructions
---beside it.
---@param v table
---@return boolean
function M.is_document(v)
  if rawget(v, "seq") then
    return false
  end
  local n = 0
  for _, c in ipairs(M.tree(v).children) do
    if c.kind == "element" then
      n = n + 1
    elseif c.kind == "text" then
      return false
    end
  end
  return n == 1
end

---CAST(v AS XML) of a value that is not NULL: text by the session's XML option.
---@param v any
---@return table
function M.cast(v)
  if T.is_xml(v) then
    return v
  elseif type(v) ~= "string" then
    E.raise("ERROR", "cannot cast type %s to xml", T.type_name(v))
  end
  return M.of_text(v, { document = T.xml_document })
end

---What a value of a type is made (6.5 GR, 10.2): one of a text not looked at yet is read, and an
---error raised when it is none of the type.
---@param modifier string? DOCUMENT, CONTENT or SEQUENCE; CONTENT without it
---@return fun(v: table, cast: boolean?, loose: boolean?): table loose: from a file
function M.limit(modifier)
  return function(v, cast, loose)
    if rawget(v, "raw") then
      if modifier == "SEQUENCE" and v.s:find("^%s*%[") then
        return M.of_json(T.json_tree(T.json(v.s)))
      elseif loose then
        return v
      end
      v = M.of_text(v.s, { document = T.xml_document })
    end
    if loose then
      return v
    elseif modifier == "SEQUENCE" then
      return cast == false and M.alone(v) or v -- (false: into a column, types.lua store)
    elseif modifier == "DOCUMENT" and not M.is_document(v) then
      E.raise("ERROR", "not an XML document")
    elseif not M.is_content(v) then
      E.raise("ERROR", "not an XQuery document node")
    end
    return v
  end
end

return M
