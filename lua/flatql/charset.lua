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

---The built-in character set of a name as written; nil for another (usercharset.lua).
---@param written string
---@return table?
function M.known(written)
  local schema, name = M.parts(written)
  return (not schema or HOMES[lower(schema)]) and M.builtin(name) or nil
end

---The same, or an error.
---@param written string
---@return table
function M.named(written)
  local x = M.known(written)
  if not x then
    local schema, name = M.parts(written)
    name = schema and schema .. "." .. name or name
    E.raise("ERROR", 'character set "%s" does not exist', name)
  end
  ---@cast x table
  return x
end

local parts = {} -- a type's name -> { without its character set, that } or false

-- Whether a text is a name, [db.]c, each part quoted or not, and nothing else.
local function named(s)
  local i = 1
  repeat
    local _, to = find(s, '^"[^"]+"', i)
    if not to then
      _, to = find(s, '^[^%s%(%)%[%]",.]+', i)
    end
    if not to then
      return false
    end
    i = to + 2
  until s:sub(to + 1, to + 1) ~= "."
  return find(s, "^%s*$", i - 1) ~= nil
end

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
    if after and named(after) then
      x = { name:sub(1, from - 1), (after:gsub("%s+$", "")) }
      require("flatql.types").charsets = true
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

---A type's character set, when its name has a built-in one.
---@param name string?
---@return table?
function M.of_type(name)
  local _, written = M.split(name or "")
  return written and M.known(written) or nil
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

-- Octets (OCTET_LENGTH, OCTETS) ---------------------------------------------------------------

-- How a character set counts the octets of a text that is UTF-8 here: those of all of it, and
-- for a place counted in octets the byte of the text its character begins at, with whether it is
-- that character's first; past the end, the byte after it.
local function counted(space, width)
  return {
    space = space, -- the octets of a space
    length = function(s)
      local n, i, skip = 0, 1, require("flatql.utf8util").skip
      while i <= #s do
        n = n + width(byte(s, i))
        i = skip(s, i)
      end
      return n
    end,
    at = function(s, place)
      local n, i, skip = 1, 1, require("flatql.utf8util").skip
      while i <= #s do
        local after = n + width(byte(s, i))
        if place < after then
          return i, place <= n
        end
        n, i = after, skip(s, i)
      end
      return #s + 1, true
    end,
  }
end

local UNITS = {
  UTF16 = counted(2, function(b)
    return b >= 0xF0 and 4 or 2
  end),
  UTF32 = counted(4, function()
    return 4
  end),
}
local SINGLE = counted(1, function()
  return 1
end)

---How a character set counts octets; nil for UTF-8's.
---@param x table?
---@return table?
function M.units(x)
  return x and (UNITS[x.name] or x.octets == 1 and SINGLE) or nil
end

-- The character set of an expression -------------------------------------------------------

-- The functions whose text is a part of their first argument's, or made from it: of its set.
local KEEPS = {}
for name in
  ([[lower upper substr substring trim ltrim rtrim btrim replace lpad rpad overlay
    group_concat string_agg listagg normalize translate_regex substring_regex]]):gmatch("%S+")
do
  KEEPS[name] = true
end
-- Those that give one of their arguments: of the set they all have.
local GIVES = {}
for name in
  ([[coalesce ifnull nullif greatest least likely unlikely likelihood min max any_value
    first_value last_value nth_value lead lag value_of]]):gmatch("%S+")
do
  GIVES[name] = true
end
local FIRST = { nullif = 1, likelihood = 1, nth_value = 1 }

-- The character set of a declared type, a domain's and a distinct type's too.
local function of_name(session, name, home)
  while type(name) == "string" do
    local x = M.of_type(name)
    if x then
      return x
    end
    local dom = session.dbs and require("flatql.domain").of_cast(session, name, home)
    name = dom and dom.base ~= name and dom.base or nil
  end
  return nil
end
M.of_name = of_name

local of

-- The set that all have, nil when two differ (Unicode's); a NULL has none to say.
local function same(list, n, cx)
  local x, any
  for k = 1, n do
    local e = list[k]
    if e and not (e.kind == "literal" and e.value == require("flatql.types").NULL) then
      local y = of(e, cx)
      if any and x ~= y then
        return nil
      end
      x, any = y, true
    end
  end
  return x
end

---The character set of a column of a query (overload.of_column's way), nil when it is UTF8's.
---@param session table
---@param m table
---@return table?
function M.of_column(session, m)
  if m.distinct then
    return of_name(session, m.distinct.base)
  elseif m.type then
    return of_name(session, m.type)
  elseif m.of then
    return M.of_column(session, m.of)
  elseif m.rows or m.parts then
    local x
    for k, p in ipairs(m.rows or m.parts) do
      local y
      if m.rows then
        y = of(p[m.at], m.cx)
      else
        y = M.of_column(session, p)
      end
      if k > 1 and x ~= y then
        return nil
      end
      x = y
    end
    return x
  end
  return m.ast and of(m.ast, m.cx) or nil
end

---The character set of an expression, which is compiled already: a column's or a CAST's declared
---one, a string's own; nil when it is UTF8's, which one without any has too, and || of two.
---@param e table
---@param cx table
---@return table?
function of(e, cx)
  local session, k = cx.session, e.kind
  if k == "literal" then
    return e.charset
  elseif k == "cast" then
    return of_name(session, e.type, e.home or cx.home)
  elseif k == "column" or k == "colref" or k == "routine_param" or k == "field" then
    local renaming = session.renaming
    session.renaming = nil -- (its tokens are noted once)
    local ok, x = pcall(require("flatql.planner").compile, e, cx)
    session.renaming = renaming
    if not ok then
      return nil
    end
    local dom = x.distinct
    return of_name(session, dom and dom.base or x.type, cx.home)
      or x.meta and M.of_column(session, x.meta)
      or nil
  elseif k == "element" then
    -- (of a column, a field or a CAST: another array's type has no character set)
    local a = e.expr
    local name = a.kind == "cast" and a.type ---@type any
    if a.kind == "column" or a.kind == "colref" or a.kind == "routine_param" then
      local ok, x = pcall(require("flatql.planner").compile, a, cx)
      name = ok and (x.type or x.meta and x.meta.type)
    end
    local inner = name and require("flatql.types").collection_type(name)
    return inner and of_name(session, inner, cx.home) or nil
  elseif k == "compiled" then
    return of_name(session, e.x.type, cx.home)
  elseif k == "collate" then
    return of(e.expr, cx)
  elseif k == "binary" and e.op == "||" then
    return same({ e.left, e.right }, 2, cx)
  elseif k == "case" then
    local list = {}
    for i, w in ipairs(e.whens) do
      list[i] = w["then"]
    end
    list[#list + 1] = e["else"]
    return same(list, #list, cx)
  elseif k == "call" then
    local overload = require("flatql.overload")
    local r = overload.noted(e)
    local name, args = lower(e.name), e.args or {}
    if e.std == "translate" then
      local to = require("flatql.translation").type_of(session, e, cx.home)
      return of_name(session, to)
    elseif r then
      return of_name(session, r.row[5], r.sc)
    elseif e.opts and type(e.opts.returning) == "table" then
      return of_name(session, e.opts.returning.type, e.home or cx.home)
    elseif KEEPS[name] then
      local at = name:find("_regex$") and e.opts and e.opts.text or 1
      return args[at] and of(args[at], cx)
    elseif GIVES[name] then
      return same(args, FIRST[name] or #args, cx)
    end
  elseif k == "subquery" then
    local cols = require("flatql.overload").columns(e)
    return cols and cols[1] and not e.array and M.of_column(session, cols[1]) or nil
  end
  return nil
end
M.of = of

---How a call that counts octets counts those of its text; nil for UTF-8's, and another call.
---@param e table
---@param cx table
---@return table?
function M.of_call(e, cx)
  local opts, at = e.opts, 1
  if opts and opts.octets then
    at = opts.text
  elseif not (e.std and find(e.std, "_octets$") or lower(e.name) == "octet_length") then
    return nil
  end
  return M.units(of(e.args[at], cx))
end

---The character set a name given as a value means: 2C000 without one.
---@param session table
---@param text string
---@param home string? usercharset.resolve's
---@return table
---@return table? own usercharset.find's
function M.valid(session, text, home)
  local ok, x, own = pcall(require("flatql.usercharset").resolve, session, text, home)
  if not ok then
    E.raise("ERROR", 'invalid character set name: "%s"', text)
  end
  return x, own
end

---SET NAMES text (19.7): the character set of the strings written in the statements given
---directly, without one of their own.
---@param session table
---@param text string
function M.set(session, text)
  local x, own = M.valid(session, text)
  if own then
    -- (its row: it is not dropped then)
    x = setmetatable({ row = own.row }, { __index = x })
  end
  session.charset = (own or x.name ~= "UTF8") and x or nil
  if session.charset then
    require("flatql.types").charsets = true
  end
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
