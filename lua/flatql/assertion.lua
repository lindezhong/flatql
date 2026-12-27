-- Conditions over more than the row being written: assertions (the standard's F521), whose
-- condition is the database's, and the CHECKs, of tables and of domains, that hold a subquery
-- (F671). The standard's CHECK (c) of a table t means (SELECT
-- EVERY(c) FROM t), checked at a statement's end (9075-2 11.9, 4.18.2), so one that reads
-- another table can stop holding when that table is written. A CHECK without a subquery needs
-- its row alone and is checked as the row is written (planner.checks).
--
-- Dbs:touch notes the stores a statement writes (Dbs.written, per unit), planner.checks the
-- rows of the tables with such CHECKs (session.checked). M.check, at the statement's end, finds
-- the conditions that read a written table and computes them: over the rows written when no
-- table their subqueries read was, else over all the table's. A deferred assertion waits
-- (session.assertions_due) for SET CONSTRAINTS ... IMMEDIATE or COMMIT (M.due).
local M = {}

local E = require("flatql.error")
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
  local out, seen, refs = {}, {}, false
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
            for _, v in ipairs(def.of_type and require("flatql.typedview").below(def) or {}) do
              reads(s, v.name) -- (its subviews' rows too)
            end
            walk((planner.view_query(def, s, session, true)))
          elseif def and def.of_type then -- (its subtables' rows too)
            for _, r in ipairs(require("flatql.subtable").proper(d.catalog, inner, def.name)) do
              out[d][inner .. "\0" .. lower(r[2])] = true
            end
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
    if require("flatql.reference").reads(node) and not refs then
      refs = true -- (which of the tables: known when planned)
      for _, d in ipairs(units(session)) do
        require("flatql.reference").each_table(d, function(inner, name)
          reads(dbs:name_of(d, inner), name)
        end)
      end
    end
    if node.kind == "inlist" and node.table then
      reads(node.table.schema, node.table.name)
    end
    for _, r in ipairs(require("flatql.method").called(session, node)) do
      walk(require("flatql.routine").definition(r.row, r.schema).body)
    end
    if node.kind == "call" and type(node.name) == "string" then
      local routine = require("flatql.routine")
      local home = node.home or schema ~= "temp" and schema or nil
      for _, c in ipairs((routine.fitting(session, node, home, "function"))) do
        walk(routine.definition(c.r.row, c.r.schema).body)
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

-- An assertion's text parsed.
local function parsed(sql)
  return require("flatql.parser").parse("SELECT " .. tostring(sql))[1].columns[1].expr
end

-- The conditions of the session's databases, for their catalogs' generation: each { d, row,
-- plans, reads }, a table's with { schema (the session's name), table, key }, a domain's with
-- domain, an assertion's with { assertion = its name, schema }.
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
  for _, d in ipairs(units(session)) do
    for _, row in ipairs(d.catalog.rows.assertions) do
      local schema = session.dbs:name_of(d, row[1])
      local tree = parsed(row[3])
      planner.fix_schema(tree, schema)
      cache[#cache + 1] = {
        d = d,
        assertion = tostring(row[2]),
        schema = schema,
        row = row,
        plans = {},
        reads = M.reads(session, schema, tree),
      }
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
-- [row] = true }, the rows to look at; plans: where the CHECKs compiled are kept. (Of a table with
-- subtables their rows too, all of them.)
local function failing(session, schema, name, only, match, plans)
  local _, def, st = session.dbs:find(schema, name)
  local found, item
  if def.foreign or not st or not st.rows then
    return def
  end
  local fam = require("flatql.subtable").family(session, schema, def, st)
  if fam then
    st, only = fam.store, nil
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

-- Whether an assertion holds: its condition is true or unknown.
local function true_now(session, c)
  local v
  apart(session, function()
    local f = c.plans[1] or planner.assertion(session, c.schema, parsed(c.row[3]))
    c.plans[1] = f
    v = f()
  end)
  return v == NULL or T.truth(v) ~= false
end

local function hold(session, c)
  if not true_now(session, c) then
    constraint.fail(
      { name = c.assertion, schema = c.schema },
      'assertion "%s" violated',
      c.assertion
    )
  end
end

-- Whether an assertion waits for COMMIT now (SET CONSTRAINTS, else as it was made).
local function deferred(session, c)
  local initial = c.row[4]
  if type(initial) ~= "boolean" then
    return false
  end
  local mode =
    require("flatql.fkey").mode(session, c.assertion, initial and "deferred" or "immediate")
  return mode == "deferred"
end

-- An assertion's key in session.assertions_due.
local function due_key(c)
  return c.schema .. "\0" .. lower(c.assertion)
end

---The deferred assertions of the transaction whose tables were written hold: all of them (at
---COMMIT), or those SET CONSTRAINTS made immediate. They stay noted: a ROLLBACK TO may undo
---what mended them.
---@param session table
---@param all boolean
function M.due(session, all)
  local due = session.assertions_due
  if not due then
    return
  end
  for _, c in ipairs(conditions(session)) do
    if c.assertion and due[due_key(c)] and (all or not deferred(session, c)) then
      hold(session, c)
    end
  end
end

---The assertions of a database that do not hold: their names (PRAGMA integrity_check).
---@param session table
---@param schema string the session's name of it
---@return string[]
function M.violated(session, schema)
  local out = {}
  for _, c in ipairs(conditions(session)) do
    if c.assertion and c.schema == schema and not true_now(session, c) then
      out[#out + 1] = c.assertion
    end
  end
  return out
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

-- Whether the table of a CHECK, or a subtable of it, is among the stores written.
local function own_written(c, written)
  local st = c.d.stores[c.key]
  if st and written[st] then
    return true
  end
  local sc = c.row[1]
  for _, r in ipairs(require("flatql.subtable").proper(c.d.catalog, sc, c.table)) do
    st = c.d.stores[sc .. "\0" .. lower(r[2])]
    if st and written[st] then
      return true
    end
  end
  return false
end

---At a statement's end: the conditions that read a table it wrote hold, or it fails.
---@param session table
---@param all boolean? outside a transaction: the deferred assertions too
function M.check(session, all)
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
    local own = c.key and own_written(c, written)
    local only
    local due = reads_any(c.reads, written)
    if due and c.assertion then
      due = false
      if all or not deferred(session, c) then
        hold(session, c)
      else
        session.assertions_due = session.assertions_due or {}
        session.assertions_due[due_key(c)] = true
      end
    elseif due and c.domain then
      due = false
      apart(session, function()
        require("flatql.domain").recheck(session, c.d, c.row, c.plans)
      end)
    elseif not due and own then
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

-- CREATE and DROP ASSERTION -------------------------------------------------------------

-- The unit of a database that may be written, and its name there.
local function writable(session, schema)
  if session.dbs.readonly or session.dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  return session.dbs:unit_of(schema)
end

---The row of flatql.assertions of a name in a database, or nil.
---@param session table
---@param schema string the session's name of the database
---@param name string
---@return table?
function M.find(session, schema, name)
  local d, sc = session.dbs:unit_of(schema)
  for _, row in ipairs(d.catalog and d.catalog.rows.assertions or {}) do
    if row[1] == sc and lower(tostring(row[2])) == lower(name) then
      return row
    end
  end
  return nil
end

-- Whether a constraint of the database has the name (9075-2 11.47 SR 2), those without one of
-- their own the name INFORMATION_SCHEMA gives them.
local function taken(d, sc, name)
  local ln = lower(name)
  for _, t in ipairs({ "constraints", "domain_constraints" }) do
    for _, row in ipairs(d.catalog.rows[t]) do
      if row[1] == sc and type(row[3]) == "string" and lower(row[3]) == ln then
        return true
      end
    end
  end
  for _, tname in ipairs(d.catalog:tables(sc)) do
    local def = d.catalog:def(sc, tname)
    if def and not def.view and require("flatql.catalog").made_constraint(def, name) then
      return true
    end
  end
  return false
end

---CREATE ASSERTION [db.]name CHECK (condition) [characteristics]: it must hold now, deferred
---or not.
---@param session table
---@param s table
---@return integer
function M.create(session, s)
  local dbs = session.dbs
  local schema = s.schema and dbs:need_database(s.schema) or dbs.current
  if schema == "temp" or dbs:is_system(schema) then
    E.raise("ERROR", "cannot create an assertion in database %s", schema)
  end
  local d, sc = writable(session, schema)
  if not d.catalog then
    E.raise("ERROR", "cannot create an assertion in database %s", schema)
  elseif M.find(session, schema, s.name) or taken(d, sc, s.name) then
    E.raise("ERROR", 'constraint "%s" already exists', s.name)
  end
  local deferred_at = NULL ---@type any
  if s.deferrable then
    deferred_at = s.deferred or false
  end
  local row = { sc, s.name, s.check, deferred_at }
  hold(session, { assertion = s.name, schema = schema, row = row, plans = {} })
  session.journal:push(d.catalog:insert_rows({ { "assertions", row } }))
  return 0
end

---DROP ASSERTION [db.]name [CASCADE | RESTRICT]: nothing depends on one.
---@param session table
---@param s table
---@return integer
function M.drop(session, s)
  local dbs = session.dbs
  local schema = s.schema and dbs:need_database(s.schema) or dbs.current
  local row = M.find(session, schema, s.name)
  if not row then
    E.raise("ERROR", 'assertion "%s" does not exist', s.name)
  end
  local d = writable(session, schema)
  session.journal:push(d.catalog:edit({ "assertions" }, function(_, r)
    if r == row then
      return false
    end
    return nil
  end))
  return 0
end

return M
