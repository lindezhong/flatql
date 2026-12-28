-- The XML of a workbook's parts, read and edited as text: elements found by name, attributes
-- read and set, character data escaped, so that what flatql does not know stays as it is
-- written. (xmlparse.lua makes trees of any XML; a sheet of a million cells is no tree.)
local M = {}

local U8 = require("flatql.utf8util")

local find, sub, match, gsub, format =
  string.find, string.sub, string.match, string.gsub, string.format

M.MAIN = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
M.HEAD = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\r\n'
M.RELS = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

local NAMED = { lt = "<", gt = ">", amp = "&", quot = '"', apos = "'" }

---Character data as the text it is.
---@param s string
---@return string
function M.unescape(s)
  if not find(s, "&", 1, true) then
    return s
  end
  return (
    gsub(s, "&(#?%w+);", function(ref)
      local hex, dec = match(ref, "^#[xX](%x+)$"), match(ref, "^#(%d+)$")
      local cp = hex and tonumber(hex, 16) or dec and tonumber(dec)
      return cp and cp <= 0x10FFFF and U8.encode(cp) or NAMED[ref]
    end)
  )
end

local ESCAPES = { ["<"] = "&lt;", [">"] = "&gt;", ["&"] = "&amp;", ['"'] = "&quot;" }
ESCAPES["\r"], ESCAPES["\n"], ESCAPES["\t"] = "&#13;", "&#10;", "&#9;"

---Text as character data.
---@param s string
---@return string
function M.escape(s)
  return (gsub(s, "[<>&\r]", ESCAPES))
end

---Text as an attribute's value, without its quotes.
---@param s string
---@return string
function M.escape_attr(s)
  return (gsub(s, '[<>&"\r\n\t]', ESCAPES))
end

---Text of a cell (ST_Xstring): _x000D_ is the character of that number.
---@param s string
---@return string
function M.cell_text(s)
  s = M.unescape(s)
  if not find(s, "_x", 1, true) then
    return s
  end
  return (
    gsub(s, "_x(%x%x%x%x)_", function(hex)
      local cp = tonumber(hex, 16)
      return (cp < 0xD800 or cp > 0xDFFF) and U8.encode(cp) or nil
    end)
  )
end

---A cell's text as ST_Xstring has it: what XML cannot hold as _x0001_, and _x0001_ itself too.
---@param s string
---@return string
function M.of_text(s)
  if find(s, "_x", 1, true) then
    s = gsub(s, "_(x%x%x%x%x_)", "_x005F_%1")
  end
  if find(s, "[%z\1-\8\11\12\13\14-\31]") then
    s = gsub(s, "[%z\1-\8\11\12\13\14-\31]", function(c)
      return format("_x%04X_", c:byte())
    end)
  end
  return M.escape(s)
end

---An attribute of a tag, or of the text of its attributes; nil when it has none.
---@param tag string
---@param name string with its prefix
---@return string?
function M.attr(tag, name)
  local _, e, q = find(tag, "[%s]" .. gsub(name, "[%-%.]", "%%%0") .. "%s*=%s*([\"'])")
  local close = e and find(tag, q, e + 1, true)
  return close and M.unescape(sub(tag, e + 1, close - 1)) or nil
end

---A start tag with an attribute set, or taken out (value nil).
---@param tag string "<c r=...>" or "<c .../>"
---@param name string
---@param value string|number|nil
---@return string
function M.set_attr(tag, name, value)
  local s, e, q = find(tag, "%s+" .. gsub(name, "[%-%.]", "%%%0") .. "%s*=%s*([\"'])")
  local new = value ~= nil and format(' %s="%s"', name, M.escape_attr(tostring(value))) or ""
  if s then
    local close = assert(find(tag, q, e + 1, true))
    return sub(tag, 1, s - 1) .. new .. sub(tag, close + 1)
  end
  local head, tail = match(tag, "^(.-)(%s*/?>)$")
  return head .. new .. tail
end

---The next element of a name from a place on: where it begins and ends, its start tag, and its
---content ("" for <a/>). It is not one that has others of its own name in it.
---@param text string
---@param name string
---@param init integer?
---@return integer? from, integer to, string tag, string inner, integer at where inner begins
function M.element(text, name, init)
  local i = init or 1
  while true do
    local s, e = find(text, "<" .. name, i, true)
    if not s then
      return nil, 0, "", "", 0
    end
    if find(text, "^[%s/>]", e + 1) then
      local close = assert(find(text, ">", e + 1, true))
      local tag = sub(text, s, close)
      if sub(tag, -2) == "/>" then
        return s, close, tag, "", close + 1
      end
      local cs, ce = find(text, "</" .. name .. "%s*>", close + 1)
      if not (cs and ce) then
        return nil, 0, "", "", 0
      end
      return s, ce, tag, sub(text, close + 1, cs - 1), close + 1
    end
    i = e + 1
  end
end

---Every element of a name: from, to, tag, inner, at (M.element's).
---@param text string
---@param name string
---@param init integer?
---@return fun(): integer?, integer, string, string, integer
function M.elements(text, name, init)
  local i = init or 1
  return function()
    local s, e, tag, inner, at = M.element(text, name, i)
    if s then
      i = e + 1
    end
    return s, e, tag, inner, at
  end
end

---The elements at one level of a text, from a place in it: where each begins, its name, where it
---ends; last the end tag of what they are in, with the name "/".
---@param text string
---@param init integer
---@return fun(): integer?, string, integer
function M.children(text, init)
  local i, done = init, false
  return function()
    if done then
      return nil, "", 0
    end
    local s, _, name = find(text, "<(/?[%a_][^%s/>]*)", i)
    if not s then
      return nil, "", 0
    elseif sub(name, 1, 1) == "/" then
      done = true
      return s, "/", s
    end
    ---@cast name -nil
    local depth, at = 0, s
    repeat
      local b, e, close = find(text, "<(/?)[%a_][^>]*>", at)
      if not (b and e) then
        done = true
        return s, name, #text
      end
      if close == "/" then
        depth = depth - 1
      elseif sub(text, e - 1, e - 1) ~= "/" then
        depth = depth + 1
      end
      at = e + 1
    until depth == 0
    i = at
    return s, name, at - 1
  end
end

---A part whose elements have a prefix (<x:row>, as some programs write), without it: the same
---XML, the namespace being the default one.
---@param text string
---@return string
function M.plain(text)
  local p = match(match(text, "<([%a_][^%s/>]*)") or "", "^([%w_%-%.]+):") -- the root's
  local root = p and match(text, "<" .. gsub(p, "[%-%.]", "%%%0") .. ":%w+[^>]*>")
  if not root or not find(root, "xmlns:" .. p, 1, true) or find(root, "%sxmlns=") then
    return text
  end
  local q = gsub(p, "[%-%.]", "%%%0")
  text = gsub(text, "<(/?)" .. q .. ":", "<%1")
  local ns = M.attr(root, "xmlns:" .. p)
  return (
    gsub(text, "^([%s%S]-<%w+)([%s>])", function(a, b)
      return a .. format(' xmlns="%s"', M.escape_attr(ns or "")) .. b
    end, 1)
  )
end

return M
