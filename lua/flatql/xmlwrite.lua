-- A tree of xmlparse.lua's nodes to text (9075-14 10.15; W3C's XSLT and XQuery Serialization's XML
-- method), and text to the encodings of XMLSERIALIZE.
local U8 = require("flatql.utf8util")

local M = {}

local byte, find, gsub, rep = string.byte, string.find, string.gsub, string.rep

local TEXT = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ["\r"] = "&#13;" }
local ATTR = {
  ["&"] = "&amp;",
  ["<"] = "&lt;",
  [">"] = "&gt;",
  ['"'] = "&quot;",
  ["\t"] = "&#9;",
  ["\n"] = "&#10;",
  ["\r"] = "&#13;",
}

local function reference(c)
  return ("&#%d;"):format(byte(c))
end

-- The characters XML 1.1 has by references only, and those it would read as line ends.
local function controls(s)
  s = gsub(s, "[\1-\8\11\12\14-\31\127]", reference)
  s = gsub(s, "\194([\128-\159])", reference)
  return (gsub(s, "\226\128\168", "&#8232;"))
end

---Text as XML has it between tags.
---@param s string
---@return string
function M.escape(s)
  if find(s, "[&<>\r\1-\8\11\12\14-\31\127\194\226]") then
    s = controls(gsub(s, "[&<>\r]", TEXT))
  end
  return s
end

---Text as XML has it in an attribute's quotes.
---@param s string
---@return string
function M.escape_attribute(s)
  if find(s, '[&<>"%c\194\226]') then
    s = controls(gsub(s, '[&<>"\t\n\r]', ATTR))
  end
  return s
end

local function qualified(node)
  return node.prefix and node.prefix .. ":" .. node.name or node.name
end

---The namespace declarations of the elements an element is in that are not its own.
---@param node table
---@return table[]
local function outer(node)
  local seen, list = {}, {}
  for _, d in ipairs(node.decls or {}) do
    seen[d[1]] = true
  end
  local up = node.parent
  while up do
    for _, d in ipairs(up.decls or {}) do
      if not seen[d[1]] then
        seen[d[1]] = true
        if d[2] ~= "" then
          list[#list + 1] = d
        end
      end
    end
    up = up.parent
  end
  table.sort(list, function(a, b)
    return a[1] < b[1]
  end)
  return list
end

M.outer = outer

---The text of these nodes. indent: each element that has no text of its own on a line, as libxml2
---does it (PostgreSQL's INDENT).
---@param nodes table[]
---@param indent boolean?
---@param default string? the default namespace where the text goes
---@return string
function M.write(nodes, indent, default)
  local out, n = {}, 0
  local function put(s)
    n = n + 1
    out[n] = s
  end
  local element
  -- The namespaces declared where the writer is: prefix, "" for the default one, to URI.
  local scope = { xml = "", [""] = default }

  local function undo(before)
    for k = #before, 1, -1 do
      scope[before[k][1]] = before[k][2]
    end
  end

  -- The declaration of a name's namespace, when it is not in scope (a tree put together of others
  -- has names whose declarations are elsewhere, 10.13; none is written twice); before: what the
  -- element's end undoes.
  local function declare(prefix, uri, before)
    if (scope[prefix] or "") ~= uri and prefix ~= "xml" then
      before[#before + 1] = { prefix, scope[prefix] }
      scope[prefix] = uri
      put((' xmlns%s="%s"'):format(prefix ~= "" and ":" .. prefix or "", M.escape_attribute(uri)))
    end
  end

  -- level: how deep, for indenting; nil: as it is
  local function node_text(node, level)
    local kind = node.kind
    if kind == "text" then
      put(M.escape(node.value))
    elseif kind == "element" then
      element(node, level)
    elseif kind == "comment" then
      put("<!--" .. node.value .. "-->")
    elseif kind == "pi" then
      put("<?" .. node.name .. (node.value ~= "" and " " .. node.value or "") .. "?>")
    elseif kind == "document" then
      for _, c in ipairs(node.children) do
        node_text(c, level)
      end
    end
  end

  function element(node, level, above)
    local name, before = qualified(node), {}
    put("<" .. name)
    for _, list in ipairs({ above or {}, node.decls or {} }) do
      for _, d in ipairs(list) do
        declare(d[1], d[2], before)
      end
    end
    declare(node.prefix or "", node.uri or "", before)
    for _, a in ipairs(node.attrs) do
      if a.prefix then
        declare(a.prefix, a.uri, before)
      end
    end
    for _, a in ipairs(node.attrs) do
      put(" " .. qualified(a) .. '="' .. M.escape_attribute(a.value) .. '"')
    end
    if not node.children[1] then
      put("/>")
      undo(before)
      return
    end
    put(">")
    for _, c in ipairs(level and node.children or {}) do
      if c.kind == "text" then
        level = nil
      end
    end
    for _, c in ipairs(node.children) do
      if level then
        put("\n" .. rep("  ", level + 1))
      end
      node_text(c, level and level + 1)
    end
    if level then
      put("\n" .. rep("  ", level))
    end
    put("</" .. name .. ">")
    undo(before)
  end

  local list = nodes
  if #nodes == 1 and nodes[1].kind == "document" then
    list = nodes[1].children
  end
  for i, node in ipairs(list) do
    if indent and i > 1 and node.kind ~= "text" then
      put("\n")
    end
    if node.kind == "element" and node.parent and node.parent.kind == "element" then
      element(node, indent and 0 or nil, outer(node))
    else
      node_text(node, indent and 0 or nil)
    end
  end
  return table.concat(out)
end

---Takes away the spaces between elements that INDENT writes anew (libxml2's areBlanks): not an
---element's only text, nor those in an element with other text.
---@param node table
---@return table a copy as far as it differs
function M.unspaced(node)
  local mixed = false
  for _, c in ipairs(node.children) do
    mixed = mixed or c.kind == "text" and find(c.value, "[^ \t\r\n]") ~= nil
  end
  for _, a in ipairs(node.attrs or {}) do
    if a.name == "space" and a.prefix == "xml" and a.value == "preserve" then
      return node
    end
  end
  local kept = {}
  for _, c in ipairs(node.children) do
    if c.kind == "element" then
      kept[#kept + 1] = M.unspaced(c)
    elseif c.kind ~= "text" or mixed or not node.children[2] then
      kept[#kept + 1] = c
    end
  end
  local copy = {}
  for k, v in pairs(node) do
    copy[k] = v
  end
  copy.children = kept
  return copy
end

-- The encodings: their names as a declaration has them, their byte order marks, and what makes
-- their bytes of UTF-8.
local function utf16(big)
  return function(s)
    local out, n, i = {}, 0, 1
    local function unit(x)
      local high, low = math.floor(x / 256), x % 256
      n = n + 1
      out[n] = big and string.char(high, low) or string.char(low, high)
    end
    while i <= #s do
      local cp, nxt = U8.read(s, i)
      if cp >= 0x10000 then
        cp = cp - 0x10000
        unit(0xD800 + math.floor(cp / 1024))
        unit(0xDC00 + cp % 1024)
      else
        unit(cp)
      end
      i = nxt
    end
    return table.concat(out)
  end
end

-- One byte a character up to max; the others as references.
local function narrow(max)
  return function(s)
    local out, n, i = {}, 0, 1
    while i <= #s do
      local cp, nxt = U8.read(s, i)
      n = n + 1
      out[n] = cp <= max and string.char(cp) or ("&#%d;"):format(cp)
      i = nxt
    end
    return table.concat(out)
  end
end

local UTF8 = {
  name = "UTF-8",
  bom = "\239\187\191",
  encode = function(s)
    return s
  end,
}
M.ENCODINGS = {
  UTF8 = UTF8,
  UTF16 = { name = "UTF-16", bom = "\254\255", encode = utf16(true), always = true },
  UTF16BE = { name = "UTF-16BE", bom = "\254\255", encode = utf16(true) },
  UTF16LE = { name = "UTF-16LE", bom = "\255\254", encode = utf16(false) },
  LATIN1 = { name = "ISO-8859-1", bom = "", encode = narrow(255) },
  ASCII = { name = "US-ASCII", bom = "", encode = narrow(127) },
}
for alias, name in pairs({
  ISO88591 = "LATIN1",
  ISO8859_1 = "LATIN1",
  SQL_ASCII = "ASCII",
  SQL_TEXT = "UTF8",
  USASCII = "ASCII",
}) do
  M.ENCODINGS[alias] = M.ENCODINGS[name]
end

return M
