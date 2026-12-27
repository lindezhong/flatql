-- Content models of XML Schema as automata (W3C XML Schema 1.0 Part 1, 3.8, 3.9): of a particle
-- (xsd.lua) its places (Glushkov's), each an element or a wildcard with what may follow it. A
-- place counts its own repetitions; a group that repeats is copied. So a content is checked in one
-- pass. A state is a list of { place, count }, or { seen } for an xs:all; the first is "start".
local T = require("flatql.xsdtype")

local M = {}

local MAX = 4294967295
local MAX_PLACES = 10000
local MAX_PAIRS = 5000 -- of states, when two models are compared

local function key(x)
  return x.uri .. "}" .. x.name
end

---Whether a particle takes no element too.
---@param p table?
---@return boolean
function M.empty(p)
  if not p or p.min == 0 or p.max == 0 then
    return true
  elseif not p.items then
    return false
  end
  for _, x in ipairs(p.items) do
    if M.empty(x) == (p.kind == "choice") then
      return p.kind == "choice"
    end
  end
  return p.kind ~= "choice"
end

-- The places ----------------------------------------------------------------------------------

local function append(list, more)
  for _, x in ipairs(more) do
    list[#list + 1] = x
  end
end

local function build(m, p)
  local out = { nullable = p.min == 0 or p.max == 0, first = {}, last = {} }
  if p.max == 0 then
    return out
  elseif not p.items then
    local place =
      { origin = p, min = p.min, max = p.max, decl = p.decl, wild = p.wild, follow = {} }
    m.places[#m.places + 1] = place
    place.id = #m.places
    if place.id > MAX_PLACES then
      T.wrong("a content repeats its groups too often")
    end
    out.first[1], out.last[1] = place, place
    return out
  end

  local function follow(from, to)
    for _, a in ipairs(from) do
      append(a.follow, to)
    end
  end

  local function once()
    local x = { nullable = p.kind ~= "choice", first = {}, last = {} }
    for _, item in ipairs(p.items) do
      local y = build(m, item)
      if p.kind == "choice" then
        x.nullable = x.nullable or y.nullable
        append(x.first, y.first)
        append(x.last, y.last)
      else
        follow(x.last, y.first)
        if x.nullable then
          append(x.first, y.first)
        end
        if not y.nullable then
          x.last = {}
        end
        append(x.last, y.last)
        x.nullable = x.nullable and y.nullable
      end
    end
    return x
  end

  local copies = p.max == MAX and math.max(p.min, 1) or p.max
  local before ---@type table?
  for i = 1, copies do
    local x = once()
    if #x.first == 0 then -- (nothing in it)
      out.nullable = out.nullable or x.nullable
      return out
    end
    if before then
      follow(before.last, x.first)
    else
      out.first = x.first
    end
    local least = x.nullable and 1 or math.max(p.min, 1)
    if i >= least then
      append(out.last, x.last)
    end
    out.nullable = out.nullable or x.nullable
    if i == copies and p.max == MAX then
      follow(x.last, x.first)
    end
    before = x
  end
  return out
end

-- Steps ---------------------------------------------------------------------------------------

-- The elements a declaration in a model stands for: itself and those of its substitution group.
local function stand_ins(m, decl)
  local out = { decl }
  local xsd = require("flatql.xsd")
  if decl.global and not decl.block.substitution then
    for _, x in ipairs(m.S.members[key(decl)] or {}) do
      if not x.abstract and xsd.derives(x.type, decl.type, decl.block) then
        out[#out + 1] = x
      end
    end
  end
  return out
end

-- What a list of places takes: { names = { [key] = { { place, decl }, ... } }, wilds = places }.
local function index(m, list)
  local x = { names = {}, wilds = {} }
  local seen = {}
  for _, place in ipairs(list) do
    if seen[place] then -- (it follows in two ways)
      place = nil
    else
      seen[place] = true
    end
    if place and place.wild then
      x.wilds[#x.wilds + 1] = place
    elseif place then
      for _, decl in ipairs(stand_ins(m, place.decl)) do
        local k = key(decl)
        x.names[k] = x.names[k] or {}
        table.insert(x.names[k], { place, decl })
      end
    end
  end
  return x
end

local function follows(m, place)
  place.index = place.index or index(m, place.follow)
  return place.index
end

local function itself(m, place)
  place.own = place.own or index(m, { place })
  return place.own
end

-- Each index a state may go on with, and the count its places then have.
local function ways(m, state)
  local out = {}
  if state == "start" then
    out[1] = { m.start, 1 }
    return out
  elseif state.seen then
    local rest = {}
    for _, place in ipairs(m.places) do
      if not state.seen[place] then
        rest[#rest + 1] = place
      end
    end
    out[1] = { index(m, rest), 1 }
    return out
  end
  for _, at in ipairs(state) do
    local place, n = at[1], at[2]
    if n < place.max then
      local most = place.max == MAX and math.max(place.min, 1) or place.max
      out[#out + 1] = { itself(m, place), math.min(n + 1, most) }
    end
    if n >= place.min then
      out[#out + 1] = { follows(m, place), 1 }
    end
  end
  return out
end

local function go(m, state, found)
  if #found == 0 then
    return nil
  elseif m.all then
    local seen = { [found[1][1]] = true }
    for place in pairs(state ~= "start" and state.seen or {}) do
      seen[place] = true
    end
    return { seen = seen }
  end
  local out, there = {}, {}
  for _, f in ipairs(found) do
    local k = f[1].id .. " " .. f[2]
    if not there[k] then
      there[k] = true
      out[#out + 1] = f
    end
  end
  return out
end

---The state after an element: with the declaration it is by, or the wildcard. nil when it cannot
---be there.
---@param m table
---@param state any
---@param uri string "" for none
---@param name string
---@return any state
---@return table? decl
---@return table? wild
function M.step(m, state, uri, name)
  local found, decl, wild = {}, nil, nil
  local k = uri .. "}" .. name
  for _, way in ipairs(ways(m, state)) do
    for _, x in ipairs(way[1].names[k] or {}) do
      found[#found + 1] = { x[1], way[2] }
      decl = decl or x[2]
    end
    for _, place in ipairs(way[1].wilds) do
      if require("flatql.xsd").allows(place.wild, uri) then
        found[#found + 1] = { place, way[2] }
        wild = wild or place.wild
      end
    end
  end
  return go(m, state, found), decl, not decl and wild or nil
end

---Whether a content may end in a state.
---@param m table
---@param state any
---@return boolean
function M.final(m, state)
  if state == "start" then
    return m.nullable
  elseif state.seen then
    for _, place in ipairs(m.places) do
      if place.min > 0 and not state.seen[place] then
        return false
      end
    end
    return true
  end
  for _, at in ipairs(state) do
    if at[2] >= at[1].min and m.last[at[1]] then
      return true
    end
  end
  return false
end

---What may come next, for a message: a sorted list of names.
---@param m table
---@param state any
---@return string[]
function M.expected(m, state)
  local out, seen = {}, {}
  for _, way in ipairs(ways(m, state)) do
    for k in pairs(way[1].names) do
      local name = k:match("}(.*)$")
      if not seen[name] then
        seen[name] = true
        out[#out + 1] = name
      end
    end
  end
  table.sort(out)
  return out
end

-- Rules of a model ------------------------------------------------------------------------------

-- Whether two wildcards take a namespace both.
local function meet(a, b)
  local allows = require("flatql.xsd").allows
  local set, other = a.set and a.set or b.set, a.set and b or a
  if not set then
    return true
  end
  for uri in pairs(set) do
    if allows(other, uri) then
      return true
    end
  end
  return false
end

-- Unique Particle Attribution (3.8.6): an element is by one particle, whatever comes after it.
local function unique(m, list)
  local allows = require("flatql.xsd").allows
  local x = index(m, list)
  for k, places in pairs(x.names) do
    local uri, name = k:match("^(.*)}([^}]*)$")
    for _, p in ipairs(places) do
      if p[1].origin ~= places[1][1].origin then
        T.wrong('the content model does not tell by which of two particles "%s" is', name)
      end
    end
    for _, w in ipairs(x.wilds) do
      if allows(w.wild, uri) then
        T.wrong('the content model does not tell whether "%s" is by a wildcard', name)
      end
    end
  end
  for i, w in ipairs(x.wilds) do
    for j = 1, i - 1 do
      if w.origin ~= x.wilds[j].origin and meet(w.wild, x.wilds[j].wild) then
        T.wrong("the content model does not tell two wildcards apart")
      end
    end
  end
end

---A particle's automaton; an error when it breaks a rule of content models.
---@param p table
---@param S table the schema it is in
---@return table
function M.compile(p, S)
  local m = { S = S, places = {}, last = {} }
  local x
  if p.kind == "all" and p.max > 0 then
    m.all = true
    x = { first = {}, last = {}, nullable = M.empty(p) }
    for _, item in ipairs(p.items) do
      append(x.first, build(m, item).first)
    end
    m.places = x.first
  else
    x = build(m, p)
  end
  m.nullable = x.nullable
  for _, place in ipairs(x.last) do
    m.last[place] = true
  end
  m.start = index(m, x.first)
  unique(m, x.first)
  local types = {}
  for _, place in ipairs(m.places) do
    if not m.all then
      local list = {}
      append(list, place.follow)
      if place.min < place.max then
        list[#list + 1] = place
      end
      unique(m, list)
    end
    for _, decl in ipairs(place.decl and stand_ins(m, place.decl) or {}) do
      local k = key(decl)
      if types[k] and types[k] ~= decl.type then
        T.wrong('the elements "%s" of a content have two types', decl.name)
      end
      types[k] = decl.type
    end
  end
  return m
end

-- Whether an element declaration is as strict as the base's (3.9.6 "NameAndTypeOK").
local function as_strict(d, b)
  local xsd = require("flatql.xsd")
  if d == b then
    return true
  elseif d.nillable and not b.nillable or b.fixed and d.fixed ~= b.fixed then
    return false
  end
  return xsd.derives(d.type, b.type, { extension = true })
end

local function name_of(state)
  local out = {}
  if state == "start" then
    return state
  elseif state.seen then
    for place in pairs(state.seen) do
      out[#out + 1] = place.id
    end
  else
    for i, at in ipairs(state) do
      out[i] = at[1].id .. ":" .. at[2]
    end
  end
  table.sort(out)
  return table.concat(out, " ")
end

---Whether what a particle takes the base's takes too, with elements at least as strict: a valid
---restriction. (By the languages, as XML Schema 1.1 has it; 1.0's rules by the particles' form
---refuse some that are.)
---@param p table
---@param base table
---@param S table
---@return boolean
function M.restricts(p, base, S)
  local xsd = require("flatql.xsd")
  local a, b = M.compile(p, S), M.compile(base, S)
  local todo, seen = { { "start", "start" } }, {}
  local i = 1
  while todo[i] and i <= MAX_PAIRS do
    local s, t = todo[i][1], todo[i][2]
    if M.final(a, s) and not M.final(b, t) then
      return false
    end
    local function add(u, v)
      local k = name_of(u) .. "/" .. name_of(v)
      if not seen[k] then
        seen[k] = true
        todo[#todo + 1] = { u, v }
      end
    end
    for _, way in ipairs(ways(a, s)) do
      for k, places in pairs(way[1].names) do
        local uri, name = k:match("^(.*)}([^}]*)$")
        local v, decl = M.step(b, t, uri, name)
        if not v or decl and not as_strict(places[1][2], decl) then
          return false
        end
        local u = M.step(a, s, uri, name)
        add(u, v)
      end
      for _, place in ipairs(way[1].wilds) do
        local found = {}
        for _, other in ipairs(ways(b, t)) do
          for _, w in ipairs(other[1].wilds) do
            if xsd.within(place.wild, w.wild) then
              found[#found + 1] = { w, other[2] }
            end
          end
        end
        local v = go(b, t, found)
        if not v then
          return false
        end
        add(go(a, s, { { place, way[2] } }), v)
      end
    end
    i = i + 1
  end
  return true
end

return M
