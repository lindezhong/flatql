-- Character sets (the standard's F461; ISO/IEC 9075-2 4.2.7): which characters a string may have,
-- and in how many octets each is counted. Text is UTF-8 everywhere, in files too: a character set
-- is a condition on it, not another way to store it.
--
-- A type has its character set in its name, "varchar(5) CHARACTER SET latin1" (split). What a
-- value of it may be is part of what its length is (types.lua limit_of): looked at when it is
-- stored and by a CAST, not when it is read from a file.
local E = require("flatql.error")

local M = {}

local byte, find, lower = string.byte, string.find, string.lower

-- The repertoires: whether each character of a text is in it, given that not all are ASCII's
-- graphic ones; for one character of a longer text its code point.
local function latin1(cp)
  return cp >= 0x20 and cp <= 0x7E or cp >= 0xA0 and cp <= 0xFF
end

-- name -> { name, repertoire (its name), has (cp -> boolean; nil: Unicode, every character), octets
-- (of its longest character) }
local SETS = {}

local function set(name, repertoire, octets, has)
  SETS[lower(name)] = { name = name, repertoire = repertoire, octets = octets, has = has }
end

-- The 88 characters of SQL's own language (5.1).
local LANGUAGE = "[%w \"%%&'%(%)%*%+,%-%./:;<=>%?%[%]%^_|{}]"
set("SQL_CHARACTER", "SQL_CHARACTER", 1, function(cp)
  return cp < 0x80 and cp > 0 and find(string.char(cp), LANGUAGE) ~= nil
end)
set("GRAPHIC_IRV", "GRAPHIC_IRV", 1, function(cp)
  return cp >= 0x20 and cp <= 0x7E
end)
set("LATIN1", "LATIN1", 1, latin1)
set("ISO8BIT", "ISO8BIT", 1, function(cp)
  return cp >= 0x01 and cp <= 0xFF
end)
set("UTF8", "UCS", 4)
set("UTF16", "UCS", 4)
set("UTF32", "UCS", 4)
set("SQL_TEXT", "SQL_TEXT", 4)
set("SQL_IDENTIFIER", "SQL_IDENTIFIER", 4)
local SYNONYMS = { ascii_graphic = "graphic_irv", ascii_full = "iso8bit" }

---The names of the built-in ones, in order, without the synonyms.
---@type string[]
M.NAMES = {}
for _, x in pairs(SETS) do
  M.NAMES[#M.NAMES + 1] = x.name
end
table.sort(M.NAMES)

---The built-in character set of a name, or nil.
---@param name string
---@return table?
function M.builtin(name)
  local l = lower(name)
  return SETS[SYNONYMS[l] or l]
end

---The parts of a character set's name as written, without their quotes.
---@param written string [db.]name
---@return string? schema
---@return string name
function M.parts(written)
  local out, i = {}, 1
  while i <= #written do
    local _, to, part = find(written, '^%s*"([^"]*)"%s*%.?%s*', i)
    if not to then
      _, to, part = find(written, "^%s*([^%s%.]+)%s*%.?%s*", i)
    end
    if not to then
      break
    end
    out[#out + 1], i = part, to + 1
  end
  return #out > 1 and out[#out - 1] or nil, out[#out] or written
end

-- The schemas the built-in ones are in: flatql, as the built-in collations, and the standard's.
local HOMES = { flatql = true, information_schema = true }

---The built-in character set of a name as written, or an error.
---@param written string
---@return table
function M.named(written)
  local schema, name = M.parts(written)
  local x = (not schema or HOMES[lower(schema)]) and M.builtin(name)
  if not x then
    name = schema and schema .. "." .. name or name
    E.raise("ERROR", 'character set "%s" does not exist', name)
  end
  ---@cast x table
  return x
end

local parts = {} -- a type's name -> { without its character set, that } or false

---A type's name without its CHARACTER SET, and the character set's as written; the name alone
---without one.
---@param name string
---@return string
---@return string? set
function M.split(name)
  local x = parts[name]
  if x == nil then
    x = false
    local from, to = find(name, "%s+[cC][hH][aA][rR][aA][cC][tT][eE][rR]%s+[sS][eE][tT]%s+")
    -- (the last of the name: ROW(a varchar CHARACTER SET c) and an array of such have none)
    local after = from and name:sub(to + 1):gsub("%s*%.%s*", ".")
    if
      after and (after:match('^[^%s%(%)%[%]",]+%s*$') or after:match('^[^%s"]*"[^"]*"[^%s"]*%s*$'))
    then
      x = { name:sub(1, from - 1), (after:gsub("%s+$", "")) }
      local u = x[1]:upper()
      if require("flatql.types").affinity(x[1]) ~= "TEXT" or u:find("^%s*N") then
        E.raise("ERROR", "character sets are not supported by type %s", x[1])
      end
    end
    parts[name] = x
  end
  if x then
    return x[1], x[2]
  end
  return name, nil
end

---A type's character set, when its name has one.
---@param name string?
---@return table?
function M.of_type(name)
  local _, written = M.split(name or "")
  return written and M.named(written) or nil
end

---An error when a text has a character that a character set has not (22021).
---@param v string
---@param x table
function M.check(v, x)
  local has = x.has
  if not has or x.name ~= "SQL_CHARACTER" and not find(v, "[^ -~]") then
    return
  end
  local U8, i, n = require("flatql.utf8util"), 1, #v
  while i <= n do
    local cp = byte(v, i)
    if cp < 0x80 then
      i = i + 1
    else
      cp, i = U8.read(v, i)
    end
    if not has(cp) then
      E.raise("MISMATCH", "character U+%04X is not in the character set %s", cp, x.name)
    end
  end
end

---SET NAMES text (19.7): the character set of the strings written in the statements given
---directly, without one of their own.
---@param session table
---@param text string
function M.set(session, text)
  local ok, x = pcall(M.named, text)
  if not ok then
    E.raise("ERROR", 'invalid character set name: "%s"', text)
  end
  session.charset = x.name ~= "UTF8" and x or nil
  session.dbs.gen = (session.dbs.gen or 0) + 1 -- prepared statements plan again
end

---Give the strings of a statement given directly the session's character set (charset), and look
---at their characters. The text of a view, a routine or another object that it makes is none of
---them, nor is what it reads: these have other nodes (collation.mark's way).
---@param session table
---@param s table
function M.mark(session, s)
  local x = session.charset
  if s.session_set == x then
    return
  end
  local keeps = require("flatql.collation").keeps
  local seen = {}
  local function walk(node)
    seen[node] = true
    if node.kind == "literal" and node.names then
      if x then
        M.check(node.value, x)
      end
      node.charset = x
      return
    end
    for _, v in pairs(node) do
      if type(v) == "table" and not seen[v] and getmetatable(v) == nil then
        if not (v.kind and keeps(v)) then
          walk(v)
        end
      end
    end
  end
  if not keeps(s) then
    walk(s)
  elseif s.kind == "create_table" and s.as_select then
    walk(s.as_select)
  end
  s.session_set = x
end

return M
