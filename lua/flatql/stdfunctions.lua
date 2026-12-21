-- Functions only the standard's syntax calls, with PostgreSQL's meaning where SQLite's
-- function of that name means another thing: SUBSTRING(s FROM a FOR b) is not substr(s, a,
-- b), whose negative a counts from the end and negative b takes characters before a. The
-- parser names one with a call's std (planner.lua call). Not in the realm: no name reaches
-- them.
local E = require("flatql.error")
local T = require("flatql.types")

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
  return T.compare(a, b) < 0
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
    elseif T.is_real(v) then
      local text = T.totext(v) --[[@as string]]
      node[i] = jv.parse(text) or { t = "s", v = text }
    else
      node[i] = { t = "s", v = T.is_blob(v) and v.s or T.totext(v) }
    end
  end
  return node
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
    local cell = { t = "a", n = 2, row_node(...), { t = "z" } }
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
    local node = row_node(...)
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

return M
