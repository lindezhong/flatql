-- Whether SQL text ends a statement (ARCHITECTURE.md#cli): SQLite's sqlite3_complete
-- (complete.c:144), its state machine as it is, CREATE TRIGGER ... END; included; and
-- CREATE [OR REPLACE] FUNCTION | PROCEDURE ... BEGIN ATOMIC ... END; (states 8, 9), and
-- the standard's trigger of one statement, without BEGIN (state 10). The
-- command line reads lines until this is true.
local M = {}

local byte, sub, find = string.byte, string.sub, string.find

local SEMI, WS, OTHER, EXPLAIN, CREATE, TEMP, TRIGGER, END = 1, 2, 3, 4, 5, 6, 7, 8
local ROUTINE, BEGIN, ATOMIC = 9, 10, 11

-- complete.c's trans[state][token], states 0-7 (NOTHING, START, NORMAL, EXPLAIN, CREATE,
-- TRIGGER, SEMI, END), tokens in the order above; then flatql's: 8 a routine before its
-- body, 9 its BEGIN (ATOMIC makes the rest a body ended by END;, as a trigger's), 10 a
-- trigger before its BEGIN (a semicolon there ends it: its body is one statement; a routine's
-- body may be a CREATE TRIGGER).
local TRANS = {
  [0] = { 1, 0, 2, 3, 4, 2, 2, 2, 2, 2, 2 },
  [1] = { 1, 1, 2, 3, 4, 2, 2, 2, 2, 2, 2 },
  [2] = { 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2 },
  [3] = { 1, 3, 3, 2, 4, 2, 2, 2, 2, 2, 2 },
  [4] = { 1, 4, 2, 2, 2, 4, 10, 2, 8, 2, 2 },
  [5] = { 6, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5 },
  [6] = { 6, 6, 5, 5, 5, 5, 5, 7, 5, 5, 5 },
  [7] = { 1, 7, 5, 5, 5, 5, 5, 5, 5, 5, 5 },
  [8] = { 1, 8, 8, 8, 8, 8, 10, 8, 8, 9, 8 },
  [9] = { 1, 9, 8, 8, 8, 8, 8, 8, 8, 9, 5 },
  [10] = { 1, 10, 10, 10, 10, 10, 10, 10, 10, 5, 10 },
}

local WORDS = {
  create = CREATE,
  temp = TEMP,
  temporary = TEMP,
  -- CREATE OR REPLACE: as TEMP, the CREATE going on (elsewhere: OTHER's transitions)
  ["or"] = TEMP,
  replace = TEMP,
  trigger = TRIGGER,
  ["end"] = END,
  explain = EXPLAIN,
  ["function"] = ROUTINE,
  procedure = ROUTINE,
  begin = BEGIN,
  atomic = ATOMIC,
}

-- IdChar: ASCII letters, digits, _ and $, and every byte of a non-ASCII character.
local function idchar(c)
  return c
    and (
      (c >= 48 and c <= 57)
      or (c >= 65 and c <= 90)
      or (c >= 97 and c <= 122)
      or c == 95
      or c == 36
      or c >= 128
    )
end

-- A procedure's body that is an IF or a WHILE without BEGIN ATOMIC: its semicolons end nothing up
-- to its END IF or END WHILE. word: each word (in lower case) and other character of the statement
-- after CREATE PROCEDURE; gives whether it is within one.
local STATEMENT = { drop = true, alter = true, create = true } -- (their IF [NOT] EXISTS)
local STARTS = { [";"] = true, ["then"] = true, ["else"] = true, ["do"] = true }
local function control()
  local depth, parens, before, other = 0, 0, "", false
  return function(word)
    if word == "(" then
      parens = parens + 1
    elseif word == ")" then
      parens = parens - 1
    elseif parens > 0 then
      return depth > 0
    elseif word == "if" or word == "while" then
      if before == "end" and depth > 0 then
        depth = depth - 1
      elseif depth == 0 and not other or STARTS[before] then
        depth, other = depth + 1, true
      end
    elseif STATEMENT[word] then
      other = true
    end
    before = word
    return depth > 0
  end
end

---Whether sql is one or more complete statements: it ends with a semicolon that is not in
---a string, an identifier or a comment (nor inside a trigger's body).
---@param sql string
---@return boolean
function M.complete(sql)
  local state, i, n = 0, 1, #sql
  local routine, depth = false, 0 -- in a routine's body, the bodies within it (T651)
  local step, within -- control's, in state 8
  while i <= n do
    local c = byte(sql, i)
    local token
    local word = sub(sql, i, i)
    if c == 59 then -- ;
      token = SEMI
    elseif c == 32 or c == 13 or c == 9 or c == 10 or c == 12 then
      token = WS
    elseif c == 47 and byte(sql, i + 1) == 42 then -- /*
      local e = find(sql, "*/", i + 2, true)
      if not e then
        return false
      end
      i, token = e + 1, WS
    elseif c == 45 and byte(sql, i + 1) == 45 then -- --
      local e = find(sql, "\n", i, true)
      if not e then
        return false
      end
      i, token = e, WS
    elseif c == 91 or c == 96 or c == 34 or c == 39 then -- [ ` " '
      local close = c == 91 and "]" or sub(sql, i, i)
      local e = find(sql, close, i + 1, true)
      if not e then
        return false
      end
      i, token = e, OTHER
    elseif idchar(c) then
      local j = i
      while idchar(byte(sql, j + 1)) do
        j = j + 1
      end
      word = sub(sql, i, j):lower()
      token = WORDS[word] or OTHER
      i = j
    else
      token = OTHER
    end
    if state == 9 and token == ATOMIC then
      routine = true
    elseif state == 5 and token == BEGIN and routine then
      depth = depth + 1
    end
    if state == 8 and token ~= WS then
      step = step or control()
      within = step(word)
    elseif state ~= 8 then
      step, within = nil, false
    end
    state = within and 8 or TRANS[state][token]
    if state == 1 and depth > 0 then
      state, depth = 6, depth - 1 -- END; of one within
    elseif state == 1 then
      routine = false
    end
    i = i + 1
  end
  return state == 1
end

return M
