-- XML values (9075-14 4.2): { s = text } or { doc = tree } types.XML_MT, one made of the other when
-- it is asked for. A value read of a text keeps the text as it was written, as PostgreSQL's does;
-- the standard writes it anew. raw: a text from a file, of which nothing is known yet: it is read,
-- and may turn out to be no XML, at its first use.
local E = require("flatql.error")
local T = require("flatql.types")
local parse = require("flatql.xmlparse")
local write = require("flatql.xmlwrite")

local M = {}

local MT = T.XML_MT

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
  if not doc then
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
  local s = write.write({ v.doc })
  if v.doc.version == "1.1" and s:find("&#%d+;") then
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

---A value to be stored in a column: one of a text is read first.
---@param v table
---@return table
function M.checked(v)
  if rawget(v, "raw") then
    return M.of_text(v.s, { document = T.xml_document })
  end
  return v
end

return M
