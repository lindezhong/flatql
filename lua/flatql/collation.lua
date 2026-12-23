-- Which collation compares texts (the standard's 9075-2 9.15, as PostgreSQL's parse_collate.c
-- applies it): one written with COLLATE, else the session's (SET COLLATION), in the statements
-- given directly, else a column's declared one, else a data type's own order, else CHAR(n)'s,
-- else BINARY. Two of the same rank that order differently are an error, whichever is on the
-- left (SQLite takes the left one's).
--
-- The operands are the planner's compiled expressions: coll the collation (nil: none), explicit
-- when COLLATE gave it.
local E = require("flatql.error")
local NULL = require("flatql.types").NULL

local M = {}

local function rank(x)
  local c = x.coll
  if x.explicit then
    return 5
  elseif c and c.session then
    return 4
  elseif not c then
    return 0
  elseif c.pad then
    return 1
  end
  return c.name:sub(1, 5) == "type:" and 2 or 3
end

-- The collation of a value made of columns of different ones (a UNION ALL's column): no
-- comparison can tell which to use, unless it has a COLLATE. text: what the two are.
local function undetermined(a, b)
  local function fail()
    E.raise("ERROR", "could not determine which collation to use for string comparison")
  end
  return { name = a.name, compare = fail, key = fail, conflict = { a.name, b.name } }
end

local function mismatch(kind, a, b)
  E.raise("ERROR", 'collation mismatch between %s collations "%s" and "%s"', kind, a, b)
end

-- What two operands have together: { coll, explicit }, one of them or a new one.
local function both(l, r)
  local a, b = rank(l), rank(r)
  if a ~= b then
    return a > b and l or r
  elseif a < 3 or l.coll == r.coll or l.coll.compare == r.coll.compare or l.coll.conflict then
    return l
  elseif r.coll.conflict then
    return r
  elseif a == 5 then
    mismatch("explicit", l.coll.name, r.coll.name)
  end
  return { coll = undetermined(l.coll, r.coll) }
end

---The collation of the operands of a function or the SELECTs of a compound: one no comparison
---can use (conflict) when they do not agree. strict: that is an error at once.
---@param list table[] compiled expressions
---@param strict? boolean
---@return table? collation
---@return boolean? explicit
function M.merge(list, strict)
  local x = list[1]
  for i = 2, #list do
    x = both(x, list[i])
  end
  local conflict = strict and x and x.coll and x.coll.conflict
  if conflict then
    mismatch("implicit", conflict[1], conflict[2])
  end
  return x and x.coll, x and x.explicit
end

---The collation two sides are compared with; nil: BINARY.
---@param l table a compiled expression
---@param r table
---@return table?
function M.of(l, r)
  local coll = both(l, r).coll
  if coll and coll.conflict then
    coll.compare()
  end
  return coll
end

-- The session's collation (F693; 9075-2 19.10) ------------------------------------------

-- A collation's name in a text: an identifier, or one in quotes.
local function read_name(text)
  local quoted = text:match('^"(.+)"$')
  if quoted then
    return not quoted:gsub('""', ""):find('"') and quoted:gsub('""', '"') or nil
  end
  return text:match("^[%a_\128-\255][%w_$\128-\255]*$")
end

---SET COLLATION text, SET NO COLLATION (nil).
---@param session table
---@param text string?
function M.set(session, text)
  local set
  if text then
    local name = read_name(text)
    local ok, d = pcall(session.realm.collation, session.realm, name or "")
    if not name or not ok or name:find("^type:") then
      E.raise("ERROR", "invalid collation name: %s", text)
    end
    set = { name = d.name, compare = d.compare, key = d.key, session = true }
    setmetatable(set, {}) -- (no node of a statement: mark)
  end
  session.collation = set
  session.dbs.gen = (session.dbs.gen or 0) + 1 -- prepared statements plan again
end

-- The statements that make an object: what is in them is not the session's.
local function keeps(s)
  local k = s.kind or ""
  return k:find("^create_") or k:find("^alter_")
end

---Give a statement given directly the session's collation: each of its nodes has it (session_coll),
---and planner.compile its operands; the views, CHECKs, triggers and routines it meets have other
---nodes. A statement given again after another SET COLLATION is marked again.
---@param session table
---@param s table
function M.mark(session, s)
  local set = session.collation
  if s.session_coll == set then
    return
  end
  local seen = {}
  local function walk(node)
    if seen[node] then
      return
    end
    seen[node] = true
    node.session_coll = nil
    for _, v in pairs(node) do
      if type(v) == "table" and getmetatable(v) == nil and not (v.kind and keeps(v)) then
        walk(v)
      end
    end
    node.session_coll = set
  end
  if not keeps(s) then
    walk(s)
  else
    if s.kind == "create_table" and s.as_select then
      walk(s.as_select)
    end
    s.session_coll = set
  end
end

---COLLATION FOR (x) (6.4): the name of an expression's collation, as an identifier; NULL when its
---parts do not agree on one.
---@param x table a compiled expression
---@return any
function M.name(x)
  local c = x.coll
  if c and c.session then
    c = x.own_coll
  end
  if c and c.conflict then
    return NULL
  end
  local name = not c and "binary" or c.pad and "rtrim" or c.name
  return name:find("^[%l_][%l%d_$]*$") and name or '"' .. name:gsub('"', '""') .. '"'
end

return M
