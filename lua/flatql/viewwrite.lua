-- Automatically updatable views (PostgreSQL's rewriteHandler.c, the standard's updatable
-- views, E153): INSERT, UPDATE and DELETE of a view without an INSTEAD OF trigger for the
-- event are the same statement on the one table (or view) it reads, its column references
-- made the view's column expressions, its WHERE added. executor.lua runs the statement
-- this gives. Views of a join or a UNION ALL (T111) are viewjoin.lua's.
local E = require("flatql.error")
local planner = require("flatql.planner")

local M = {}

local lower = string.lower

-- A copy of a parsed tree (plain tables; values, which have a metatable, are shared).
-- map: nodes to replace, each a function giving the node to put in its place.
local function copy(node, map, memo)
  if type(node) ~= "table" or getmetatable(node) ~= nil then
    return node
  end
  local f = map and map[node]
  if f then
    return f()
  end
  memo = memo or {}
  if memo[node] then
    return memo[node]
  end
  local c = {}
  memo[node] = c
  for k, v in pairs(node) do
    c[k] = copy(v, map, memo)
  end
  return c
end

-- The column references of a probe query (a SELECT over item, a FROM term of it) that
-- name item's columns, as { [node] = cid }: planned with the resolution hooks ALTER
-- TABLE ... RENAME uses, so that a name a subquery's own table shadows is not one.
local function references(session, probe, item, param)
  local found = {}
  local saved, no_scan = session.renaming, session.no_scan
  session.renaming = {
    column = function(e, scope, cid)
      if rawequal(scope.from, item) then
        found[e] = cid
      end
    end,
    period = function(e, scope)
      if rawequal(scope.from, item) then
        found[e] = 0
      end
    end,
    table = function() end,
    star = function() end,
  }
  session.no_scan = true
  local ok, err = pcall(planner.select, session, probe, param or function()
    return require("flatql.types").NULL
  end, nil)
  session.renaming, session.no_scan = saved, no_scan
  if not ok then
    error(err, 0)
  end
  local out = {}
  for e, cid in pairs(found) do
    out[e.member_of or e] = cid
  end
  return out
end

-- Result columns over item with the fields of rows in the place of (e).*, t.a.* and a.*, as the
-- planner reads them (sqlrow.lua spread).
local function spread(session, cols, item, param)
  local out = {}
  for _, c in ipairs(cols) do
    if c.all or c.star and c.table then
      c.spread = nil
      references(session, {
        kind = "select",
        distinct = false,
        columns = { c },
        from = { item },
      }, item, param)
    end
    for _, f in ipairs(c.spread or {}) do
      out[#out + 1] = { expr = f.ast, alias = f.alias }
    end
    if not c.spread then
      out[#out + 1] = c
    end
  end
  return out
end

-- What stands for a node of references: the column's expression, or the field or the member of JSON
-- of it that the node names (t.a.x, a.x: planner.lua resolve_column).
local function instead(e, expr)
  if e.member == "json" then
    local json = require("flatql.parsejson")
    return json.accessor(expr, json.member(e.name))
  end
  return e.member and { kind = "field", expr = expr, name = e.name } or expr
end

-- An aggregate or a window function anywhere in a tree (not inside a subquery's own
-- query, whose aggregates are its own).
local function finds(node, realm, what, seen)
  if type(node) ~= "table" or getmetatable(node) ~= nil or seen[node] then
    return false
  end
  seen[node] = true
  if node.kind == "subquery" or node.kind == "exists" then
    return false
  end
  if node.kind == "call" then
    if node.over and what == "window" then
      return true
    end
    if what == "aggregate" and not node.over then
      local ok, kind = pcall(realm.find_function, realm, node.name, #(node.args or {}))
      if ok and kind == "aggregate" then
        return true
      end
    end
  end
  for k, v in pairs(node) do
    if k ~= "select" and finds(v, realm, what, seen) then
      return true
    end
  end
  return false
end

local NOT_SINGLE = "Views that do not select from a single table or view are not "
  .. "automatically updatable."

-- Why a view's query is not automatically updatable (rewriteHandler.c
-- view_query_is_auto_updatable's texts), or nil.
local function not_updatable(session, sel)
  if sel.ctes then
    return "Views containing WITH are not automatically updatable."
  elseif sel.values then
    return NOT_SINGLE
  elseif sel.distinct then
    return "Views containing DISTINCT are not automatically updatable."
  elseif sel.group_by then
    return "Views containing GROUP BY are not automatically updatable."
  elseif sel.having then
    return "Views containing HAVING are not automatically updatable."
  elseif sel.limit or sel.offset or sel.fetch then
    return "Views containing LIMIT or OFFSET are not automatically updatable."
  elseif not sel.from or #sel.from == 0 then
    return NOT_SINGLE
  end
  local item = sel.from[1]
  if #sel.from == 1 and item.system_time then
    return "Views containing FOR SYSTEM_TIME are not automatically updatable."
  elseif #sel.from == 1 and item.tablesample then -- rewriteHandler.c:2807
    return "Views containing TABLESAMPLE are not automatically updatable."
  elseif #sel.from == 1 and (item.select or item.inner or item.args or not item.name) then
    return NOT_SINGLE
  end
  local realm = session.realm
  for _, c in ipairs(sel.columns) do
    if finds(c.expr, realm, "aggregate", {}) then
      return "Views that return aggregate functions are not automatically updatable."
    elseif finds(c.expr, realm, "window", {}) then
      return "Views that return window functions are not automatically updatable."
    end
  end
  return nil
end

---What makes a view automatically updatable, or nil and why not: { item (its FROM
---term), base (the table's or view's definition), schema (its database's name), cols
---({ expr, base = the base column's name when it is one }, the view's columns in order),
---names (the view's column names), refs (the view query's references to the base), check
---(its WITH CHECK OPTION: "cascaded", "local") }; a join's or a UNION ALL's is viewjoin.lua's
---(info.items, info.branches).
---@param session table
---@param schema string the view's database
---@param vdef table the view's definition
---@param only boolean? a view of a type's own rows, not its subviews' (typedview.lua)
---@return table? info, string? why
function M.analyze(session, schema, vdef, only)
  local sel, _, check = planner.view_query(vdef, schema, session, only)
  if sel.compound and not (sel.ctes or sel.limit or sel.offset or sel.fetch) then
    return require("flatql.viewjoin").union(session, schema, vdef, sel, check)
  end
  local why = sel.compound and NOT_SINGLE or not_updatable(session, sel)
  if why then
    return nil, why
  elseif #sel.from > 1 then
    return require("flatql.viewjoin").analyze(session, schema, vdef, sel, check)
  end
  local item = sel.from[1]
  local dbs = session.dbs
  local ok, bschema, bdef = pcall(dbs.find, dbs, item.schema, item.name)
  if not ok then
    error(bschema, 0)
  end
  if bdef.matview then
    return nil, NOT_SINGLE
  end
  -- The rewritten statement's name for the base: one no table of the statement or of the
  -- view's subqueries takes (an identifier SQL does not write unquoted), so that what
  -- it qualifies is not captured by a table of the same name.
  local A = lower(vdef.name) .. ":view"
  local cols = {}
  local ref_alias = lower(item.alias or item.name)
  -- The base's columns (a view's as a query of it sees them), by number: a reference
  -- resolves to one. FROM t AS x (p, q) names them p, q there.
  local bcols = bdef.view and planner.view_def(session, bschema, bdef, item.one_table).columns
    or bdef.columns
  if item.columns and bdef.sysperiod then -- as its columns are named, without the hidden one
    local shown = {}
    for _, bc in ipairs(bcols) do
      shown[#shown + 1] = not bc.hidden and bc or nil
    end
    bcols = shown
  end
  for _, c in ipairs(spread(session, sel.columns, item)) do
    if c.star then
      if c.table and lower(c.table) ~= ref_alias then
        return nil, NOT_SINGLE
      end
      for i, bc in ipairs(bcols) do
        local shown = item.columns and item.columns[i] or bc.name
        cols[#cols + 1] = not bc.hidden
            and { expr = { kind = "column", table = item.alias or item.name, name = shown } }
          or nil
      end
    else
      cols[#cols + 1] = { expr = c.expr }
    end
  end
  local probe =
    { kind = "select", distinct = false, columns = {}, from = { item }, where = sel.where }
  for i, c in ipairs(cols) do
    probe.columns[i] = { expr = c.expr }
  end
  local refs = references(session, probe, item, nil)
  for _, c in ipairs(cols) do
    local e = c.expr
    if e.kind == "column" and refs[e] and not e.member then
      c.base = bcols[refs[e]].name
    end
  end
  local cdef = planner.view_def(session, schema, vdef, only)
  local typed = vdef.of_type and require("flatql.typedview").shape(vdef) or vdef.typed
  if typed then -- (its self-referencing column is not written)
    cols[1].base = nil
  end
  local by_name = {}
  for i, bc in ipairs(bcols) do
    by_name[lower(bc.name)] = i
  end
  local names = {}
  for i, col in ipairs(cdef.columns) do
    names[i] = col.name
  end
  return {
    sel = sel,
    item = item,
    base = bdef,
    schema = bschema,
    cols = cols,
    names = names,
    by_name = cdef.by_name,
    refs = refs,
    bcols = bcols,
    base_by_name = by_name,
    alias = A,
    check = check,
    typed = typed,
  }
end

-- A copy of a tree of the view's query, its references to the base qualified by the
-- rewritten statement's name for it (qual, else info.alias) and named by the base's own
-- column names.
local function view_side(info, node, qual)
  local map = {}
  for e in pairs(info.refs) do
    map[e] = function()
      local c = {}
      for k, v in pairs(e) do
        c[k] = v
      end
      c.table, c.schema, c.ttok, c.stok = qual or info.alias, nil, nil, nil
      if e.kind ~= "period_name" and info.refs[e] > 0 then -- (0: a period's name stays)
        c.name, c.quoted, c.tok = info.bcols[info.refs[e]].name, nil, nil
      end
      c.member = nil
      return instead(e, c)
    end
  end
  return copy(node, map)
end

local function conj(a, b)
  if not a then
    return b
  elseif not b then
    return a
  end
  return { kind = "binary", op = "AND", left = a, right = b }
end

---The statement s (an INSERT, UPDATE or DELETE of the view vdef) on the view's base, or
---raises: why the view is not updatable, or a column of it that is not.
---@param session table
---@param s table
---@param param function
---@param schema string
---@param vdef table
---@param info table? analyze's, when it is known
---@return table
function M.rewrite(session, s, param, schema, vdef, info)
  local k = s.kind
  info = info or M.analyze(session, schema, vdef, s.one_table or k == "insert")
  if not info then
    -- SQLite's text (PostgreSQL adds why as its detail).
    E.raise("ERROR", "cannot modify %s because it is a view", vdef.name)
  end
  local alone = s.one_table or k == "insert" or nil
  ---@cast info table
  for _, f in ipairs(s.from or {}) do
    if lower(f.alias or f.name or "") == info.alias then
      E.raise(
        "UNSUPPORTED",
        "a table of FROM named as the view %s is not supported in its %s",
        vdef.name,
        k:upper()
      )
    end
  end
  -- The statement's references to the view's columns: probed as a SELECT over the view
  -- (and its FROM), each made the view's column expression.
  -- RETURNING sees the view under its own name only (SQLite's rule), the rest under the
  -- statement's alias: two probes.
  local function probe_of(item)
    local p = { kind = "select", distinct = false, columns = {}, from = { item } }
    for _, f in ipairs(s.from or {}) do
      p.from[#p.from + 1] = f
    end
    return p
  end
  local vitem = { schema = s.schema, name = s.table, alias = s.alias, one_table = alone }
  local ritem = { schema = s.schema, name = s.table, one_table = alone }
  local probe, rprobe = probe_of(vitem), probe_of(ritem)
  local function look(e, p, accessor)
    if e and e.kind ~= "default" then
      p = p or probe
      e = e.kind == "select_column" and e.sub or e
      p.columns[#p.columns + 1] = { expr = e, accessor = accessor }
    end
  end
  -- RETURNING *: the view's columns, named as the view names them.
  local returning
  if s.returning then
    returning = {}
    for _, c in ipairs(spread(session, s.returning, ritem, param)) do
      if c.star then
        for i, n in ipairs(info.names) do
          local e = { kind = "column", table = s.table, name = n }
          returning[#returning + 1] = { expr = e, alias = info.names[i] }
        end
      else
        returning[#returning + 1] = c
      end
    end
    for _, c in ipairs(returning) do
      look(c.expr, rprobe, c.accessor)
    end
  end
  for _, a in ipairs(k == "update" and s.set or {}) do
    look(a.expr)
  end
  for _, o in ipairs(s.order_by or {}) do
    look(o.expr)
  end
  for _, c in ipairs(s.view_checks or {}) do
    look(c.expr)
  end
  if s.where then
    probe.where = s.where
  end
  if #probe.columns == 0 then
    probe.columns[1] = { expr = { kind = "literal", value = 1 } }
  end
  local mine = references(session, probe, vitem, param)
  if #rprobe.columns > 0 then
    for e, cid in pairs(references(session, rprobe, ritem, param)) do
      mine[e] = cid
    end
  end
  -- qual: RETURNING sees the table being written under its own name only (SQLite's
  -- rule), not under the alias the rewrite gives it.
  local function user_side(node, qual)
    local map = {}
    for e, cid in pairs(mine) do
      map[e] = function()
        local x = view_side(info, info.cols[cid].expr, qual)
        if info.typed then
          x = require("flatql.typedview").expression(info.typed, cid, schema, x)
        end
        return instead(e, x)
      end
    end
    return copy(node, map)
  end
  local n = {}
  for key, v in pairs(s) do
    n[key] = v
  end
  n.schema, n.table, n.alias = info.schema, info.base.name, info.alias
  n.ttok, n.stok, n.one_table = nil, nil, info.item.one_table
  local function base_column(name, verb)
    local cid = info.by_name[lower(name)]
    if not cid then
      E.raise(
        "ERROR",
        verb == "insert" and "table %s has no column named %s" or "no such column: %s",
        verb == "insert" and vdef.name or name,
        name
      )
    end
    local b = info.cols[cid].base
    if not b then
      -- rewriteHandler.c: view columns that are not columns of their base relation
      E.raise(
        "ERROR",
        'cannot %s column "%s" of view "%s"',
        verb == "insert" and "insert into" or verb,
        info.names[cid],
        vdef.name
      )
    end
    return b
  end
  if k == "insert" then
    local targets = s.columns or info.names
    if not s.default_values then
      n.columns = {}
      for i, name in ipairs(targets) do
        n.columns[i] = base_column(name, "insert")
      end
      n.column_toks = nil
    end
  else
    if k == "update" then
      n.set = {}
      for i, a in ipairs(s.set) do
        local e = a.expr
        n.set[i] = {
          column = base_column(a.column, "update"),
          expr = e.kind == "default" and e or user_side(e),
        }
      end
    end
    n.where = conj(view_side(info, info.sel.where), user_side(s.where))
    n.from = s.from and user_side(s.from)
    n.order_by = s.order_by and user_side(s.order_by)
  end
  n.delta = s.delta
  if returning then
    n.returning = user_side(returning, info.base.name)
  end
  -- WITH CHECK OPTION (PostgreSQL's rewriteTargetView): the conditions a row INSERT or
  -- UPDATE writes must meet, each a view's WHERE over the base. This view's, when it has
  -- the option or a view above it has CASCADED, first; then those of the views above.
  if k ~= "delete" then
    local checks = {}
    if info.sel.where and (info.check or s.check_cascaded) then
      checks[1] = { view = vdef, expr = view_side(info, info.sel.where) }
    end
    for _, c in ipairs(s.view_checks or {}) do
      checks[#checks + 1] = { view = c.view, expr = user_side(c.expr) }
    end
    n.view_checks = #checks > 0 and checks or nil
    n.check_cascaded = s.check_cascaded or info.check == "cascaded" or nil
  end
  return n
end

---What checks the rows a rewritten INSERT or UPDATE writes (s.view_checks): a function
---of a row of the table, raising when one of the views' conditions is not true (NULL
---fails, as in PostgreSQL's ExecWithCheckOptions).
---@param session table
---@param s table the rewritten statement
---@param def table its table's definition
---@param schema string
---@return fun(row: table)
function M.checker(session, s, def, schema)
  local T = require("flatql.types")
  local fns = {}
  def = s.shown or def -- (a subtable's row, as the supertable shows it)
  for i, c in ipairs(s.view_checks) do
    local cx = planner.context(session, { def = def, schema = schema, alias = s.alias }, function()
      return T.NULL
    end)
    fns[i] = { f = planner.compile(c.expr, cx).f, view = c.view }
  end
  local read = s.member and require("flatql.subtable").reader(s.member)
  return function(row)
    row = read and read(row) or row
    for _, c in ipairs(fns) do
      local v = c.f(row)
      if v == T.NULL or not T.truth(v) then
        local fmt = 'new row violates check option for view "%s"'
        require("flatql.constraint").fail({ def = c.view }, fmt, c.view.name)
      end
    end
  end
end

return M
