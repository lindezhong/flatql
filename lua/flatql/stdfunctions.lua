-- Functions only the standard's syntax calls, with PostgreSQL's meaning where SQLite's
-- function of that name means another thing: SUBSTRING(s FROM a FOR b) is not substr(s, a,
-- b), whose negative a counts from the end and negative b takes characters before a. The
-- parser names one with a call's std (planner.lua call). Not in the realm: no name reaches
-- them. So are the functions with a syntax of their own (SUBSTRING ... SIMILAR, *_REGEX).
local E = require("flatql.error")
local T = require("flatql.types")
local U8 = require("flatql.utf8util")

local substr = require("flatql.functions.substr").fn

local M = {}

-- SUBSTRING(s FROM a [FOR b]) (varlena.c text_substring): the characters from the a-th to
-- the (a + b - 1)-th, those before the first left out; a negative b is an error. Bytes of
-- a blob.
M.substring = {
  name = "substring",
  nargs = { 2, 3 },
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(_, s, a, b)
    if type(a) == "string" or type(b) == "string" then
      -- Text there is PostgreSQL's pattern forms (a regular expression; SQL:1999's
      -- SIMILAR pattern FOR its escape), which flatql has not.
      E.raise("UNSUPPORTED", "SUBSTRING with a pattern is not supported")
    end
    local start = T.intvalue(a)
    local first = start < 1 and 1 or start
    if b == nil then
      return substr(nil, s, first)
    end
    local len = T.intvalue(b)
    if len < 0 then
      E.raise("ERROR", "negative substring length not allowed")
    end
    local stop = start + len -- the first character after
    return substr(nil, s, first, stop > first and stop - first or 0)
  end,
}

-- SUBSTRING, POSITION and OVERLAY with USING OCTETS (the standard's T062): places and lengths
-- in bytes of UTF-8, or in octets of the text's character set (cx.units: charset.lua). No
-- character is split: one that begins before the place, or ends after the last octet, is left out
-- (the standard leaves that open). Of a blob they are the others.
local function octets_of(cx, text)
  return cx.units and cx.units.length(text) or #text
end
-- The first byte of the character that has the octet at a place; of the first that begins there
-- or after it.
local function start_of(cx, text, place)
  if cx.units then
    return (cx.units.at(text, place))
  end
  return U8.start_of(text, place)
end
local function start_from(cx, text, place)
  if cx.units then
    local i, first = cx.units.at(text, place)
    return first and i or U8.skip(text, i)
  end
  return U8.start_from(text, place)
end

M.substring_octets = {
  name = "substring",
  nargs = { 2, 3 },
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(cx, s, a, b)
    if T.is_blob(s) then
      return M.substring.fn(cx, s, a, b)
    end
    local text = T.totext(s) --[[@as string]]
    local start = T.intvalue(a)
    local stop = octets_of(cx, text) + 1 -- the first octet after
    if b ~= nil then
      local len = T.intvalue(b)
      if len < 0 then
        E.raise("ERROR", "negative substring length not allowed")
      end
      stop = math.min(stop, start + len)
    end
    if start > octets_of(cx, text) or stop <= 1 then
      return ""
    end
    return text:sub(start_from(cx, text, math.max(start, 1)), start_of(cx, text, stop) - 1)
  end,
}

M.position_octets = {
  name = "position",
  nargs = 2,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(cx, s, part)
    local text = T.is_blob(s) and s.s or T.totext(s) --[[@as string]]
    local sought = T.is_blob(part) and part.s or T.totext(part) --[[@as string]]
    local at = text:find(sought, 1, true)
    return at and octets_of(cx, text:sub(1, at - 1)) + 1 or 0
  end,
}

M.overlay_octets = {
  name = "overlay",
  nargs = { 3, 4 },
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(cx, s, r, start, count)
    if T.is_blob(s) then
      return require("flatql.functions.overlay").fn(cx, s, r, start, count)
    end
    local text = T.totext(s) --[[@as string]]
    local by = T.is_blob(r) and r.s or T.totext(r) --[[@as string]]
    local from = T.intvalue(start)
    if from <= 0 then
      E.raise("ERROR", "negative substring length not allowed")
    end
    local rest = math.max(from + (count == nil and octets_of(cx, by) or T.intvalue(count)), 1)
    local past = octets_of(cx, text) + 1
    from, rest = math.min(from, past), math.min(rest, past)
    return text:sub(1, start_of(cx, text, from) - 1) .. by .. text:sub(start_from(cx, text, rest))
  end,
}

-- NORMALIZE and IS NORMALIZED are of texts only, as PostgreSQL's.
local function normal_form(name, x, form)
  if type(x) ~= "string" then
    E.raise("ERROR", "function %s(%s) does not exist", name, T.type_name(x))
  end
  return require("flatql.normalize").normalize(x, form)
end

-- NORMALIZE(s, form [, length]) (the standard's F394; 9075-2 6.30): the text in the form, at
-- most so many characters.
M.normalize = {
  name = "normalize",
  nargs = { 2, 3 },
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(_, x, form, length)
    local s = normal_form("normalize", x, form)
    if length and U8.length(s) > length then
      E.raise("MISMATCH", "value too long for type character varying(%d)", length)
    end
    return s
  end,
}

-- x IS [form] NORMALIZED (T061; 9075-2 8.12).
M.is_normalized = {
  name = "is_normalized",
  nargs = 2,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(_, x, form)
    return normal_form("is_normalized", x, form) == x
  end,
}

-- SUBSTRING(s SIMILAR pattern ESCAPE c) (the standard's T581; pattern.lua similar_substring):
-- the escape one character, or '' for none (PostgreSQL's).
M.similar_substring = {
  name = "substring",
  nargs = 3,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(_, s, p, esc)
    esc = T.totext(esc) --[[@as string]]
    if U8.length(esc) > 1 then
      E.raise("ERROR", "invalid escape string")
    end
    local c = esc ~= "" and U8.read(esc, 1) or false
    local pattern, text = T.totext(p), T.totext(s)
    ---@cast pattern string
    ---@cast text string
    return require("flatql.pattern").similar_substring(pattern, text, c) or T.NULL
  end,
}

-- EXTRACT(field FROM x) (PostgreSQL's extract: numeric): a field of a date/time value, an
-- INTEGER when whole, else the nearest REAL (datetime.part).
M.extract = {
  name = "extract",
  nargs = 2,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(_, field, x)
    return require("flatql.datetime").part(T.totext(field), x, true)
  end,
}

-- (a - b) DAY TO SECOND (the standard's F052): datetime.difference.
M.interval_difference = {
  name = "interval_difference",
  nargs = 3,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(_, a, b, name)
    return require("flatql.datetime").difference(a, b, name)
  end,
}

-- x AT TIME ZONE zone, x AT LOCAL (PostgreSQL's timezone(zone, x)): datetime.at_zone.
M.timezone = {
  name = "timezone",
  nargs = { 1, 2 },
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(_, x, zone)
    return require("flatql.datetime").at_zone(x, zone)
  end,
}

-- (s1, e1) OVERLAPS (s2, e2) (timestamp.c overlaps_timestamp; SQL:2023 8.14): an end that is
-- an interval is its start plus it; each pair ordered; NULL where the standard's
-- (s1 > s2 AND (s1 < e2 OR e1 < e2)) OR ... is unknown.
local function lt(a, b)
  return T.compare(T.beside(a, b)) < 0
end
M.overlaps = {
  name = "overlaps",
  nargs = 4,
  deterministic = true,
  trusted = true,
  fn = function(_, s1, e1, s2, e2)
    local NULL = T.NULL
    local function pair(s, e)
      if e ~= NULL and T.typeof(e) == "interval" then
        e = T.arith("+", s, e)
      end
      if s == NULL then
        return e, NULL
      elseif e ~= NULL and lt(e, s) then
        return e, s
      end
      return s, e
    end
    s1, e1 = pair(s1, e1)
    s2, e2 = pair(s2, e2)
    if s1 == NULL or s2 == NULL then
      return NULL
    end
    if lt(s2, s1) then
      if e2 == NULL then
        return NULL
      end
      return lt(s1, e2) and 1 or (e1 == NULL and NULL or 0)
    elseif lt(s1, s2) then
      if e1 == NULL then
        return NULL
      end
      return lt(s2, e1) and 1 or (e2 == NULL and NULL or 0)
    end
    return (e1 == NULL or e2 == NULL) and NULL or 1
  end,
}

-- TABLESAMPLE (planner sample_where): whether the sample takes a row, of the percent
-- (0 to 100), and, with REPEATABLE, of the seed and the row's columns: the same rows each
-- time for the same table (two equal rows alike); without it at random.
local MOD = 2147483647 -- Park-Miller's modulus: products below 2^53 stay exact
M.tablesample = {
  name = "tablesample",
  nargs = -1,
  trusted = true,
  fn = function(_, percent, repeatable, seed, ...)
    if percent == T.NULL then
      E.raise("ERROR", "TABLESAMPLE parameter cannot be null")
    end
    local p = T.realvalue(percent)
    if not (p >= 0 and p <= 100) then
      E.raise("ERROR", "sample percentage must be between 0 and 100")
    end
    local u
    if repeatable then
      if seed == T.NULL then
        E.raise("ERROR", "TABLESAMPLE REPEATABLE parameter cannot be null")
      end
      local n = select("#", ...)
      local key = T.tuple_key({ ... }, n) .. "\0" .. tostring(T.totext(seed))
      local h = 7
      for i = 1, #key do
        h = (h * 31 + key:byte(i)) % MOD
      end
      -- squared (exactly, in 16-bit halves) and stepped: a nonlinear mix, so that rows
      -- of keys in a row do not fall in a pattern
      for r = 1, 4 do
        local hi, lo = math.floor(h / 65536), h % 65536
        h = ((h * hi % MOD) * 65536 % MOD + h * lo + r) % MOD
        h = (h * 48271) % MOD
      end
      u = h / MOD
    else
      u = math.random()
    end
    return u * 100 < p
  end,
}

-- SEARCH and CYCLE of a recursive WITH query (planner search_cycle): the sequence and
-- path columns are JSON values, flatql having no arrays. A row's columns as a JSON array.
local function row_node(...)
  local jv = require("flatql.jsonvalue")
  local node = { t = "a", n = select("#", ...) }
  for i = 1, node.n do
    local v = select(i, ...)
    local t = type(v)
    if v == T.NULL then
      node[i] = { t = "z" }
    elseif t == "boolean" then
      node[i] = { t = "b", v = v }
    elseif t == "number" then
      node[i] = { t = "n", v = ("%d"):format(v) }
    elseif T.is_json(v) then
      node[i] = T.json_tree(v)
    elseif T.is_multiset(v) then
      -- its elements in the order of their texts: equal multisets are the same in CYCLE's path
      local list, texts = { t = "a", n = v.n }, {}
      for k = 1, v.n do
        list[k] = row_node(v[k])[1]
        texts[list[k]] = jv.encode(list[k])
      end
      table.sort(list, function(a, b)
        return texts[a] < texts[b]
      end)
      node[i] = list
    elseif T.is_boxed(v) or T.is_row(v) then
      local text = T.totext(v) --[[@as string]]
      node[i] = jv.parse(text) or { t = "s", v = text }
    else
      node[i] = { t = "s", v = T.is_blob(v) and v.s or T.totext(v) }
    end
  end
  return node
end

-- SEARCH orders rows, which a multiset does not have.
local function ordered(...)
  for i = 1, T.multisets and select("#", ...) or 0 do
    if T.is_multiset((select(i, ...))) then
      T.no_multiset("SEARCH")
    end
  end
  return row_node(...)
end

local function json_of(tree)
  return T.json(require("flatql.jsonvalue").encode(tree), tree)
end

-- SEARCH DEPTH FIRST: the path from the first row, as [row, [row, ... [row, null]]], which
-- JSON's order (an array's elements in turn, null first) sorts depth first.
M.search_depth = {
  name = "search_depth",
  nargs = -1,
  deterministic = true,
  trusted = true,
  fn = function(_, prev, ...)
    local cell = { t = "a", n = 2, ordered(...), { t = "z" } }
    if prev == T.NULL then
      return json_of(cell)
    end
    local function append(node)
      if node.t == "z" then
        return cell
      end
      return { t = "a", n = 2, node[1], append(node[2]) }
    end
    return json_of(append(T.json_tree(prev)))
  end,
}

-- SEARCH BREADTH FIRST: [depth, columns...], depth from 0.
M.search_breadth = {
  name = "search_breadth",
  nargs = -1,
  deterministic = true,
  trusted = true,
  fn = function(_, prev, ...)
    local node = ordered(...)
    local depth = prev == T.NULL and 0 or tonumber(T.json_tree(prev)[1].v) + 1
    table.insert(node, 1, { t = "n", v = ("%d"):format(depth) })
    node.n = node.n + 1
    return json_of(node)
  end,
}

-- CYCLE's path: [row, ...], the row's columns appended.
M.cycle_path = {
  name = "cycle_path",
  nargs = -1,
  deterministic = true,
  trusted = true,
  fn = function(_, prev, ...)
    local node = { t = "a", n = 0 }
    if prev ~= T.NULL then
      for i, e in ipairs(T.json_tree(prev)) do
        node[i] = e
      end
      node.n = T.json_tree(prev).n
    end
    node.n = node.n + 1
    node[node.n] = row_node(...)
    return json_of(node)
  end,
}

-- Whether the row's columns are in CYCLE's path: TRUE or FALSE.
M.cycle_has = {
  name = "cycle_has",
  nargs = -1,
  deterministic = true,
  trusted = true,
  fn = function(_, path, ...)
    local jv = require("flatql.jsonvalue")
    local row = row_node(...)
    local tree = T.json_tree(path)
    for i = 1, tree.n do
      if jv.compare(tree[i], row) == 0 then
        return true
      end
    end
    return false
  end,
}

-- The functions of regular expressions (F842-F846; regex.lua) --------------------------------
-- f(pattern, ..., ctx.opts: which argument is each clause's). NULL when an argument is.

-- A clause's whole number, at least least; default when it is not there.
local function whole(ctx, args, clause, default, least)
  local k = ctx.opts[clause]
  if not k then
    return default
  end
  local n = T.intvalue(args[k])
  if n < least then
    E.raise("ERROR", "%s in %s() must be at least %d", clause:upper(), ctx.name, least)
  end
  return n
end

-- The pattern compiled, the text, and the byte where FROM is: past the text's end when it is.
-- A byte inside a character (USING OCTETS) is the next character's.
local function subject(ctx, args)
  local o = ctx.opts
  local flags = o.flag and T.totext(args[o.flag]) or ""
  local pattern, s = T.totext(args[1]), T.totext(args[o.text])
  ---@cast flags string
  ---@cast pattern string
  ---@cast s string
  local re = require("flatql.regex").compile(pattern, flags)
  local from = whole(ctx, args, "from", 1, 1)
  local at = 1
  if o.octets and ctx.units then
    at = from > octets_of(ctx, s) + 1 and #s + 2 or start_from(ctx, s, from)
  elseif o.octets then
    at = math.min(from, #s + 2)
    while at <= #s and s:byte(at) >= 0x80 and s:byte(at) < 0xC0 do
      at = at + 1
    end
  else
    for _ = 2, from do
      if at > #s then
        at = #s + 2 -- (behind the end: no match, not even an empty one)
        break
      end
      at = U8.skip(s, at)
    end
  end
  return re, s, at
end

-- The matches of re in s from byte at on, one a call: where it begins, what follows it, its
-- groups. An empty match is one too, but the next one begins a character on (PostgreSQL's).
local function matches(re, s, at, groups)
  local find = require("flatql.regex").find
  return function()
    if at > #s + 1 then
      return nil
    end
    local from, after, caps = find(re, s, at, groups)
    if not from or not after then
      at = #s + 2
      return nil
    elseif after > from then
      at = after
    else
      at = after <= #s and U8.skip(s, after) or after + 1
    end
    return from, after, caps
  end
end

-- The match OCCURRENCE says (the first), or its GROUP: where it begins and what follows it.
local function occurrence(ctx, args)
  local re, s, at = subject(ctx, args)
  local n = whole(ctx, args, "occurrence", 1, 1)
  local group = whole(ctx, args, "group", 0, 0)
  local next_match = matches(re, s, at, group > 0)
  local from, after, caps
  for _ = 1, n do
    from, after, caps = next_match()
    if not from then
      return s, nil, nil
    end
  end
  if group > 0 then
    ---@cast caps table
    from, after = caps[2 * group], caps[2 * group + 1]
    if not after then
      from = nil
    end
  end
  return s, from, after
end

local function regex_function(name, fn)
  M[name] = {
    name = name,
    nargs = -1,
    deterministic = true,
    returns_null_on_null = true,
    trusted = true,
    fn = function(ctx, ...)
      return fn(ctx, { ... })
    end,
  }
end

-- OCCURRENCES_REGEX(p [FLAG f] IN s [FROM n] [USING u]): how many matches there are.
regex_function("occurrences_regex", function(ctx, args)
  local n = 0
  for _ in matches(subject(ctx, args)) do
    n = n + 1
  end
  return n
end)

-- POSITION_REGEX([START | AFTER] p [FLAG f] IN s [FROM n] [USING u] [OCCURRENCE n] [GROUP n]):
-- where it begins, or what follows it; 0 when it is not there.
regex_function("position_regex", function(ctx, args)
  local s, from, after = occurrence(ctx, args)
  if not from then
    return 0
  end
  local at = ctx.opts.after and after or from
  local before = s:sub(1, at - 1)
  return (ctx.opts.octets and octets_of(ctx, before) or U8.length(before)) + 1
end)

-- SUBSTRING_REGEX(p [FLAG f] IN s [FROM n] [USING u] [OCCURRENCE n] [GROUP n]): its text.
regex_function("substring_regex", function(ctx, args)
  local s, from, after = occurrence(ctx, args)
  return from and s:sub(from, after - 1) or T.NULL
end)

-- A replacement as its parts, texts and groups' numbers: $1, \$ and \\ in it (XQuery's
-- fn:replace). $12 is the group 1 and a 2 when there are fewer than 12.
local function replacement(text, groups)
  local parts, i = {}, 1 ---@type any[], integer
  while i <= #text do
    local plain = text:match("^[^$\\]+", i)
    local digits = text:match("^%$(%d+)", i)
    if plain then
      parts[#parts + 1] = plain
      i = i + #plain
    elseif digits then
      while #digits > 1 and tonumber(digits) > groups do
        digits = digits:sub(1, -2)
      end
      parts[#parts + 1] = tonumber(digits)
      i = i + 1 + #digits
    elseif text:find("^\\[$\\]", i) then
      parts[#parts + 1] = text:sub(i + 1, i + 1)
      i = i + 2
    else
      E.raise("ERROR", "invalid replacement string: $ without a number, or \\ before no $ or \\")
    end
  end
  return parts
end

-- TRANSLATE_REGEX(p [FLAG f] IN s [WITH r] [FROM n] [USING u] [OCCURRENCE n | ALL]): s with r
-- in place of the matches.
regex_function("translate_regex", function(ctx, args)
  local re, s, at = subject(ctx, args)
  local o = ctx.opts
  local with = o.with and T.totext(args[o.with]) or "" --[[@as string]]
  local only = whole(ctx, args, "occurrence", nil, 1)
  local flags = o.flag and T.totext(args[o.flag]) or "" --[[@as string]]
  local plain = flags:find("q", 1, true)
  local parts = plain and { with } or replacement(with, re.groups) ---@type any[]
  local out, copied, n = {}, 1, 0
  for from, after, caps in matches(re, s, at, true) do
    n = n + 1
    if not only or n == only then
      if after == from then
        E.raise("ERROR", "the pattern of translate_regex() matches the empty text")
      end
      out[#out + 1] = s:sub(copied, from - 1)
      for _, part in ipairs(parts) do
        if part == 0 then
          part = s:sub(from, after - 1)
        elseif type(part) == "number" then
          local a, b = caps[2 * part], caps[2 * part + 1]
          part = a and b and s:sub(a, b - 1) or ""
        end
        out[#out + 1] = part
      end
      copied = after
      if only then
        break
      end
    end
  end
  return table.concat(out) .. s:sub(copied)
end)

local XML_PREDICATES = { is_content = true, is_document = true, is_valid = true }

-- SQL/JSON's (sqljson.lua) and SQL/XML's (sqlxml.lua), loaded at their first use.
setmetatable(M, {
  __index = function(_, k)
    local xml = k:find("^xml") or k:find("_to_xml") or XML_PREDICATES[k]
    return require(xml and "flatql.sqlxml" or "flatql.sqljson")[k]
  end,
})

return M
