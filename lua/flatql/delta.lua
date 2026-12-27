-- FINAL | NEW | OLD TABLE (INSERT | UPDATE | DELETE | MERGE ...) in FROM: a data change delta
-- table (9075-2 7.6; the standard's T495). The change is run once, before the query that
-- reads it is planned: by the executor, as the statement itself with a RETURNING of the
-- table's columns (s.delta says which rows: the new or the old ones). Its rows then stand in
-- FROM as a table given (planner.lua's f.given), so the query sees the tables as changed.
--
-- It stands alone in its FROM (7.6 SR 1 b, 7.7 SR 1), of the statement's query, of a
-- subquery alone in that FROM, or of a query of its WITH clause. Everywhere else the planner
-- finds it not run, and refuses it.
local M = {}

local E = require("flatql.error")
local planner = require("flatql.planner")
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")

local function copy(t)
  local out = {}
  for k, v in pairs(t) do
    out[k] = v
  end
  return out
end

-- A WITH clause with elements of its own, for their results (planner.compute_ctes).
local function own_ctes(ctes)
  ctes = copy(ctes)
  local list = {}
  for i, c in ipairs(ctes.list) do
    list[i] = copy(c)
  end
  ctes.list = list
  return ctes
end

-- A query with its delta table replaced by what given(item, withs) makes of it, or nil when
-- it has none: withs are the WITH clauses around it.
local function replaced(q, withs, given)
  if q.kind ~= "select" then
    return nil
  end
  local ctes = q.ctes and own_ctes(q.ctes)
  if ctes then
    for i, c in ipairs(ctes.recursive and {} or ctes.list) do
      local before = { list = { unpack(ctes.list, 1, i - 1) } }
      local around = copy(withs)
      around[#around + 1] = before
      local sel = replaced(c.select, around, given)
      if sel then
        c.select = sel
        q = copy(q)
        q.ctes = ctes
        return q
      end
    end
    withs = copy(withs)
    withs[#withs + 1] = ctes
  end
  local f = not q.compound and q.from and #q.from == 1 and q.from[1]
  local item
  if f and f.delta then
    item = given(f, withs)
  elseif f and f.select and not f.lateral then
    local sel = replaced(f.select, withs, given)
    if sel then
      item = copy(f)
      item.select = sel
    end
  end
  if not item then
    return nil
  end
  q = copy(q)
  q.ctes = ctes
  q.from = { item }
  return q
end

---A statement with the tables its data change delta tables write in their places, to plan it
---without a change run: its names are those of the tables. plan(change) plans each change, the
---WITH clauses around it in force.
---@param session table
---@param s table a SELECT, or an INSERT
---@param plan fun(change: table)
---@return table s itself without one
function M.described(session, s, plan)
  local function within_all(withs, change, k)
    if withs[k] then
      return planner.with_ctes(session, withs[k], nil, within_all, withs, change, k + 1)
    end
    return plan(change)
  end
  local function given(f, withs)
    local d = f.delta
    within_all(withs, d, 1)
    return { schema = d.schema, name = d.table, alias = f.alias or d.table, columns = f.columns }
  end
  local ctes = s.kind == "insert" and s.ctes or nil
  while true do
    local sel = replaced(s.kind == "insert" and s.select or s, { ctes }, given)
    if not sel then
      return s
    elseif s.kind == "insert" then
      s = copy(s)
      s.select = sel
    else
      s = sel
    end
  end
end

-- run() with WITH clauses in force, the outer ones first, their queries computed: those
-- written before a change see the tables as they were (7.13 GR 1 a).
local function within(session, withs, param, run, k)
  k = k or 1
  if not withs[k] then
    return run()
  end
  planner.compute_ctes(session, withs[k], param)
  return planner.with_ctes(session, withs[k], nil, within, session, withs, param, run, k + 1)
end

---A SELECT, or an INSERT's one, with its delta table: the statement with the change's rows
---in its place, and how many rows it changed; nil when it has none.
---@param session table
---@param s table
---@param param function
---@param run fun(change: table): table runs the change, a statement: { changes, rows }
---@return table?
---@return integer? changes
function M.prepare(session, s, param, run)
  local changes
  local function given(f, withs)
    if session.in_ptf then
      require("flatql.sqlptf").reads_only(f.delta.kind)
    end
    local change = copy(f.delta)
    change.returning = { { star = true } }
    local schema, def = session.dbs:find(change.schema, change.table)
    if def.view then
      def = planner.view_def(session, schema, def)
    end
    -- What the query computes once for a statement, it computes after the change.
    local runs, final = session.runs, session.final
    session.runs, session.final = {}, nil
    local ok, res = pcall(within, session, withs, param, function()
      return run(change)
    end)
    for _, st in ipairs(session.final or {}) do
      st.final = nil
    end
    session.runs, session.final = runs, final
    if not ok then
      if E.is(res) and res.resolve == "fail" then
        res.resolve = nil -- OR FAIL keeps rows of a statement: this is a part of one
      end
      error(res, 0)
    end
    changes = res.changes
    local own = { name = def.name, columns = def.columns, by_name = def.by_name }
    return {
      alias = f.alias,
      columns = f.columns,
      join = f.join,
      given = {
        schema = schema,
        def = own,
        store = { def = own, rows = res.rows or {}, idx = {} },
        joined = true,
      },
    }
  end
  if s.kind == "insert" then
    local ctes = s.ctes and own_ctes(s.ctes)
    local sel = s.select and replaced(s.select, { ctes }, given)
    if not sel then
      return nil
    end
    s = copy(s)
    s.select, s.ctes = sel, ctes
    return s, changes
  end
  return replaced(s, {}, given), changes
end

---Whether a table a FINAL TABLE's change writes is written by a trigger or a foreign key's
---action of that change (15.17 GR 15): 27000.
---@param session table
---@param st table a store about to be written
function M.check(session, st)
  if (session.trig_depth or 0) > st.final then
    E.raise(
      "ERROR",
      "FINAL TABLE of %s: a trigger or a foreign key's action changed the table again",
      st.def.name
    )
  end
end

return M
