-- The tokenizer (ARCHITECTURE.md#a-statement): SQLite's rules (tokenize.c sqlite3GetToken;
-- keywords from tool/mkkeywordhash.c) turned into a list of tokens for the parser.
--
-- A token is { type, value, pos, stop, line, col }:
--   "id"        an identifier; value is its name (quotes removed); quoted is the quote it
--               had: '"', '`' or '['. A double-quoted name that names no column is a
--               string, as in SQLite by default (DQS, resolve.c EP_DblQuoted): the
--               resolver decides, from quoted == '"'. A [...] may be what stands in the
--               brackets of an array instead (parser.lua subscript): its text is then the value.
--   "keyword"   a keyword; value is its upper-case spelling. Keywords of parse.y's
--               %fallback ID list may also be used as names (the parser decides).
--   "string"    a '...' literal; value is the text
--   "blob"      an x'..' literal; value is the bytes
--   "integer", "float"   value is the text without digit separators ("1_000" -> "1000")
--   "variable"  a parameter: value is "?", "?N", ":a", "@a" or "$a"; bad: the text of an
--               unrecognized token when it is taken as one
--   "colon"     a ":" that starts no parameter
--   "op"        an operator or punctuation; value is its text
--   "eof"       the end
-- pos and stop are byte offsets in the SQL (stop inclusive); line and col are 1-based.
local M = {}

local E = require("flatql.error")
local U8 = require("flatql.utf8util")

local byte, sub, find, char = string.byte, string.sub, string.find, string.char

-- tool/mkkeywordhash.c: every keyword SQLite knows. flatql recognizes them all, so that a
-- statement it does not support yet fails with UNSUPPORTED, not as a name.
local KEYWORDS = {}
for kw in
  ([[
ABORT ACTION ADD AFTER ALL ALTER ALWAYS ANALYZE AND AS ASC ATTACH AUTOINCREMENT BEFORE
BEGIN BETWEEN BY CASCADE CASE CAST CHECK COLLATE COLUMN COMMIT CONFLICT CONSTRAINT CREATE
CROSS CURRENT CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP DATABASE DEFAULT DEFERRED
DEFERRABLE DELETE DESC DETACH DISTINCT DO DROP END EACH ELSE ESCAPE EXCEPT EXCLUSIVE
EXCLUDE EXISTS EXPLAIN FAIL FILTER FIRST FOLLOWING FOR FOREIGN FROM FULL GENERATED GLOB
GROUP GROUPS HAVING IF IGNORE IMMEDIATE IN INDEX INDEXED INITIALLY INNER INSERT INSTEAD
INTERSECT INTO IS ISNULL JOIN KEY LAST LEFT LIKE LIMIT MATCH MATERIALIZED NATURAL NO NOT
NOTHING NOTNULL NULL NULLS OF OFFSET ON OR ORDER OTHERS OUTER OVER PARTITION PLAN PRAGMA
PRECEDING PRIMARY QUERY RAISE RANGE RECURSIVE REFERENCES REGEXP REINDEX RELEASE RENAME
REPLACE RESTRICT RETURNING RIGHT ROLLBACK ROW ROWS SAVEPOINT SELECT SET TABLE TEMP
TEMPORARY THEN TIES TO TRANSACTION TRIGGER UNBOUNDED UNION UNIQUE UPDATE USING VACUUM
VALUES VIEW VIRTUAL WHEN WHERE WINDOW WITH WITHIN WITHOUT
]]):gmatch("%S+")
do
  KEYWORDS[kw] = true
end
M.KEYWORDS = KEYWORDS

-- parse.y %fallback ID (with COLUMNKW = COLUMN, LIKE_KW = LIKE GLOB REGEXP, CTIME_KW =
-- CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP): keywords that may stand for a name.
M.FALLBACK = {}
for kw in
  ([[
ABORT ACTION AFTER ANALYZE ASC ATTACH BEFORE BEGIN BY CASCADE CAST COLUMN CONFLICT DATABASE
DEFERRED DESC DETACH DO EACH END EXCLUSIVE EXPLAIN FAIL FOR IGNORE IMMEDIATE INITIALLY
INSTEAD LIKE GLOB REGEXP MATCH NO PLAN QUERY KEY OF OFFSET PRAGMA RAISE RECURSIVE RELEASE
REPLACE RESTRICT ROW ROWS ROLLBACK SAVEPOINT TEMP TRIGGER VACUUM VIEW VIRTUAL WITH WITHOUT
NULLS FIRST LAST CURRENT FOLLOWING PARTITION PRECEDING RANGE UNBOUNDED EXCLUDE GROUPS
OTHERS TIES GENERATED ALWAYS MATERIALIZED REINDEX RENAME CURRENT_DATE CURRENT_TIME
CURRENT_TIMESTAMP IF
]]):gmatch("%S+")
do
  M.FALLBACK[kw] = true
end

-- parse.y's JOIN_KW: names too where parse.y has `nm ::= id|STRING|JOIN_KW`.
M.JOIN_KW = {
  CROSS = true,
  FULL = true,
  INNER = true,
  LEFT = true,
  NATURAL = true,
  OUTER = true,
  RIGHT = true,
}

-- Operators, longest first.
local OPS3 = { ["->>"] = true }
local OPS2 = {
  ["=="] = true,
  ["<="] = true,
  ["<>"] = true,
  ["<<"] = true,
  [">="] = true,
  [">>"] = true,
  ["!="] = true,
  ["||"] = true,
  ["->"] = true,
}
local OPS1 = {
  ["-"] = true,
  ["("] = true,
  [")"] = true,
  [";"] = true,
  ["+"] = true,
  ["*"] = true,
  ["/"] = true,
  ["%"] = true,
  ["="] = true,
  ["<"] = true,
  [">"] = true,
  [","] = true,
  ["&"] = true,
  ["~"] = true,
  ["|"] = true,
  ["."] = true,
}

-- IdChar (tokenize.c): letters, digits, _, $ and every byte >= 0x80 (UTF-8).
local IDCHARS = "[%w_$\128-\255]"
local IDSTART = "[%a_\128-\255]"

local CONTEXTUAL = { WINDOW = true, OVER = true, FILTER = true }

-- A token that may stand for a name (for WINDOW and OVER, below).
local function is_name(t)
  return t.type == "id"
    or t.type == "string"
    or t.type == "keyword"
      and (M.FALLBACK[t.value] or M.JOIN_KW[t.value] or CONTEXTUAL[t.value] and t.value ~= "FILTER")
end

-- The last word of a type whose length may have a multiplier.
local LARGE = { BLOB = true, CLOB = true, NCLOB = true, OBJECT = true }

-- The digits of a non-decimal integer literal after its prefix.
local RADIX = { ["0x"] = "%x", ["0o"] = "0-7", ["0b"] = "01" }

-- A U& string's text with its escapes made characters (esc the escape character); bad()
-- raises. A surrogate pair is one character.
local function unicode_escapes(text, esc, bad)
  local out, j, n = {}, 1, #text
  local high -- a high surrogate waiting for its low one
  while j <= n do
    local ch = sub(text, j, j)
    if ch ~= esc then
      if high then
        bad()
      end
      out[#out + 1] = ch
      j = j + 1
    elseif sub(text, j + 1, j + 1) == esc then
      out[#out + 1] = esc
      j = j + 2
    else
      local hex
      if sub(text, j + 1, j + 1) == "+" then
        hex = sub(text, j + 2, j + 7)
        j = j + 8
        if #hex ~= 6 or find(hex, "%X") then
          bad()
        end
      else
        hex = sub(text, j + 1, j + 4)
        j = j + 5
        if #hex ~= 4 or find(hex, "%X") then
          bad()
        end
      end
      local cp = tonumber(hex, 16)
      if high then
        if cp < 0xDC00 or cp > 0xDFFF then
          bad()
        end
        cp, high = 0x10000 + (high - 0xD800) * 1024 + (cp - 0xDC00), nil
        out[#out + 1] = U8.encode(cp)
      elseif cp >= 0xD800 and cp <= 0xDBFF then
        high = cp
      elseif cp >= 0xDC00 and cp <= 0xDFFF or cp == 0 or cp > 0x10FFFF then
        bad()
      else
        out[#out + 1] = U8.encode(cp)
      end
    end
  end
  if high then
    bad()
  end
  return table.concat(out)
end

-- The words before the brackets of a constructor.
local BRACKETED = { ARRAY = true, MULTISET = true }

-- The end of the brackets opened at p when it is not the first ]: what is in them has
-- brackets, strings or quoted names of its own (a[b[1]], ARRAY['x]']), as an array's may; nil
-- else. SQLite's [name] ends at the first ], so only one written directly after what may be an
-- array, or after ARRAY or MULTISET, is looked at. prev: the token before; n: where the text ends.
local function brackets_end(sql, p, first, prev, n)
  if
    not find(sub(sql, p + 1, first - 1), "['\"%[]")
    or not prev
    or not (
      prev.type == "id" and (prev.stop == p - 1 or BRACKETED[prev.value:upper()])
      or prev.type == "op" and prev.value == ")" and prev.stop == p - 1
    )
  then
    return nil
  end
  local depth, j = 1, p + 1
  while true do
    local q = find(sql, "['\"%[%]]", j)
    if not q or q > n then
      return nil
    end
    local c = sub(sql, q, q)
    if c == "[" then
      depth = depth + 1
    elseif c == "]" then
      depth = depth - 1
      if depth == 0 then
        return q
      end
    else
      q = find(sql, c, q + 1, true) -- (a doubled quote: two strings)
      if not q then
        return nil
      end
    end
    j = q + 1
  end
end

---The tokens of a SQL text.
---@param sql string
---@param file string? the name used in errors (default "<sql>")
---@param within table? a [...] token of this text: its tokens instead, with their own places
---@return table[]
function M.tokenize(sql, file, within)
  file = file or "<sql>"
  local tokens = {}
  local contextual = {} -- where WINDOW, OVER and FILTER are (below)
  -- In PATTERN ( ... ) of a row pattern (parsepattern.lua) {, }, ^ and $ are tokens: how many
  -- parentheses are open there; the number of the token PATTERN, which a "(" may follow.
  local in_pattern, pattern_at ---@type integer?, integer?
  local n = #sql
  local i = 1
  local line, line_start = 1, 1
  if within then
    i, n = within.pos + 1, within.stop - 1
    line, line_start = within.line, within.pos - within.col + 1
  end

  local function at(p) -- line and column of byte p
    local l, s = line, line_start
    -- p is never before the current token's start, which is at or after line_start
    for q = s, p - 1 do
      if byte(sql, q) == 10 then
        l, s = l + 1, q + 1
      end
    end
    return l, p - s + 1
  end

  local function fail(p, msg, ...)
    local l, c = at(p)
    E.raise_at("SYNTAX", { file = file, line = l, col = c }, msg, ...)
  end

  local function push(t, value, s, e, extra)
    local l, c = at(s)
    local tok = { type = t, value = value, pos = s, stop = e, line = l, col = c }
    if extra then
      tok.quoted = extra
    end
    tokens[#tokens + 1] = tok
  end

  -- A quoted string or name from the quote at q: its text (doubled quotes one) and its end.
  local function quoted(c, q0)
    local j = q0 + 1
    local parts = {}
    while true do
      local q = find(sql, c, j, true)
      if not q then
        fail(q0, "unrecognized token: %s", sub(sql, q0, q0 + 20))
      end
      parts[#parts + 1] = sub(sql, j, q - 1)
      if sub(sql, q + 1, q + 1) == c then
        parts[#parts + 1] = c
        j = q + 2
      else
        return table.concat(parts), q
      end
    end
  end

  local function advance_lines(s, e)
    for q = s, e do
      if byte(sql, q) == 10 then
        line, line_start = line + 1, q + 1
      end
    end
  end

  -- The end of the bracketed comment at p, nested ones in it (the standard's T351;
  -- PostgreSQL's scan.l; SQLite's ends at the first */); an unterminated one runs to the
  -- end (tokenize.c).
  local function comment_end(p)
    local depth, j = 1, p + 2
    while true do
      local o = find(sql, "/*", j, true)
      local e = find(sql, "*/", j, true)
      if not e then
        return n
      elseif o and o < e then
        depth, j = depth + 1, o + 2
      else
        depth, j = depth - 1, e + 2
        if depth == 0 then
          return e + 1
        end
      end
    end
  end

  -- What follows a literal that ends at p, past spaces and comments: the position of a '
  -- (nil for anything else) and whether a line ends before it, which makes the '...' there
  -- the literal's next part (the standard's F271, T023: 9075-2 5.3, its <separator>).
  local function next_part(p)
    local j = p + 1
    while true do
      local e = find(sql, "[^ \t\n\f\r\v]", j)
      if e and sub(sql, e, e + 1) == "--" then
        j = find(sql, "\n", e, true) or n + 1
      elseif e and sub(sql, e, e + 1) == "/*" then
        j = comment_end(e) + 1
      else
        if not e or sub(sql, e, e) ~= "'" then
          return nil, false
        end
        return e, find(sub(sql, p + 1, e - 1), "\n", 1, true) ~= nil
      end
    end
  end

  -- The end of _charset or _db.charset at p (the standard's F461: 5.3's <introducer>), with
  -- which a string starts there, U&'...' too; nil when none does. A name that ends in U is
  -- one before &' when it is quoted or a built-in character set's: _menu&'1' is the column
  -- _menu, an & and a string.
  local function introducer_end(p)
    local j = p + 1
    while true do
      local _, e = find(sql, '^"[^"]+"', j)
      local from, to = find(sql, "^" .. IDSTART .. IDCHARS .. "*", j)
      e = e or to
      if not e then
        return nil
      elseif sub(sql, e + 1, e + 1) == "'" or not to and find(sql, "^[uU]&'", e + 1) then
        return e
      elseif to and find(sql, "^[uU]&'", to) then
        ---@cast from integer
        local name = sub(sql, from, to - 1)
        return name ~= "" and require("flatql.charset").builtin(name) and to - 1 or nil
      elseif sub(sql, e + 1, e + 1) ~= "." then
        return nil
      end
      j = e + 2
    end
  end

  -- The text of the string whose first part's quote is at q0, all its parts, and its end.
  local function string_parts(q0)
    local text, stop = quoted("'", q0)
    while true do
      local q, joined = next_part(stop)
      if not q or not joined then
        return text, stop
      end
      local more
      more, stop = quoted("'", q)
      text = text .. more
    end
  end

  while i <= n do
    local c = sub(sql, i, i)
    local start = i
    local stop
    local is_op = false
    if find(c, "^[ \t\n\f\r\v]") then
      stop = (find(sql, "[^ \t\n\f\r\v]", i) or (n + 1)) - 1
    elseif c == "-" and sub(sql, i + 1, i + 1) == "-" then
      stop = (find(sql, "\n", i, true) or (n + 1)) - 1
    elseif c == "/" and sub(sql, i + 1, i + 1) == "*" then
      stop = comment_end(i)
    elseif c == "'" or c == '"' or c == "`" then
      local text
      if c == "'" then
        text, stop = string_parts(i)
        push("string", text, start, stop)
      else
        text, stop = quoted(c, i)
        push("id", text, start, stop, c)
      end
    elseif (c == "u" or c == "U") and find(sql, "^&['\"]", i + 1) then
      -- U&'...' and U&"..." [UESCAPE 'c'] (the standard's F392, F393; PostgreSQL's
      -- scan.l): c (\ without UESCAPE) and 4 hex digits, or c + and 6, is that code point;
      -- cc is c.
      local q = sub(sql, i + 2, i + 2)
      local text
      if q == "'" then
        text, stop = string_parts(i + 2)
      else
        text, stop = quoted(q, i + 2)
      end
      local esc = "\\"
      local _, ue, ec = find(sql, "^%s+[uU][eE][sS][cC][aA][pP][eE]%s*'([^'])'", stop + 1)
      if ue then
        esc, stop = ec, ue
        if find(esc, "^[%x%+'\"%s]$") then
          fail(start, "invalid Unicode escape character")
        end
      end
      text = unicode_escapes(text, esc, function()
        fail(start, "invalid Unicode escape")
      end)
      if q == "'" then
        push("string", text, start, stop)
      else
        push("id", text, start, stop, '"')
      end
    elseif (c == "n" or c == "N") and sub(sql, i + 1, i + 1) == "'" then
      -- N'...': a national character string (the standard's F421), a string.
      local text
      text, stop = string_parts(i + 1)
      push("string", text, start, stop)
      tokens[#tokens].national = true
    elseif c == "_" and introducer_end(i) then
      stop = introducer_end(i)
      push("introducer", sub(sql, i + 1, stop), start, stop)
    elseif c == "[" then
      local q = find(sql, "]", i + 1, true)
      if not q then
        fail(start, "unrecognized token: %s", sub(sql, start, start + 20))
      end
      q = brackets_end(sql, i, q, tokens[#tokens], n) or q
      push("id", sub(sql, i + 1, q - 1), start, q, "[")
      stop = q
    elseif (c == "x" or c == "X") and sub(sql, i + 1, i + 1) == "'" then
      -- Spaces may be between the digits (T024).
      local parts, open = {}, i + 1 ---@type string[], integer?
      while open do
        local q = find(sql, "'", open + 1, true)
        local hex = q and sub(sql, open + 1, q - 1):gsub(" ", "")
        if not hex or find(hex, "%X") or #hex % 2 == 1 then
          fail(start, "unrecognized token: %s", sub(sql, start, (q or n)))
        end
        ---@cast q integer
        ---@cast hex string
        parts[#parts + 1] = hex:gsub("%x%x", function(h)
          return char(tonumber(h, 16))
        end)
        stop = q
        local joined
        open, joined = next_part(q)
        if open and not joined then -- (no alias either, as 'b' is in SELECT 'a' 'b')
          local _, e = quoted("'", open)
          fail(open, 'near "%s": syntax error', sub(sql, open, e))
        end
      end
      push("blob", table.concat(parts), start, stop)
    elseif find(c, "%d") or (c == "." and find(sub(sql, i + 1, i + 1), "%d")) then
      local t = "integer"
      local j = i
      local function digits(class)
        local _, e = find(sql, "^[" .. class .. "_]*", j)
        j = e + 1
      end
      local prefix = sub(sql, i, i + 1):lower()
      local class = RADIX[prefix]
      if class and find(sql, "^_?[" .. class .. "]", i + 2) then
        -- 0x, 0o, 0b and their digits, a _ before each (T661, T662: PostgreSQL's scan.l)
        j = i + 2
        digits(class)
      else
        digits("%d")
        if sub(sql, j, j) == "." then
          t, j = "float", j + 1
          digits("%d")
        end
        if find(sub(sql, j, j + 2), "^[eE][%+%-]?%d") then
          t = "float"
          j = j + (find(sub(sql, j + 1, j + 1), "[%+%-]") and 2 or 1)
          digits("%d")
        end
      end
      stop = j - 1
      local text = sub(sql, i, stop)
      local multiplier -- BLOB(1K): two tokens (the standard's <large object length>)
      if t == "integer" and not class and find(sql, "^[KMGTPkmgtp]", j) then
        local lp, name = tokens[#tokens], tokens[#tokens - 1]
        multiplier = not find(sql, "^" .. IDCHARS, j + 1)
          and (lp and lp.type == "op" and lp.value == "(")
          and (name and name.type == "id" and LARGE[name.value:upper()])
      end
      if not multiplier and find(sql, "^" .. IDCHARS, j) then
        local _, e = find(sql, "^" .. IDCHARS .. "*", j)
        fail(start, "unrecognized token: %s", sub(sql, start, e))
      end
      -- Digit separators: each _ between two digits (sqlite3DequoteNumber, util.c).
      if find(text, "_", 1, true) then
        local body = class and sub(text, 3) or text
        if
          find(body, "_[^%x]")
          or find(body, "[^%x]_")
          or find(body, "_$")
          or (not class and find(body, "^_"))
        then
          fail(start, "unrecognized token: %s", text)
        end
        text = text:gsub("_", "")
      end
      push(t, text, start, stop)
    elseif c == "?" then
      local _, e = find(sql, "^%d*", i + 1)
      stop = e
      push("variable", sub(sql, i, stop), start, stop)
    elseif
      in_pattern
      and (c == "{" or c == "}" or c == "^" or c == "$" and not find(sql, "^" .. IDCHARS, i + 1))
    then
      stop, is_op = i, true
    elseif
      c == ":"
      and sub(sql, i + 1, i + 1) == ":"
      and tokens[1]
      and tokens[#tokens].type == "id"
    then
      stop, is_op = i + 1, true -- t::m(), a type's static method (9075-2 6.18)
    elseif c == ":" or c == "@" or c == "$" then
      local _, e = find(sql, "^" .. IDCHARS .. "+", i + 1)
      if not e and c ~= ":" then
        fail(start, "unrecognized token: %s", c)
      end
      -- (a ":" alone, JSON_OBJECT('a' : 1)'s: the parser refuses it elsewhere)
      local kind = e and "variable" or "colon"
      local bad
      e = e or i
      ---@cast e integer
      -- TCL-style suffixes of tokenize.c: name::part and name(...).
      while sub(sql, e + 1, e + 2) == "::" do
        local _, e2 = find(sql, "^" .. IDCHARS .. "*", e + 3)
        e = e2
      end
      if sub(sql, e + 1, e + 1) == "(" then
        local close = find(sql, "[%s)]", e + 2)
        if close and sub(sql, close, close) == ")" then
          e = close
        elseif c == ":" then
          -- JSON_OBJECT('a':f(x, y)), else refused where a variable is taken
          bad = sub(sql, start, close or n)
        else
          fail(start, "unrecognized token: %s", sub(sql, start, close or n))
        end
      end
      stop = e
      push(kind, sub(sql, i, stop), start, stop)
      tokens[#tokens].bad = bad
    elseif find(c, IDSTART) then
      local _, e = find(sql, "^" .. IDCHARS .. "*", i)
      ---@cast e integer
      if in_pattern and sub(sql, e, e) == "$" then
        e = e - 1 -- (a$: a, then the end of the partition)
      end
      stop = e
      local word = sub(sql, i, stop)
      local upper = word:upper()
      if KEYWORDS[upper] then
        push("keyword", upper, start, stop)
        if CONTEXTUAL[upper] then
          contextual[#contextual + 1] = #tokens
        end
      else
        push("id", word, start, stop)
        if upper == "PATTERN" then
          pattern_at = #tokens
        end
      end
    elseif OPS3[sub(sql, i, i + 2)] then
      stop, is_op = i + 2, true
    elseif OPS2[sub(sql, i, i + 1)] then
      stop, is_op = i + 1, true
    elseif OPS1[c] then
      stop, is_op = i, true
    elseif c == "#" and find(sql, "^%d", i + 1) then
      -- #N: a variable of SQLite's nested parses (tokenize.c CC_VARNUM), refused by the
      -- parser elsewhere.
      local e = select(2, find(sql, "^%d+", i + 1))
      fail(start, 'near "%s": syntax error', sub(sql, i, e))
    else
      fail(start, "unrecognized token: %s", c)
    end
    if is_op then
      if c == "(" and (in_pattern or pattern_at == #tokens) then
        in_pattern = (in_pattern or 0) + 1
      elseif c == ")" and in_pattern then
        in_pattern = in_pattern > 1 and in_pattern - 1 or nil
      end
      push("op", sub(sql, start, stop), start, stop)
    end
    advance_lines(i, stop)
    i = stop + 1
  end
  local l, col = at(n + 1)
  tokens[#tokens + 1] = { type = "eof", value = "", pos = n + 1, stop = n, line = l, col = col }
  -- WINDOW, OVER and FILTER are keywords only where a window clause, an OVER clause or a
  -- FILTER clause can be, else names (tokenize.c analyzeWindowKeyword, analyzeOverKeyword,
  -- analyzeFilterKeyword): WINDOW before a name and AS; OVER after ")" before "(" or a
  -- name (or after NULLS, FROM FIRST | LAST); FILTER after ")" before "(".
  for _, k in ipairs(contextual) do
    local t = tokens[k]
    local w = t.value
    local prev, nxt = tokens[k - 1], tokens[k + 1]
    local after_rp = prev and prev.type == "op" and prev.value == ")"
    local lp = nxt.type == "op" and nxt.value == "("
    local keyword
    if w == "WINDOW" then
      local nn = tokens[k + 2]
      keyword = is_name(nxt) and nn and nn.type == "keyword" and nn.value == "AS"
    elseif w == "OVER" then
      -- (or after the standard's IGNORE | RESPECT NULLS, FROM FIRST | LAST: T616, T618)
      local pp = tokens[k - 2]
      local treated = prev
        and (
          (prev.type == "keyword" and prev.value == "NULLS")
          or (
            (prev.type == "keyword" or prev.type == "id")
            and (prev.value:upper() == "FIRST" or prev.value:upper() == "LAST")
            and pp
            and pp.type == "keyword"
            and pp.value == "FROM"
          )
        )
      keyword = (after_rp or treated) and (lp or is_name(nxt))
    else
      keyword = after_rp and lp
    end
    if not keyword then
      t.type, t.value = "id", sub(sql, t.pos, t.stop)
    end
  end
  return tokens
end

return M
