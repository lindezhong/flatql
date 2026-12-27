-- What SQL has as XML (9075-14 clause 9): the XML names of identifiers (9.1), the texts and nodes
-- of values (9.8).
local E = require("flatql.error")
local T = require("flatql.types")
local U8 = require("flatql.utf8util")
local parse = require("flatql.xmlparse")

local M = {}

local NULL = T.NULL
local find, format = string.find, string.format

M.XSI_NS = "http://www.w3.org/2001/XMLSchema-instance"
M.XSD_NS = "http://www.w3.org/2001/XMLSchema"
M.SQLXML_NS = "http://standards.iso.org/iso/9075/2003/sqlxml"

-- Whether a character may be the first of an XML name, or another one.
function M.fits(cp, first)
  local start, inside = parse.name_char(cp)
  return first and start or not first and inside
end

---The XML name of an SQL identifier (9.1): characters a name cannot have become _xHHHH_.
---@param s string
---@param full boolean? fully escaped: a colon and an xml at the beginning too
---@return string
function M.name(s, full)
  local out, i, n = {}, 1, #s
  local function escaped(cp)
    return format(cp < 0x10000 and "_x%04X_" or "_x%06X_", cp)
  end
  if full and s:sub(1, 3):lower() == "xml" then
    out[1], i = escaped(s:byte()), 2
  end
  while i <= n do
    local cp, after = U8.read(s, i)
    local c = s:sub(i, after - 1)
    if c == ":" then
      c = (full or i == 1) and escaped(cp) or c
    elseif c == "_" and s:sub(after, after) == "x" or not M.fits(cp, i == 1) then
      c = escaped(cp)
    end
    out[#out + 1], i = c, after
  end
  return table.concat(out)
end

-- An interval as xs:duration has it: P1Y2M, P3DT4H5M6.5S.
local function duration(v)
  local sign = (v.m < 0 or v.d < 0 or v.us < 0) and -1 or 1
  local months, days, us = v.m * sign, v.d * sign, v.us * sign
  if months < 0 or days < 0 or us < 0 then
    E.raise("ERROR", "interval out of range: %s has both signs, which XML does not have", v.s)
  end
  local function whole(a, b)
    return (a - a % b) / b, a % b
  end
  local out = {}
  local function put(n, unit)
    if n ~= 0 then
      out[#out + 1] = format("%.0f%s", n, unit)
    end
  end
  local years, hours, minutes
  years, months = whole(months, 12)
  put(years, "Y")
  put(months, "M")
  put(days, "D")
  if us ~= 0 then
    out[#out + 1] = "T"
    hours, us = whole(us, 3600000000)
    minutes, us = whole(us, 60000000)
    put(hours, "H")
    put(minutes, "M")
    local seconds, micro = whole(us, 1000000)
    if micro ~= 0 then
      out[#out + 1] = format("%.0f.%06.0f", seconds, micro):gsub("0+$", "") .. "S"
    else
      put(seconds, "S")
    end
  end
  return (sign < 0 and "-P" or "P") .. (out[1] and table.concat(out) or "T0S")
end

---The text of a value of a type that is neither XML nor made of others (9.8 GR 7 a to h).
---@param v any
---@param hex boolean? how a binary string is written; else in base64
---@return string
function M.text(v, hex)
  local t = type(v)
  if t == "string" then
    if find(v, "%z") or find(v, "\239\191[\190\191]") then
      E.raise("ERROR", "SQL/XML mapping error: a text has a character that XML has not")
    end
    return v
  elseif T.is_blob(v) then
    return hex and T.hex(v.s) or require("flatql.storage.base64").encode(v.s)
  elseif T.is_datetime(v) then
    if v.k == "interval" then
      return duration(v)
    end
    local s = require("flatql.datetime").json_text(v)
    if find(s, "infinity", 1, true) then
      local what = v.k == "date" and "date" or "timestamp"
      E.raise("ERROR", "%s out of range: XML has no infinite one", what)
    end
    return s
  end
  local s = T.totext(v) --[[@as string]]
  if T.typeof(v) == "real" and find(s, "Inf", 1, true) then
    return (s:gsub("Inf", "INF"))
  end
  return s
end

---Whether a text has characters that only XML 1.1 has.
---@param s string
---@return boolean
local function of_11(s)
  return find(s, "[\1-\8\11\12\14-\31]") ~= nil
end
M.of_11 = of_11

-- An attribute node among an element's content (XQuery 1.0, 3.7.1.3).
local function attribute(node, x)
  if node.kind ~= "element" then
    E.raise("ERROR", "XQuery error: an attribute cannot be in a document node (XPTY0004)")
  elseif node.children[1] then
    E.raise("ERROR", "XQuery error: an attribute after an element's other content (XQTY0024)")
  end
  for _, a in ipairs(node.attrs) do
    if a.name == x.name and (a.uri or "") == (x.uri or "") then
      E.raise("ERROR", "XQuery error: two attributes with the name %s (XQDY0025)", x.name)
    end
  end
  local a = M.copy(x, node)
  node.attrs[#node.attrs + 1] = a
end

---Adds a sequence's items to a node, the doc or an element of it (what an enclosed expression of
---XQuery's constructors adds: its 3.7.1.3).
---@param doc table the document node of the tree
---@param node table
---@param items table[]
---@param before boolean? what was added last was an atomic value: a space is then between two
---@return boolean? before for the next one
function M.append_items(doc, node, items, before)
  for _, x in ipairs(items) do
    local s = x.value
    if x.kind == "atomic" then
      s = require("flatql.xmlatomic").text(x)
      s = before and " " .. s or s
    end
    if x.version == "1.1" or s and of_11(s) then
      doc.version = "1.1"
    end
    before = x.kind == "atomic"
    if before then
      M.add_text(node, s)
    elseif x.kind == "attribute" then
      attribute(node, x)
    elseif x.kind == "document" then
      for _, c in ipairs(x.children) do
        M.adopt(node, c)
      end
    else
      M.adopt(node, x)
    end
  end
  return before
end

---Adds to a node, the doc or an element of it, what a value is as its content (9.8, 10.13 GR 4 c).
---@param doc table the document node of the tree
---@param node table doc or an element
---@param v any not NULL
---@param o { hex: boolean?, null: "nil"|nil } how binary strings and a row's NULLs are written
---@param before boolean? what was added last was an atomic value: a space is then between two
---@return boolean? before for the next one
function M.append(doc, node, v, o, before)
  local list = node.children
  if T.is_xml(v) then
    return M.append_items(doc, node, require("flatql.xmlvalue").items(v), before)
  elseif T.is_collection(v) or T.is_row(v) then
    if v.ty and v.ty.object then
      E.raise("ERROR", "a value of type %s cannot be mapped to XML", v.ty.title)
    end
    for i = 1, v.n do
      local name = v.ty and M.name(v.ty.names[i], true) or "element"
      if v[i] ~= NULL then
        local e = M.element(node, name)
        list[#list + 1] = e
        M.append(doc, e, v[i], o)
      elseif not v.ty or o.null == "nil" then
        local e = M.element(node, name)
        list[#list + 1] = e
        M.nilled(e)
      end
    end
  else
    local s = M.text(v, o.hex)
    if of_11(s) then
      doc.version = "1.1"
    end
    M.add_text(node, s)
  end
end

---A new element, not yet among its parent's children.
---@param parent table?
---@param name string
---@param prefix string?
---@param uri string?
---@return table
function M.element(parent, name, prefix, uri)
  return {
    kind = "element",
    name = name,
    prefix = prefix,
    uri = uri,
    attrs = {},
    children = {},
    parent = parent,
  }
end

---xsi:nil="true" for an element.
function M.nilled(e)
  e.attrs[#e.attrs + 1] =
    { kind = "attribute", name = "nil", prefix = "xsi", uri = M.XSI_NS, value = "true", parent = e }
end

---Adds a text to a node's children, to the last one when that is a text.
function M.add_text(node, s)
  local list = node.children
  local last = list[#list]
  if s == "" then
    return
  elseif last and last.kind == "text" then
    last.value = last.value .. s
  else
    list[#list + 1] = { kind = "text", value = s, parent = node }
  end
end

---A copy of a node with all that is in it.
---@param node table
---@param parent table?
---@return table
local function copy(node, parent)
  local out = {}
  for k, v in pairs(node) do
    out[k] = v
  end
  out.parent = parent
  if node.children then
    out.attrs, out.children = node.attrs and {}, {}
    for i, a in ipairs(node.attrs or {}) do
      out.attrs[i] = copy(a, out)
    end
    for i, c in ipairs(node.children) do
      out.children[i] = copy(c, out)
    end
  end
  return out
end
M.copy = copy

---A copy that is in no other node, with the namespaces declared around it (9075-14 10.18).
---@param node table
---@return table
function M.detached(node)
  local out = copy(node)
  if node.kind == "element" and node.parent then
    local decls = require("flatql.xmlwrite").outer(node)
    if decls[1] then
      for _, d in ipairs(node.decls or {}) do
        decls[#decls + 1] = d
      end
      out.decls = decls
    end
  end
  return out
end

---Adds a copy of a node of another tree to a node's children.
function M.adopt(node, c)
  if c.kind == "text" then
    M.add_text(node, c.value)
  else
    local x = M.detached(c)
    x.parent = node
    node.children[#node.children + 1] = x
  end
end

return M
