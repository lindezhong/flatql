-- What calls a routine (9075-2 11.62 SR 4, PostgreSQL's pg_depend): the views, triggers,
-- routines, assertions, tables' CHECKs, DEFAULTs, generated columns and indexes, and domains
-- whose text names it. DROP FUNCTION and DROP PROCEDURE refuse to break them (RESTRICT), or
-- drop them too (CASCADE).
local E = require("flatql.error")
local T = require("flatql.types")

local NULL = T.NULL
local lower = string.lower
local M = {}

-- Whether a parsed text calls the routine of a row (of flatql.routines); home: the database
-- the names in it are of, nil for a temporary object's.
local function names(session, tree, home, row)
  local find = require("flatql.routine").find
  local seen = {}
  local function walk(node)
    if seen[node] then
      return false
    end
    seen[node] = true
    local name = node.kind == "call" and node.name
      or node.kind == "allocate_cursor" and node.procedure
    if type(name) == "string" and not node.std then
      local r = find(session, name, node.home or home, node.schema)
      if r and r.row == row then
        return true
      end
    end
    for _, f in ipairs(type(node.from) == "table" and node.from or {}) do
      local r = f.args and f.name and find(session, f.name, f.home or home, f.schema)
      if r and r.row == row then
        return true
      end
    end
    for _, v in pairs(node) do
      if type(v) == "table" and getmetatable(v) == nil and walk(v) then
        return true
      end
    end
    return false
  end
  return walk(tree)
end

-- Every text of a unit that may call one, in the order CASCADE drops them: { text, whole (a
-- statement's, else an expression's), schema, row, label, drop (how) }.
local function texts(d)
  local out = {}
  local cat = d.catalog
  local rows = cat.rows
  local function add(text, row, label, drop, whole)
    if text ~= nil and text ~= NULL then
      out[#out + 1] = {
        text = tostring(text),
        row = row,
        schema = row[1],
        label = label,
        drop = drop,
        whole = whole,
      }
    end
  end
  for _, row in ipairs(rows.tables) do
    local kind = row[3]
    if kind == "view" or kind == "matview" then
      local what = kind == "view" and "view " or "materialized view "
      local drop = { kind = "drop_" .. kind, name = row[2], names = { { name = row[2] } } }
      add(row[6], row, what .. row[2], drop, true)
    elseif kind == "trigger" then
      add(row[6], row, "trigger " .. row[2], { kind = "drop_trigger", name = row[2] }, true)
    end
  end
  for _, row in ipairs(rows.routines) do
    local drop = { kind = "drop_routine", routine = row[3], names = { { name = row[2] } } }
    add(row[9], row, row[3] .. " " .. row[2] .. "()", drop, true)
  end
  for _, row in ipairs(rows.assertions) do
    add(row[3], row, "assertion " .. row[2], { rows = "assertions" })
  end
  local seen = {}
  local function index(row, name, text)
    if text ~= nil and text ~= NULL and not seen[row[1] .. "\0" .. lower(name)] then
      add(text, row, "index " .. name, { kind = "drop_index", name = name })
      return out[#out]
    end
  end
  for _, row in ipairs(rows.indexes) do
    index(row, row[4], row[9])
  end
  for _, row in ipairs(rows.index_columns) do
    index(row, row[3], row[9])
  end
  local catalog = require("flatql.catalog")
  for _, row in ipairs(rows.constraints) do
    local def = row[4] == "c" and cat:def(row[1], row[2])
    for _, c in ipairs(def and catalog.constraints_of(def) or {}) do
      if def and c.check and c.check.row == row then
        add(
          row[5],
          row,
          ("constraint %s on table %s"):format(c.name, def.name),
          { kind = "alter_table", action = "drop_constraint", table = def.name, name = c.name }
        )
      end
    end
  end
  for _, row in ipairs(rows.columns) do
    local of = (" %s of table %s"):format(row[4], row[2])
    local alter = { kind = "alter_table", table = row[2], column = row[4] }
    alter.action = "drop_default"
    add(row[7], row, "default value for column" .. of, alter)
    alter = { kind = "alter_table", action = "drop_column", table = row[2], column = row[4] }
    add(row[13], row, "column" .. of, alter)
  end
  for _, row in ipairs(rows.domain_constraints) do
    add(row[5], row, "constraint " .. tostring(row[3]), { rows = "domain_constraints" })
  end
  for _, row in ipairs(rows.domains) do
    local alter = { kind = "alter_domain", action = "drop_default", name = row[2] }
    add(row[5], row, "default value for type " .. row[2], alter)
  end
  return out
end

---What calls a routine, but for those being dropped (session.dropping, a set of rows): each
---{ unit, schema (the session's name), row, label, drop } for M.drop.
---@param session table
---@param row table its row of flatql.routines
---@return table[]
function M.of(session, row)
  local parse = require("flatql.parser").parse
  local dbs = session.dbs
  local out, units = {}, { dbs }
  for _, a in ipairs(dbs.attached) do
    units[#units + 1] = a.dbs ~= dbs and a.dbs.catalog and a.dbs or nil
  end
  local word = lower(tostring(row[2]))
  for _, d in ipairs(units) do
    for _, x in ipairs(texts(d)) do
      if not (session.dropping or {})[x.row] and lower(x.text):find(word, 1, true) then
        local ok, s = pcall(parse, x.whole and x.text or "SELECT " .. x.text)
        local schema = dbs:name_of(d, x.schema)
        if ok and names(session, s[1], schema ~= "temp" and schema or nil, row) then
          x.unit, x.schema = d, schema
          out[#out + 1] = x
        end
      end
    end
  end
  return out
end

---Drop them (CASCADE), each as its own statement would, by run(statement): what depends on
---one goes with it, so that they are looked for again after each.
---@param session table
---@param first fun(): table? the next of M.of's
---@param run fun(s: table)
function M.drop(session, first, run)
  local last
  while true do
    local x = first()
    if not x then
      return
    end
    assert(x.row ~= last, x.label) -- (each is gone after its drop)
    last = x.row
    local s = x.drop
    if s.rows then
      session.journal:push(x.unit.catalog:edit({ s.rows }, function(_, r)
        if r == x.row then
          return false
        end
        return nil
      end))
    else
      s.schema, s.cascade = x.schema, true
      if s.names then
        s.names[1].schema = x.schema
      end
      run(s)
    end
  end
end

---DROP DATABASE and DROP SCHEMA: what other databases' objects call of its routines.
---Refused, or with cascade dropped.
---@param session table
---@param schema string
---@param cascade boolean?
---@param run fun(s: table)?
function M.drop_schema(session, schema, cascade, run)
  local d, sc = session.dbs:unit_of(schema)
  if not d.catalog then
    return
  end
  local outer = session.dropping
  session.dropping = setmetatable({}, { __index = outer })
  -- The first object of another database that calls one of its routines.
  local function first()
    for _, row in ipairs(d.catalog.rows.routines) do
      if row[1] == sc then
        for _, x in ipairs(M.of(session, row)) do
          if x.schema ~= schema then
            return x
          end
        end
      end
    end
    return nil
  end
  local ok, err = pcall(function()
    local x = first()
    if x and cascade and run then
      M.drop(session, first, run)
    elseif x then
      E.raise("ERROR", "cannot drop schema %s because other objects depend on it", schema)
    end
  end)
  session.dropping = outer
  if not ok then
    error(err, 0)
  end
end

return M
