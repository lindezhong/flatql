-- Conditions over more than the row being written (the standard's F671): the CHECKs, of tables
-- and of domains, that hold a subquery. The standard's CHECK (c) of a table t means (SELECT
-- EVERY(c) FROM t), checked at a statement's end (9075-2 11.9, 4.18.2), so one that reads
-- another table can stop holding when that table is written. A CHECK without a subquery needs
-- its row alone and is checked as the row is written (planner.checks).
--
-- Dbs:touch notes the stores a statement writes (Dbs.written, per unit), planner.checks the
-- rows of the tables with such CHECKs (session.checked). M.check, at the statement's end, finds
-- the conditions that read a written table and computes them: over the rows written when no
-- table their subqueries read was, else over all the table's.
local M = {}

local constraint = require("flatql.constraint")
local planner = require("flatql.planner")
local T = require("flatql.types")

local NULL = T.NULL
local lower = string.lower

-- The session's units.
local function units(session)
  local out = { session.dbs }
  for _, a in ipairs(session.dbs.attached) do
    if a.dbs ~= session.dbs and a.dbs.catalog then
      out[#out + 1] = a.dbs
    end
  end
  return out
end

---The tables a tree reads, those its views and SQL functions read too: { [unit] = { [key] =
---true } }, key a store's (Dbs.stores). A name that is no table's, a CTE's for one, may be
---among them: it costs a check too many.
---@param session table
---@param schema string the database of the names without one (temp: temp's, then the current)
---@param tree table a parsed expression or query
---@return table
function M.reads(session, schema, tree)
  local dbs = session.dbs
  local out, seen = {}, {}
  local walk
  local function reads(sc, name)
    if type(name) ~= "string" then
      return
    end
    local at = sc and { sc } or schema == "temp" and { "temp", dbs.current } or { schema }
    for _, s in ipairs(at) do
      local ok, d, inner = pcall(dbs.unit_of, dbs, dbs:database(s) or s)
      if ok and d.catalog then
        local key = inner .. "\0" .. lower(name)
        out[d] = out[d] or {}
        if not out[d][key] then
          out[d][key] = true
          local def = d.catalog:def(inner, name)
          if def and def.view then
            walk((planner.view_query(def, s)))
          end
        end
      end
    end
  end
  function walk(node)
    if seen[node] then
      return
    end
    seen[node] = true
    for _, f in ipairs(type(node.from) == "table" and node.from or {}) do
      if not f.select then
        reads(f.schema, f.name)
      end
    end
    if node.kind == "inlist" and node.table then
      reads(node.table.schema, node.table.name)
    elseif node.kind == "call" and type(node.name) == "string" then
      local routine = require("flatql.routine")
      local r = routine.find(session, node.name, node.home)
      if r then
        walk(routine.definition(r.row, r.schema).body)
      end
    end
    for _, v in pairs(node) do
      if type(v) == "table" and getmetatable(v) == nil then
        walk(v)
      end
    end
  end
  walk(tree)
  return out
end

-- Whether a CHECK's text has a subquery (planner.parse_check), kept by text.
local function has_subquery(d, sql)
  local known = d.check_kinds or {}
  d.check_kinds = known
  if known[sql] == nil then
    local ok, _, sub = pcall(planner.parse_check, sql)
    known[sql] = ok and sub or false
  end
  return known[sql]
end

---The CHECKs with a subquery of a database's tables that are enforced: rows of
---flatql.constraints.
---@param d table a unit
---@param sc string? its database's name there (nil: any)
---@param t string? "domain_constraints": its domains' instead (their columns 4 and 5 are the
---same)
---@return table[]
function M.check_rows(d, sc, t)
  local out = {}
  for _, row in ipairs(d.catalog.rows[t or "constraints"]) do
    if row[4] == "c" and (not sc or row[1] == sc) and has_subquery(d, tostring(row[5])) then
      out[#out + 1] = row
    end
  end
  return out
end

-- The conditions of the session's databases, for their catalogs' generation: each { d, row,
-- plans, reads }, a table's with { schema (the session's name), table, key }, else domain.
local function conditions(session)
  local gen = session.dbs:generation()
  local cache = session.conditions
  if cache and cache.gen == gen then
    return cache
  end
  cache = { gen = gen }
  session.conditions = cache
  for _, d in ipairs(units(session)) do
    for _, row in ipairs(M.check_rows(d, nil, "domain_constraints")) do
      if row[6] ~= false then -- (NOT VALID: its rows are not said to pass it)
        local tree, schema = planner.parse_check(tostring(row[5])), session.dbs:name_of(d, row[1])
        if schema ~= "temp" then
          planner.fix_schema(tree, schema)
        end
        local reads = M.reads(session, schema, tree)
        cache[#cache + 1] = { d = d, domain = true, row = row, plans = {}, reads = reads }
      end
    end
    for _, row in ipairs(M.check_rows(d)) do
      if row[14] ~= false then
        local schema = session.dbs:name_of(d, row[1])
        local tree = planner.parse_check(tostring(row[5]), schema)
        cache[#cache + 1] = {
          d = d,
          schema = schema,
          table = row[2],
          key = row[1] .. "\0" .. lower(row[2]),
          row = row,
          plans = {},
          reads = M.reads(session, schema, tree),
        }
      end
    end
  end
  return cache
end

---Run fn() as a statement of its own: subqueries computed anew (planner rows_of; run: in
---that run), out of the WITH, the trigger and the routine around it.
---@param session table
---@param fn fun()
---@param run any
local function apart(session, fn, run)
  local runs, ctes = session.runs, session.ctes
  local trig, body = session.trigger, session.routine_body
  session.runs = run or {}
  session.ctes, session.trigger, session.routine_body = nil, nil, nil
  local ok, err = pcall(fn)
  session.runs, session.ctes, session.trigger, session.routine_body = runs, ctes, trig, body
  if not ok then
    error(err, 0)
  end
end

M.apart = apart

-- The first row of a table a CHECK is false for, and the CHECK (of def.checks); only: { n,
-- [row] = true }, the rows to look at; plans: where the CHECKs compiled are kept.
local function failing(session, schema, name, only, match, plans)
  local _, def, st = session.dbs:find(schema, name)
  local found, item
  if def.foreign or not st or not st.rows then
    return def
  end
  apart(session, function()
    for _, c in ipairs(def.checks or {}) do
      if not found and c.enforced and match(c) then
        local f = plans[c] or planner.subquery_check(session, def, schema, c)
        plans[c] = f
        local left = only and only.n or 0
        -- from the end, where an INSERT puts its rows
        for i = #st.rows, 1, -1 do
          local row = st.rows[i]
          if not only or only[row] then
            local v = f(row)
            if v ~= NULL and T.truth(v) == false then
              found, item = row, c
              break
            end
            left = left - 1
            if left == 0 then
              break
            end
          end
        end
      end
    end
  end)
  return def, found, item
end

---Whether a table's CHECKs with a subquery hold for all its rows (PRAGMA integrity_check).
---@param session table
---@param schema string
---@param def table
---@return boolean
function M.holds(session, schema, def)
  local _, row = failing(session, schema, def.name, nil, function(c)
    return has_subquery(session.dbs, c.sql)
  end, {})
  return row == nil
end

---What a statement before left is forgotten.
---@param session table
function M.reset(session)
  session.checked = nil
  session.dbs.written = nil
  for _, a in ipairs(session.dbs.attached) do
    a.dbs.written = nil
  end
end

-- Whether a table a condition reads is among the stores written.
local function reads_any(reads, written)
  for d, keys in pairs(reads) do
    for key in pairs(d.written and keys or {}) do
      local st = d.stores[key]
      if st and written[st] then
        return true
      end
    end
  end
  return false
end

---At a statement's end: the conditions that read a table it wrote hold, or it fails.
---@param session table
function M.check(session)
  local written = session.dbs.written
  for _, a in ipairs(session.dbs.attached) do
    for st in pairs(a.dbs.written or {}) do
      written = written or {}
      written[st] = true
    end
  end
  if not written then
    return
  end
  local checked = session.checked or {}
  for _, c in ipairs(conditions(session)) do
    local own = c.key and c.d.stores[c.key]
    local only
    local due = reads_any(c.reads, written)
    if due and c.domain then
      due = false
      apart(session, function()
        require("flatql.domain").recheck(session, c.d, c.row, c.plans)
      end)
    elseif not due and own and written[own] then
      only = checked[lower(c.table)]
      due = only ~= nil
    end
    if due then
      local def, row, item = failing(session, c.schema, c.table, only, function(k)
        return k.row == c.row
      end, c.plans)
      if row and item then
        constraint.fail(
          { def = def, item = item },
          "CHECK constraint failed: %s",
          item.name or item.sql
        )
      end
    end
  end
end

return M
