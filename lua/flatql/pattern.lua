-- LIKE and GLOB matching (ARCHITECTURE.md#values): SQLite's patternCompare (func.c), with
-- its reading of UTF-8. LIKE is case-sensitive, as the standard's and PostgreSQL's (SQLite's
-- with PRAGMA case_sensitive_like). Strings end at their end or at a NUL byte, as C strings
-- do in SQLite.
local M = {}

local U8 = require("flatql.utf8util")

local byte = string.byte

local MATCH, NOMATCH, NOWILDCARDMATCH = 0, 1, 2

-- The character at byte i (0 at the end or at a NUL) and the index after it (Utf8Read).
local function read(s, i)
  local c = byte(s, i)
  if not c or c == 0 then
    return 0, i
  end
  if c < 0x80 then
    return c, i + 1
  end
  return U8.read(s, i)
end

-- patternCompare (func.c): info = { all, one, set }; other is the escape character
-- (LIKE) or '[' (GLOB).
local function compare(p, pi, s, si, info, other)
  local all, one = info.all, info.one
  local escaped = nil -- one past the last escaped pattern character
  while true do
    local c
    c, pi = read(p, pi)
    if c == 0 then
      break
    end
    if c == all then
      -- Skip "*" and "?" (each "?" taking one input character).
      while true do
        c, pi = read(p, pi)
        if c == all then -- luacheck: ignore 542
        elseif c == one and one ~= 0 then
          local c2
          c2, si = read(s, si)
          if c2 == 0 then
            return NOWILDCARDMATCH
          end
        else
          break
        end
      end
      if c == 0 then
        return MATCH
      elseif c == other then
        if not info.set then
          c, pi = read(p, pi)
          if c == 0 then
            return NOWILDCARDMATCH
          end
        else
          -- "[...]" right after "*": try every position (rare, slow).
          local at = pi - 1
          while byte(s, si) and byte(s, si) ~= 0 do
            local m = compare(p, at, s, si, info, other)
            if m ~= NOMATCH then
              return m
            end
            si = U8.skip(s, si)
          end
          return NOWILDCARDMATCH
        end
      end
      -- Find the next occurrence of c in the input and match the rest from there.
      while true do
        local c2
        c2, si = read(s, si)
        if c2 == 0 then
          break
        end
        if c2 == c then
          local m = compare(p, pi, s, si, info, other)
          if m ~= NOMATCH then
            return m
          end
        end
      end
      return NOWILDCARDMATCH
    end
    local in_set = false -- a [...] set matched one character: go on
    if c == other then
      if not info.set then
        c, pi = read(p, pi)
        if c == 0 then
          return NOMATCH
        end
        escaped = pi
      else
        local prior, seen, invert = 0, false, false
        local c1
        c1, si = read(s, si)
        if c1 == 0 then
          return NOMATCH
        end
        local c2
        c2, pi = read(p, pi)
        if c2 == 94 then -- ^
          invert = true
          c2, pi = read(p, pi)
        end
        if c2 == 93 then -- ]
          if c1 == 93 then
            seen = true
          end
          c2, pi = read(p, pi)
        end
        while c2 ~= 0 and c2 ~= 93 do
          local nb = byte(p, pi)
          if c2 == 45 and nb ~= 93 and nb and nb ~= 0 and prior > 0 then -- '-'
            c2, pi = read(p, pi)
            if c1 >= prior and c1 <= c2 then
              seen = true
            end
            prior = 0
          else
            if c1 == c2 then
              seen = true
            end
            prior = c2
          end
          c2, pi = read(p, pi)
        end
        if c2 == 0 or seen == invert then
          return NOMATCH
        end
        in_set = true
      end
    end
    if not in_set then
      local c2
      c2, si = read(s, si)
      if c ~= c2 and not (c == one and pi ~= escaped and c2 ~= 0) then
        return NOMATCH
      end
    end
  end
  local b = byte(s, si)
  return (not b or b == 0) and MATCH or NOMATCH
end

local LIKE = { all = 37, one = 95, set = false } -- % _
local GLOB = { all = 42, one = 63, set = true } -- * ?

---Whether s matches a LIKE pattern (case-sensitive; %, _); esc is the
---escape character's code point or nil.
---@param pattern string
---@param s string
---@param esc integer?
---@return boolean
function M.like(pattern, s, esc)
  return compare(pattern, 1, s, 1, LIKE, esc or 0) == MATCH
end

---Whether a binary string matches a LIKE pattern that is one: % any octets, _ one octet (the
---standard's <octet like predicate>).
---@param p string
---@param s string
---@param esc integer? the escape octet
---@return boolean
function M.like_octets(p, s, esc)
  local pi, si = 1, 1
  local after, from -- the pattern after the last %, and where in s what follows it was tried
  while true do
    local c = byte(p, pi)
    if c == 37 and c ~= esc then -- %
      pi = pi + 1
      after, from = pi, si
    else
      local width, any = 1, c == 95 and c ~= esc -- _
      if c and c == esc then
        c, width = byte(p, pi + 1), 2
        if not c then
          return false -- (as LIKE of texts)
        end
      end
      local b = byte(s, si)
      if not c and not b then
        return true
      elseif b and c and (any or b == c) then
        pi, si = pi + width, si + 1
      elseif not after or not b then
        return false
      else
        from = from + 1
        pi, si = after, from
      end
    end
  end
end

---Whether s matches a GLOB pattern (case-sensitive; *, ?, [...]).
---@param pattern string
---@param s string
---@return boolean
function M.glob(pattern, s)
  return compare(pattern, 1, s, 1, GLOB, 91) == MATCH -- [
end

-- SIMILAR TO (PostgreSQL's: regexp.c similar_escape_internal turns the pattern into an
-- ARE, which its regex engine runs): compiled here to a Thompson NFA over code points and
-- run without backtracking, so a pattern's time is linear in the text. % is any text, _
-- any character, | * + ? {m,n} ( ) [...] as in a regular expression, . ^ $ themselves; an
-- escaped character is itself, or the ARE's class escapes \d \s \w (and \D \S \W) and
-- control escapes. The whole text must match. Character classes are ASCII.
-- SUBSTRING ... SIMILAR takes the text of the pattern's part between two escaped quotes.

local function re_error(msg)
  require("flatql.error").raise("ERROR", "invalid regular expression: %s", msg)
end

local function is_digit(c)
  return c >= 48 and c <= 57
end
local function is_upper(c)
  return c >= 65 and c <= 90
end
local function is_lower(c)
  return c >= 97 and c <= 122
end
local function is_alpha(c)
  return is_upper(c) or is_lower(c)
end
local function is_space(c)
  return c == 32 or (c >= 9 and c <= 13)
end

-- [:name:] (regc_locale.c's classes, for ASCII).
local CLASSES = {
  alpha = is_alpha,
  digit = is_digit,
  alnum = function(c)
    return is_alpha(c) or is_digit(c)
  end,
  upper = is_upper,
  lower = is_lower,
  space = is_space,
  blank = function(c)
    return c == 32 or c == 9
  end,
  punct = function(c)
    return (c >= 33 and c <= 47)
      or (c >= 58 and c <= 64)
      or (c >= 91 and c <= 96)
      or (c >= 123 and c <= 126)
  end,
  xdigit = function(c)
    return is_digit(c) or (c >= 65 and c <= 70) or (c >= 97 and c <= 102)
  end,
  cntrl = function(c)
    return c < 32 or c == 127
  end,
  print = function(c)
    return c >= 32 and c ~= 127
  end,
  graph = function(c)
    return c > 32 and c ~= 127
  end,
  word = function(c)
    return is_alpha(c) or is_digit(c) or c == 95
  end,
}

-- The ARE's escapes (regc_lex.c lexescape): a class, or a character.
local ESC_CLASS = {
  [100] = { CLASSES.digit, false }, -- \d
  [68] = { CLASSES.digit, true }, -- \D
  [115] = { is_space, false }, -- \s
  [83] = { is_space, true }, -- \S
  [119] = { CLASSES.word, false }, -- \w
  [87] = { CLASSES.word, true }, -- \W
}
local ESC_CHAR =
  { [97] = 7, [98] = 8, [101] = 27, [102] = 12, [110] = 10, [114] = 13, [116] = 9, [118] = 11 }

local function codepoints(s)
  local out, i, n = {}, 1, #s
  while i <= n do
    local c
    c, i = U8.read(s, i)
    out[#out + 1] = c
  end
  return out
end

-- The pattern's tree: { "seq", ... }, { "alt", ... }, { "rep", node, min, max (nil: no
-- limit) }, { "char", c }, { "test", f } (a class), { "any" }.
local function parse_similar(cps, esc)
  local pos, n = 1, #cps
  local quotes = 0
  local alt
  local function escaped_atom(c)
    local cl = ESC_CLASS[c]
    if cl then
      local f, neg = cl[1], cl[2]
      return {
        "test",
        neg and function(x)
          return not f(x)
        end or f,
      }
    elseif ESC_CHAR[c] then
      return { "char", ESC_CHAR[c] }
    elseif is_alpha(c) or is_digit(c) then
      re_error("invalid escape \\ sequence")
    end
    return { "char", c }
  end
  -- [...]: its test.
  local function bracket()
    local items, neg = {}, false
    if cps[pos] == 94 then -- ^
      neg = true
      pos = pos + 1
    end
    local first = true
    while true do
      local c = cps[pos]
      if c == nil then
        re_error("brackets [] not balanced")
      end
      if c == 93 and not first then -- ]
        pos = pos + 1
        break
      end
      first = false
      local lo
      if c == 91 and (cps[pos + 1] == 58 or cps[pos + 1] == 46 or cps[pos + 1] == 61) then
        -- [:class:], [.c.], [=c=]
        local kind = cps[pos + 1]
        local j = pos + 2
        local name = {}
        while cps[j] and not (cps[j] == kind and cps[j + 1] == 93) do
          name[#name + 1] = U8.encode(cps[j])
          j = j + 1
        end
        if not cps[j] then
          re_error("brackets [] not balanced")
        end
        pos = j + 2
        local text = table.concat(name)
        if kind == 58 then
          local f = CLASSES[text]
          if not f then
            re_error("invalid character class")
          end
          items[#items + 1] = f
        else
          local one = codepoints(text)
          if #one ~= 1 then
            re_error("invalid collating element")
          end
          lo = one[1]
        end
      elseif esc and c == esc and cps[pos + 1] then
        local e = cps[pos + 1]
        pos = pos + 2
        local cl = ESC_CLASS[e]
        if cl then
          local f, cneg = cl[1], cl[2]
          items[#items + 1] = cneg and function(x)
            return not f(x)
          end or f
        else
          lo = escaped_atom(e)[2]
        end
      else
        lo = c
        pos = pos + 1
      end
      if lo then
        local hi = lo
        if cps[pos] == 45 and cps[pos + 1] and cps[pos + 1] ~= 93 then -- a-z
          hi = cps[pos + 1]
          pos = pos + 2
          if hi < lo then
            re_error("invalid character range")
          end
        end
        local a, b = lo, hi
        items[#items + 1] = function(x)
          return x >= a and x <= b
        end
      end
    end
    return {
      "test",
      function(x)
        for i = 1, #items do
          if items[i](x) then
            return not neg
          end
        end
        return neg
      end,
    }
  end
  local function number()
    local v = nil
    while cps[pos] and is_digit(cps[pos]) do
      v = (v or 0) * 10 + cps[pos] - 48
      pos = pos + 1
    end
    return v
  end
  -- A quantifier at pos, or nil: min, max.
  local function quantifier()
    local c = cps[pos]
    if c == 42 then -- *
      pos = pos + 1
      return 0, nil
    elseif c == 43 then -- +
      pos = pos + 1
      return 1, nil
    elseif c == 63 then -- ?
      pos = pos + 1
      return 0, 1
    elseif c == 123 and cps[pos + 1] and is_digit(cps[pos + 1]) then -- {m[,[n]]}
      pos = pos + 1
      local m = number()
      local mx = m
      if cps[pos] == 44 then
        pos = pos + 1
        mx = number()
      end
      if cps[pos] ~= 125 then
        re_error("invalid repetition count(s)")
      end
      pos = pos + 1
      if m > 255 or (mx and (mx > 255 or mx < m)) then
        re_error("invalid repetition count(s)")
      end
      return m, mx
    end
    return nil
  end
  local function branch(depth)
    local seq = { "seq" } ---@type any[]
    while pos <= n do
      local c = cps[pos]
      local atom
      if c == 124 or (c == 41 and depth > 0) then -- | or the group's )
        break
      elseif esc and c == esc then
        local e = cps[pos + 1]
        pos = pos + 2
        if e == nil then
          break -- a last escape: nothing (as PostgreSQL's)
        elseif e == 34 then -- escape-double-quote: SUBSTRING's separators; a part ends
          if depth > 0 or quotes >= 2 then
            if quotes >= 2 then
              require("flatql.error").raise(
                "ERROR",
                "SQL regular expression may not contain more than two escape-double-quote separators"
              )
            end
            re_error("parentheses () not balanced")
          end
          quotes = quotes + 1
          return seq, true
        end
        atom = escaped_atom(e)
      elseif c == 40 then -- (
        pos = pos + 1
        atom = alt(depth + 1)
        if cps[pos] ~= 41 then
          re_error("parentheses () not balanced")
        end
        pos = pos + 1
      elseif c == 41 then
        re_error("parentheses () not balanced")
      elseif c == 91 then -- [
        pos = pos + 1
        atom = bracket()
      elseif c == 37 then -- %
        pos = pos + 1
        atom = { "rep", { "any" }, 0, nil }
      elseif c == 95 then -- _
        pos = pos + 1
        atom = { "any" }
      elseif
        c == 42
        or c == 43
        or c == 63
        or (c == 123 and cps[pos + 1] and is_digit(cps[pos + 1]))
      then
        re_error("quantifier operand invalid")
      else
        pos = pos + 1
        atom = { "char", c }
      end
      local m, mx = quantifier()
      if m then
        if cps[pos] == 63 then -- a non-greedy ?: the same for a whole match
          pos = pos + 1
        end
        if quantifier() then
          re_error("quantifier operand invalid")
        end
        atom = { "rep", atom, m, mx }
      end
      seq[#seq + 1] = atom
    end
    return seq, false
  end
  function alt(depth)
    local node = { "alt" } ---@type any[]
    while true do
      local seq, ended = branch(depth)
      node[#node + 1] = seq
      if ended then
        return node, true
      end
      if cps[pos] == 124 then
        pos = pos + 1
      else
        return node
      end
    end
  end
  -- Up to three parts (escape-double-quotes between them), each with its own |.
  local parts = { "seq" } ---@type any[]
  while true do
    local node, ended = alt(0)
    parts[#parts + 1] = node
    if not ended then
      break
    end
  end
  if pos <= n then
    re_error("parentheses () not balanced")
  end
  return parts
end

-- The NFA: states { op, a, b } with op "char" (a: the code point), "test" (a: the test),
-- "any", "split" (a, b: the next states), "match"; out: the next state.
local function compile_similar(tree)
  local states = {}
  local function new(op, a)
    local st = { op = op, a = a }
    states[#states + 1] = st
    if #states > 100000 then
      re_error("regular expression is too complex")
    end
    return st
  end
  -- A fragment: its start, and the holes to point to what follows ({ state, field }).
  local emit
  local function patch(holes, st)
    for _, h in ipairs(holes) do
      h[1][h[2]] = st
    end
  end
  local function empty()
    local st = new("split")
    return st, { { st, "x" } } -- split with x only: an epsilon to what follows
  end
  function emit(node)
    local op = node[1]
    if op == "char" or op == "test" or op == "any" then
      local st = new(op, node[2])
      return st, { { st, "out" } }
    elseif op == "seq" then
      if #node == 1 then
        return empty()
      end
      local start, holes = emit(node[2])
      for i = 3, #node do
        local s2, h2 = emit(node[i])
        patch(holes, s2)
        holes = h2
      end
      return start, holes
    elseif op == "alt" then
      if #node == 2 then
        return emit(node[2])
      end
      local st = new("split")
      st.list = {}
      local holes = {}
      for i = 2, #node do
        local s2, h2 = emit(node[i])
        st.list[#st.list + 1] = s2
        for _, h in ipairs(h2) do
          holes[#holes + 1] = h
        end
      end
      return st, holes
    end
    -- rep: min copies, then (max - min) optional ones, or a loop.
    local sub, m, mx = node[2], node[3], node[4]
    local start, holes
    local function append(s2, h2)
      if start then
        patch(holes, s2)
      else
        start = s2
      end
      holes = h2
    end
    for _ = 1, m do
      append(emit(sub))
    end
    if mx == nil then
      local loop = new("split")
      loop.list = {}
      local s2, h2 = emit(sub)
      loop.list[1] = s2
      patch(h2, loop)
      append(loop, { { loop, "x" } })
    else
      local skips = {}
      for _ = m + 1, mx do
        local opt = new("split")
        opt.list = {}
        local s2, h2 = emit(sub)
        opt.list[1] = s2
        append(opt, h2)
        skips[#skips + 1] = { opt, "x" }
      end
      if #skips > 0 then
        for _, h in ipairs(skips) do
          holes[#holes + 1] = h
        end
      end
    end
    if not start then
      return empty()
    end
    return start, holes
  end
  local start, holes = emit(tree)
  local final = new("match")
  patch(holes, final)
  return start
end

-- The states reached from st without reading (splits followed), added to set.
local function add_state(set, seen, st, gen)
  if seen[st] == gen then
    return
  end
  seen[st] = gen
  if st.op == "split" then
    for _, nx in ipairs(st.list or {}) do
      add_state(set, seen, nx, gen)
    end
    if st.x then
      add_state(set, seen, st.x, gen)
    end
  else
    set[#set + 1] = st
  end
end

local similar_cache, similar_count = {}, 0

-- What build makes of a pattern (parsed with the escape esc), kept for the next row; kind: a
-- letter for what it is.
local function cached(kind, pattern, esc, build)
  local key = kind .. pattern .. "\0" .. tostring(esc)
  local made = similar_cache[key]
  if not made then
    made = build(parse_similar(codepoints(pattern), esc or nil))
    if similar_count >= 256 then
      similar_cache, similar_count = {}, 0
    end
    similar_cache[key], similar_count = made, similar_count + 1
  end
  return made
end

---Whether s matches a SIMILAR TO pattern (PostgreSQL's), esc the escape character's code
---point (default \), false for none.
---@param pattern string
---@param s string
---@param esc integer|false|nil
---@return boolean
function M.similar(pattern, s, esc)
  if esc == nil then
    esc = 92
  end
  local start = cached("m", pattern, esc, compile_similar)
  local seen, gen = {}, 1
  local cur = {}
  add_state(cur, seen, start, gen)
  local i, n = 1, #s
  while i <= n and #cur > 0 do
    local c
    c, i = U8.read(s, i)
    gen = gen + 1
    local nxt = {}
    for _, st in ipairs(cur) do
      local op = st.op
      if (op == "any") or (op == "char" and st.a == c) or (op == "test" and st.a(c)) then
        add_state(nxt, seen, st.out, gen)
      end
    end
    cur = nxt
  end
  if i <= n then
    return false
  end
  for _, st in ipairs(cur) do
    if st.op == "match" then
      return true
    end
  end
  return false
end

-- A pattern's tree that matches the texts of node written backwards.
local function reversed(node)
  local op = node[1]
  if op == "rep" then
    return { op, reversed(node[2]), node[3], node[4] }
  elseif op ~= "seq" and op ~= "alt" then
    return node
  end
  local out = { op } ---@type any[]
  for i = 2, #node do
    out[i] = reversed(node[op == "seq" and #node + 2 - i or i])
  end
  return out
end

-- The parts of a SUBSTRING pattern as NFAs: the first and the middle one forwards, the
-- middle and the last one backwards. Without separators all of it is the middle.
local function compile_parts(parts)
  local none = { "seq" }
  local first, middle, last = parts[2], parts[3], parts[4] or none
  if not middle then
    first, middle = none, first
  end
  return {
    first = compile_similar(first),
    middle = compile_similar(middle),
    middle_back = compile_similar(reversed(middle)),
    last_back = compile_similar(reversed(last)),
  }
end

-- Runs an NFA over the characters cps from each position of from (a set; position p is
-- between the characters p and p + 1), forwards (step 1) or backwards (-1): the set of the
-- positions where it matches.
local function run(start, cps, from, step)
  local n = #cps
  local at, stop = 0, n
  if step < 0 then
    at, stop = n, 0
  end
  local out, seen, gen, cur = {}, {}, 1, {}
  while true do
    if from[at] then
      add_state(cur, seen, start, gen)
    end
    for _, st in ipairs(cur) do
      if st.op == "match" then
        out[at] = true
        break
      end
    end
    if at == stop then
      return out
    end
    local c = cps[step > 0 and at + 1 or at]
    local nxt = {}
    gen = gen + 1
    for _, st in ipairs(cur) do
      local op = st.op
      if (op == "any") or (op == "char" and st.a == c) or (op == "test" and st.a(c)) then
        add_state(nxt, seen, st.out, gen)
      end
    end
    cur, at = nxt, at + step
  end
end

---SUBSTRING(s SIMILAR pattern ESCAPE esc): of a pattern first#"middle#"last that matches all
---of s, the text of middle, with the shortest first and then the longest middle (regexp.c
---similar_escape); nil when s does not match. Four runs over s, without backtracking.
---@param pattern string
---@param s string
---@param esc integer|false the escape character's code point, false for none
---@return string?
function M.similar_substring(pattern, s, esc)
  local nfa = cached("s", pattern, esc, compile_parts)
  local cps, bytes, i = {}, { [0] = 1 }, 1 -- bytes: where the character after a position is
  while i <= #s do
    cps[#cps + 1], i = U8.read(s, i)
    bytes[#cps] = i
  end
  local n = #cps
  local firsts = run(nfa.first, cps, { [0] = true }, 1)
  local lasts = run(nfa.last_back, cps, { [n] = true }, -1)
  local middles = run(nfa.middle_back, cps, lasts, -1)
  for a = 0, n do
    if firsts[a] and middles[a] then
      local ends = run(nfa.middle, cps, { [a] = true }, 1)
      for b = n, a, -1 do
        if ends[b] and lasts[b] then
          return s:sub(bytes[a], bytes[b] - 1)
        end
      end
    end
  end
  return nil
end

return M
