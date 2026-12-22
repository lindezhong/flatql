-- The standard's regular expressions (LIKE_REGEX, the *_REGEX functions, a JSON path's
-- like_regex): XQuery's (W3C XPath and XQuery Functions 3.1, 5.6), which are XML Schema's with
-- ^ and $, groups, reluctant quantifiers and back-references. Characters are code points
-- (unicode.lua has their classes and case variants). Newlines are SQL's: \n, \r, \r\n (one
-- character for . and \s), U+0085, U+2028 and U+2029.
--
-- A pattern is parsed to a tree, and this compiled to states { op, ... }, out the next one:
--   char a: the code point        set a: a set (below); pair: takes \r\n too
--   split list: the next states, the preferred first
--   save a: a group's border      bol, eol: ^ and $
--   ref a: a back-reference       match
--   loop: a split that does not go round again without reading, enter a: before the loop a
-- They run in step with the text as a list of threads in order of preference (Pike's
-- machine): time linear in the text, and of the matches at a place the one a backtracking
-- matcher finds first. Only a pattern with a back-reference is run by backtracking.
local E = require("flatql.error")
local U = require("flatql.unicode")
local U8 = require("flatql.utf8util")

local M = {}

local MAX_STATES = 100000
local MAX_STEPS = 5000000 -- of the backtracking matcher
local MAX_DEPTH = 250 -- of parentheses

local byte, find = string.byte, string.find

local function invalid(what, ...)
  E.raise_state("ERROR", "2201S", "invalid regular expression: " .. what, ...)
end

-- Sets of characters ----------------------------------------------------------------------
-- { from, to, from, to, ... } in order, apart from each other; known: what has been asked.

-- The ranges in any order as a set.
local function set_of(ranges)
  local list = {}
  for i = 1, #ranges, 2 do
    list[#list + 1] = { ranges[i], ranges[i + 1] }
  end
  table.sort(list, function(a, b)
    return a[1] < b[1]
  end)
  local out, n = { known = {} }, 0
  for _, r in ipairs(list) do
    if n > 0 and r[1] <= out[n] + 1 then
      if r[2] > out[n] then
        out[n] = r[2]
      end
    else
      out[n + 1], out[n + 2] = r[1], r[2]
      n = n + 2
    end
  end
  return out
end

local function complement(set)
  local out, at = { known = {} }, 0
  for i = 1, #set, 2 do
    if set[i] > at then
      out[#out + 1], out[#out + 2] = at, set[i] - 1
    end
    at = set[i + 1] + 1
  end
  if at <= U.MAX then
    out[#out + 1], out[#out + 2] = at, U.MAX
  end
  return out
end

local function append(ranges, more)
  for i = 1, #more do
    ranges[#ranges + 1] = more[i]
  end
end

-- The characters of a that are not in b.
local function minus(a, b)
  local out = {}
  append(out, complement(a))
  append(out, b)
  return complement(set_of(out))
end

local function has(set, c)
  local known = set.known
  local r = known[c]
  if r == nil then
    local lo, hi = 1, #set / 2
    r = false
    while lo <= hi do
      local mid = math.floor((lo + hi) / 2)
      if c < set[2 * mid - 1] then
        hi = mid - 1
      elseif c > set[2 * mid] then
        lo = mid + 1
      else
        r = true
        break
      end
    end
    known[c] = r
  end
  return r
end

local NEWLINES = { 10, 10, 13, 13, 0x85, 0x85, 0x2028, 0x2029 }

local classes = {}

-- The class of an escape: d s w i c, or a category's p{...}.
local function class(name)
  local set = classes[name]
  if set then
    return set
  end
  local ranges = {}
  if name == "s" then
    ranges = { 9, 10, 13, 13, 32, 32, 0x85, 0x85, 0x2028, 0x2029 }
  elseif name == "d" then
    append(ranges, U.category("Nd"))
  elseif name == "w" then -- all but punctuation, separators and others
    append(ranges, U.category("P"))
    append(ranges, U.category("Z"))
    append(ranges, U.category("C"))
  elseif name == "i" or name == "c" then -- XML's NameStartChar and NameChar
    append(ranges, { 58, 58, 65, 90, 95, 95, 97, 122, 0xC0, 0xD6, 0xD8, 0xF6, 0xF8, 0x2FF })
    append(ranges, { 0x370, 0x37D, 0x37F, 0x1FFF, 0x200C, 0x200D, 0x2070, 0x218F })
    append(ranges, { 0x2C00, 0x2FEF, 0x3001, 0xD7FF, 0xF900, 0xFDCF, 0xFDF0, 0xFFFD })
    append(ranges, { 0x10000, 0xEFFFF })
    if name == "c" then
      append(ranges, { 45, 46, 48, 57, 0xB7, 0xB7, 0x300, 0x36F, 0x203F, 0x2040 })
    end
  else
    append(ranges, U.category(name) or {})
  end
  set = set_of(ranges)
  if name == "w" then
    set = complement(set)
  end
  classes[name] = set
  return set
end

-- Ranges with the case variants of their characters.
local function with_variants(ranges)
  local set = set_of(ranges)
  local out = {}
  append(out, set)
  for c, list in pairs(U.variants()) do
    if has(set, c) then
      for _, x in ipairs(list) do
        out[#out + 1], out[#out + 2] = x, x
      end
    end
  end
  return out
end

-- The parser ------------------------------------------------------------------------------

local ESCAPES = { [110] = 10, [114] = 13, [116] = 9 } -- \n \r \t
for c in ("\\|.?*+(){}$-[]^"):gmatch(".") do
  ESCAPES[byte(c)] = byte(c)
end

-- The code points of a pattern; with the flag x those outside brackets without white space.
local function characters(pattern, skip)
  local out, i, depth = {}, 1, 0
  while i <= #pattern do
    local c
    c, i = U8.read(pattern, i)
    if skip and depth == 0 and (c == 32 or c == 9 or c == 10 or c == 13) then
      c = nil
    elseif skip and c == 91 then
      depth = depth + 1
    elseif skip and c == 93 and depth > 0 then
      depth = depth - 1
    end
    out[#out + 1] = c
    if skip and c == 92 and i <= #pattern then -- an escaped bracket is none
      local e, after = U8.read(pattern, i)
      if e == 91 or e == 93 or e == 92 then
        out[#out + 1], i = e, after
      end
    end
  end
  return out
end

-- The tree: { "seq", ... }, { "alt", ... }, { "rep", node, min, max or false, lazy },
-- { "group", node, n }, { "char", c }, { "set", set, pair }, { "ref", n }, { "bol" },
-- { "eol" }; and how many groups there are, and whether a back-reference is.
local function parse(cps, flags)
  local pos, n = 1, #cps
  local groups, closed, refs = 0, {}, false
  local alternatives

  local function char(c)
    local list = flags.i and U.variants()[c]
    if not list then
      return { "char", c }
    end
    local ranges = {}
    for _, x in ipairs(list) do
      ranges[#ranges + 1], ranges[#ranges + 2] = x, x
    end
    return { "set", set_of(ranges) }
  end

  -- What follows a backslash at pos: a character, or a class's set and whether \r\n is one of
  -- it.
  local function escape()
    local c = cps[pos]
    if not c then
      invalid("a \\ at the end")
    end
    pos = pos + 1
    if ESCAPES[c] then
      return ESCAPES[c]
    end
    local letter = c < 128 and string.char(c) or ""
    local lower = letter:lower()
    if find(letter, "[dDsSwWiIcC]") then
      local set = class(lower)
      if lower ~= letter then
        return nil, complement(set)
      end
      return nil, set, letter == "s"
    elseif lower == "p" then
      if cps[pos] ~= 123 then
        invalid("\\%s without a name in braces", letter)
      end
      local name = {}
      pos = pos + 1
      while cps[pos] and cps[pos] ~= 125 do
        name[#name + 1] = U8.encode(cps[pos])
        pos = pos + 1
      end
      if not cps[pos] then
        invalid("\\%s{ without its }", letter)
      end
      pos = pos + 1
      local text = table.concat(name)
      local set
      if text:sub(1, 2) == "Is" then
        local from, to = U.block(text:sub(3))
        set = from and set_of({ from, to })
      elseif text ~= "Cs" and U.category(text) then
        set = class(text)
      end
      if not set then
        invalid("no category or block %s", text)
      end
      return nil, letter == "P" and complement(set) or set
    end
    invalid("the escape \\%s", U8.encode(c))
  end

  -- A character class after its [ : its set.
  local function brackets(depth)
    if depth > MAX_DEPTH then
      invalid("too complex")
    end
    local negated = cps[pos] == 94 -- ^
    if negated then
      pos = pos + 1
    end
    local ranges, sets, start = {}, {}, pos
    local without
    while true do
      local c = cps[pos]
      if not c then
        invalid("a [ without its ]")
      elseif c == 93 then -- ]
        if pos == start then
          invalid("nothing between [ and ]")
        end
        pos = pos + 1
        break
      elseif c == 91 then
        invalid("a [ in brackets must be escaped")
      elseif c == 45 and cps[pos + 1] == 91 and pos > start then -- -[...]: without those
        pos = pos + 2
        without = brackets(depth + 1)
        if cps[pos] ~= 93 then
          invalid("a [ without its ]")
        end
        pos = pos + 1
        break
      end
      pos = pos + 1
      local from, set = c, nil
      if c == 92 then
        from, set = escape()
      end
      if set then
        append(sets, set)
      else
        local to = from
        -- a-z; a hyphen before the ] or a subtraction is itself
        if cps[pos] == 45 and cps[pos + 1] ~= 93 and cps[pos + 1] ~= 91 then
          pos = pos + 1
          to = cps[pos]
          pos = pos + 1
          if to == 92 then
            to = escape()
          end
          if not to or to < from then
            invalid("a range in brackets")
          end
        end
        ranges[#ranges + 1], ranges[#ranges + 2] = from, to
      end
    end
    if flags.i then
      ranges = with_variants(ranges)
    end
    append(ranges, sets)
    local set = set_of(ranges)
    if negated then
      set = complement(set)
    end
    return without and minus(set, without) or set
  end

  local function number()
    local v
    while cps[pos] and cps[pos] >= 48 and cps[pos] <= 57 do
      v = (v or 0) * 10 + cps[pos] - 48
      pos = pos + 1
    end
    if v and v > MAX_STATES then
      invalid("too complex")
    end
    return v
  end

  -- A quantifier at pos: min, max (false: none), or nil.
  local function quantifier()
    local c = cps[pos]
    if c == 42 or c == 43 or c == 63 then -- * + ?
      pos = pos + 1
      return c == 43 and 1 or 0, c == 63 and 1
    elseif c == 123 then -- {
      pos = pos + 1
      local min = number()
      local max = min ---@type integer|false|nil
      if min and cps[pos] == 44 then
        pos = pos + 1
        max = number() or false
      end
      if not min or cps[pos] ~= 125 or (max and max < min) then
        invalid("a quantifier")
      end
      pos = pos + 1
      return min, max or false
    end
    return nil
  end

  local function atom(depth)
    local c = cps[pos]
    pos = pos + 1
    if c == 40 then -- (
      local group
      if cps[pos] == 63 then
        if cps[pos + 1] ~= 58 then
          invalid("(? without :")
        end
        pos = pos + 2
      else
        groups = groups + 1
        group = groups
      end
      if depth > MAX_DEPTH then
        invalid("too complex")
      end
      local node = alternatives(depth + 1)
      if cps[pos] ~= 41 then
        invalid("a ( without its )")
      end
      pos = pos + 1
      if group then
        closed[group] = true
        return { "group", node, group }
      end
      return node
    elseif c == 91 then
      return { "set", brackets(1) }
    elseif c == 46 then -- .
      if flags.s then
        return { "set", complement({}), true }
      end
      return { "set", complement(NEWLINES) }
    elseif c == 94 then
      return { "bol" }
    elseif c == 36 then
      return { "eol" }
    elseif c == 92 and cps[pos] and cps[pos] >= 49 and cps[pos] <= 57 then -- \1
      local group = cps[pos] - 48
      pos = pos + 1
      while cps[pos] and cps[pos] >= 48 and cps[pos] <= 57 do
        local more = group * 10 + cps[pos] - 48
        if more > groups then
          break
        end
        group, pos = more, pos + 1
      end
      if not closed[group] then
        invalid("no group for \\%d before it", group)
      end
      refs = true
      return { "ref", group }
    elseif c == 92 then
      local one, set, pair = escape()
      return one and char(one) or { "set", set, pair }
    elseif c == 42 or c == 43 or c == 63 or c == 123 then
      invalid("a quantifier with nothing before it")
    elseif c == 93 or c == 125 then
      invalid("a %s must be escaped", string.char(c))
    end
    return char(c)
  end

  function alternatives(depth)
    local alt = { "alt" } ---@type any[]
    repeat
      local seq = { "seq" } ---@type any[]
      while pos <= n and cps[pos] ~= 124 and cps[pos] ~= 41 do
        local node = atom(depth)
        local min, max = quantifier()
        if min then
          local lazy = cps[pos] == 63
          if lazy then
            pos = pos + 1
          end
          node = { "rep", node, min, max, lazy }
        end
        seq[#seq + 1] = node
      end
      alt[#alt + 1] = seq
      local more = cps[pos] == 124
      if more then
        pos = pos + 1
      end
    until not more
    return #alt == 2 and alt[2] or alt
  end

  local tree
  if flags.q then
    tree = { "seq" } ---@type any[]
    for i = 1, n do
      tree[i + 1] = char(cps[i])
    end
  else
    tree = alternatives(1)
    if pos <= n then
      invalid("a ) without its (")
    end
  end
  return tree, groups, refs
end

-- The states ------------------------------------------------------------------------------

local function assemble(tree)
  local count = 0
  local function new(op, a)
    count = count + 1
    if count > MAX_STATES then
      invalid("too complex")
    end
    return { op = op, a = a, mark = 0 }
  end
  -- emit(node, out): the first state of a node after which out follows.
  local emit
  local function split(op, body, out, lazy)
    local st = new(op)
    st.list = lazy and { out, body } or { body, out }
    st.body = body
    return st
  end
  function emit(node, out)
    local op = node[1]
    if op == "seq" then
      for i = #node, 2, -1 do
        out = emit(node[i], out)
      end
      return out
    elseif op == "alt" then
      local st = new("split")
      st.list = {}
      for i = 2, #node do
        st.list[i - 1] = emit(node[i], out)
      end
      return st
    elseif op == "group" then
      local close = new("save", 2 * node[3] + 1)
      close.out = out
      local open = new("save", 2 * node[3])
      open.out = emit(node[2], close)
      return open
    elseif op ~= "rep" then
      local st = new(op, node[2])
      st.out = out
      if node[3] then -- \r\n as one: \n after it
        st.pair = new("char", 10)
        st.pair.out = out
      end
      return st
    end
    -- rep: min copies, then a loop or (max - min) optional copies, each in the one before.
    local body, min, max, lazy = node[2], node[3], node[4], node[5]
    if max then
      local rest = out
      for _ = min + 1, max do
        rest = split("split", emit(body, rest), out, lazy)
      end
      out = rest
    else
      local loop = new("loop")
      loop.body = emit(body, loop)
      loop.list = lazy and { out, loop.body } or { loop.body, out }
      out = new("enter", loop)
      out.out = loop
    end
    for _ = 1, min do
      out = emit(body, out)
    end
    return out
  end
  return emit(tree, new("match"))
end

-- The characters every match begins with, as text (case mattering), or nil.
local function literal_prefix(tree)
  local out = {}
  local function walk(node) -- whether what follows node goes on
    local op = node[1]
    if op == "char" then
      out[#out + 1] = U8.encode(node[2])
      return true
    elseif op == "seq" then
      for i = 2, #node do
        if not walk(node[i]) then
          return false
        end
      end
      return true
    elseif op == "group" then
      return walk(node[2])
    elseif op == "rep" and node[3] > 0 then
      walk(node[2])
    end
    return false
  end
  walk(tree)
  return #out > 0 and table.concat(out) or nil
end

local FLAGS = { i = true, m = true, s = true, x = true, q = true }

local cache, cached = {}, 0

---A pattern with its flags, compiled; an error when either is wrong.
---@param pattern string
---@param flags string?
---@return table re
function M.compile(pattern, flags)
  flags = flags or ""
  local key = flags .. "\0" .. pattern
  local re = cache[key]
  if re then
    return re
  end
  local set = {}
  for f in flags:gmatch("[^\128-\191][\128-\191]*") do
    if not FLAGS[f] then
      E.raise_state("ERROR", "2201T", 'invalid regular expression flag: "%s"', f)
    end
    set[f] = true
  end
  local tree, groups, refs = parse(characters(pattern, set.x and not set.q), set)
  local first = tree
  while first[1] == "seq" and first[2] do
    first = first[2]
  end
  re = {
    start = assemble(tree),
    groups = groups,
    refs = refs,
    lines = set.m or false,
    nocase = set.i or false,
    prefix = literal_prefix(tree),
    anchored = first[1] == "bol" and not set.m,
  }
  if cached >= 256 then
    cache, cached = {}, 0
  end
  cache[key], cached = re, cached + 1
  return re
end

-- Matching --------------------------------------------------------------------------------

-- The length of the newline at byte i of s, or nil.
local function newline(s, i)
  local c = byte(s, i)
  if c == 10 then
    return 1
  elseif c == 13 then
    return byte(s, i + 1) == 10 and 2 or 1
  elseif c == 0xC2 then
    return byte(s, i + 1) == 0x85 and 2 or nil
  elseif c == 0xE2 and byte(s, i + 1) == 0x80 then
    local c3 = byte(s, i + 2)
    return (c3 == 0xA8 or c3 == 0xA9) and 3 or nil
  end
  return nil
end

-- Whether ^ (bol) or $ (eol) matches before byte i. In lines (the flag m): after a newline
-- that is not the last character, before a newline, and at the end when no newline is there.
local function at_border(re, op, s, i)
  local n = #s
  if op == "bol" then
    if i == 1 then
      return true
    elseif not re.lines or i > n then
      return false
    end
    if byte(s, i) == 10 and byte(s, i - 1) == 13 then
      return false -- inside \r\n
    end
    return newline(s, i - 1) == 1
      or (i > 2 and newline(s, i - 2) == 2)
      or (i > 3 and newline(s, i - 3) == 3)
  elseif not re.lines then
    return i > n
  elseif i <= n then
    return newline(s, i) ~= nil and not (byte(s, i) == 10 and i > 1 and byte(s, i - 1) == 13)
  end
  local c = byte(s, n)
  return not (
    c == 10
    or c == 13
    or (n > 1 and newline(s, n - 1) == 2)
    or (n > 2 and newline(s, n - 2) == 3)
  )
end

local function copy(list)
  local out = {}
  for k, v in pairs(list) do
    out[k] = v
  end
  return out
end

local mark = 0 -- a number for each list of threads: the states in it have it

-- Pike's machine. caps[k]: where group k / 2 begins (k even) or what follows it (odd); 0 is
-- the match. want: "groups", "match" (its place only) or "test" (whether there is one).
local function pike(re, s, from, want)
  local start, prefix = re.start, re.prefix
  local n = #s
  local states, caps, count = {}, {}, 0
  local spare, spare_caps = {}, {} -- the lists of the place before, used again
  local stack, stack_caps = {}, {}
  local groups = want == "groups"
  local place = want == "test" and {} or nil -- (no place is asked for)

  -- Adds the thread at st, and those reached from it without reading, before byte i.
  local function add(st, cap, i)
    local top = 1
    stack[1], stack_caps[1] = st, cap
    while top > 0 do
      st, cap = stack[top], stack_caps[top]
      top = top - 1
      while st and st.mark ~= mark do
        st.mark = mark
        local op = st.op
        if op == "split" or op == "loop" then
          local list = st.list
          for k = #list, 2, -1 do
            top = top + 1
            stack[top], stack_caps[top] = list[k], cap
          end
          st = list[1]
        elseif op == "enter" then
          st = st.out
        elseif op == "save" then
          if groups then
            cap = copy(cap)
            cap[st.a] = i
          end
          st = st.out
        elseif op == "bol" or op == "eol" then
          st = at_border(re, op, s, i) and st.out or nil
        else
          count = count + 1
          states[count], caps[count] = st, cap
          st = nil
        end
      end
    end
  end

  local found
  local i = from
  mark = mark + 1
  while true do
    if not found then
      if count == 0 then
        if re.anchored and i > 1 then
          return nil
        elseif prefix then
          local at = find(s, prefix, i, true)
          if not at then
            return nil
          end
          i = at
        end
      end
      if not (re.anchored and i > 1) then
        add(start, place or { [0] = i }, i)
      end
    end
    if count == 0 and (found or i > n) then
      return found
    end
    local c, after
    if i <= n then
      c, after = U8.read(s, i)
    else
      c, after = -1, i
    end
    local pair = c == 13 and byte(s, i + 1) == 10
    local now, now_caps, now_count = states, caps, count
    states, caps, count = spare, spare_caps, 0
    spare, spare_caps = now, now_caps
    mark = mark + 1
    for k = 1, now_count do
      local st = now[k]
      local op = st.op
      if op == "match" then
        if want == "test" then
          return true
        end
        found = now_caps[k]
        found[1] = i
        break -- those after it are less preferred
      elseif c == st.a then
        add(st.out, now_caps[k], after)
      elseif op == "set" and c >= 0 and has(st.a, c) then
        add(pair and st.pair or st.out, now_caps[k], after)
      end
    end
    if i > n then
      return found
    end
    i = after
  end
end

-- The byte after the text of group st.a repeated at i, or nil.
local function repeated(re, s, st, cap, i)
  local from, to = cap[2 * st.a], cap[2 * st.a + 1]
  if not from or not to then
    return i -- a group that matched nothing yet: the empty text
  elseif not re.nocase then
    local len = to - from
    return s:sub(i, i + len - 1) == s:sub(from, to - 1) and i + len or nil
  end
  local variants = U.variants()
  while from < to do
    if i > #s then
      return nil
    end
    local a, b
    a, from = U8.read(s, from)
    b, i = U8.read(s, i)
    if a ~= b then
      local same = false
      for _, x in ipairs(variants[a] or {}) do
        same = same or x == b
      end
      if not same then
        return nil
      end
    end
  end
  return i
end

-- Backtracking, from each place in turn. cap[loop]: where the loop's last round began.
local function backtrack(re, s, from)
  local n, steps = #s, 0
  local start = from
  while start <= n + 1 do
    local stack, places, caps, top = { re.start }, { start }, { { [0] = start } }, 1
    while top > 0 do
      local st, i, cap = stack[top], places[top], caps[top]
      top = top - 1
      while st do
        steps = steps + 1
        if steps > MAX_STEPS then
          E.raise("ERROR", "a regular expression with back-references takes too many steps")
        end
        local op = st.op
        if op == "match" then
          cap[1] = i
          return cap
        elseif op == "split" or (op == "loop" and cap[st] ~= i) then
          if op == "loop" then
            cap = copy(cap)
            cap[st] = i
          end
          for k = #st.list, 2, -1 do
            top = top + 1
            stack[top], places[top], caps[top] = st.list[k], i, cap
          end
          st = st.list[1]
        elseif op == "enter" then
          if cap[st.a] then
            cap = copy(cap)
            cap[st.a] = nil
          end
          st = st.out
        elseif op == "loop" then -- a round that read nothing: on with what follows
          st = st.list[1] == st.body and st.list[2] or st.list[1]
        elseif op == "save" then
          cap = copy(cap)
          cap[st.a] = i
          st = st.out
        elseif op == "bol" or op == "eol" then
          st = at_border(re, op, s, i) and st.out or nil
        elseif op == "ref" then
          i = repeated(re, s, st, cap, i)
          st = i and st.out
        elseif i > n then
          st = nil
        else
          local c, after = U8.read(s, i)
          if op == "char" and c == st.a then
            st = st.out
          elseif op == "set" and has(st.a, c) then
            st = c == 13 and byte(s, after) == 10 and st.pair or st.out
          else
            st = nil
          end
          i = after
        end
      end
    end
    if re.anchored then
      return nil
    end
    local _
    if start <= n then
      _, start = U8.read(s, start)
    else
      start = start + 1
    end
  end
  return nil
end

---Whether a pattern matches a part of s.
---@param re table
---@param s string
---@return boolean
function M.test(re, s)
  if re.refs then
    return backtrack(re, s, 1) ~= nil
  end
  return pike(re, s, 1, "test") ~= nil
end

---The first match in s from byte from on: where it begins, and what follows it; with groups
---also where each group's last text begins and ends, { [2k] = from, [2k + 1] = after }.
---@param re table
---@param s string
---@param from integer
---@param groups boolean?
---@return integer? from
---@return integer? after
---@return table? groups
function M.find(re, s, from, groups)
  local cap
  if re.refs then
    cap = backtrack(re, s, from)
  else
    cap = pike(re, s, from, groups and "groups" or "match")
  end
  if not cap then
    return nil
  end
  ---@cast cap table
  return cap[0], cap[1], groups and cap or nil
end

return M
