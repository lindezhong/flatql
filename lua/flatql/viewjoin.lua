-- Updatable joins and unions (the standard's T111; 9075-2 7.12, 7.13, 15.8, 15.11, 15.14):
-- which tables of a view's join, and which columns, a write of the view goes to, and that
-- write. viewwrite.lua, which has the views of one table, calls it; PostgreSQL and SQLite
-- have none (an INSTEAD OF trigger there).
--
-- A view of a join is one-to-one with a table of it when the view shows a key of the table
-- (columns NOT NULL and UNIQUE) and a row of the table is in one row of the view at most:
-- its row determines those of the other tables, by their keys and the equalities of WHERE,
-- ON and USING (9075-2 4.19's functional dependencies). An UPDATE writes the tables whose
-- columns it sets, a DELETE every one-to-one table, an INSERT needs all of them so.
--
-- A write is in two halves (stage, then the function it gives): the view's rows, their keys and
-- the new values are computed, and the tables' rows found, before anything is written, since
-- the tables are written one after another.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local planner = require("flatql.planner")
local lower = require("flatql.catalog").lower
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")

local NULL = T.NULL

-- What a query gives after a write: nothing kept of what the statement computed before it.
local function anew(session, fn)
  local runs = session.runs
  session.runs = {}
  local ok, res = pcall(fn)
  session.runs = runs
  if not ok then
    error(res, 0)
  end
  return res
end

-- Keys -----------------------------------------------------------------------------------

local NUMBERS = { INTEGER = true, REAL = true, NUMERIC = true, DECIMAL = true, DECFLOAT = true }

-- A column's kind of values: an equality between two kinds may hold for several values of
-- one ('1' and '01' are 1).
local function kind_of(col)
  if NUMBERS[col.affinity] then
    return "number"
  end
  local t = lower(col.type or "")
  return col.affinity == "TEXT" and not t:find("^char") and "text" or t
end

-- What a comparison of two columns uses (collation.lua): a declared one before CHAR(n)'s.
local function shared_collation(a, b)
  local l, r = a.collation, b.collation
  return lower(l and l ~= "type:char" and l or r or l or "binary")
end

local function collation_of(col)
  return lower(col.collation or "binary")
end

-- The keys of a base table: the cids of a UNIQUE index of columns that are never NULL.
local function table_keys(def)
  local keys = {}
  for _, ix in ipairs(def.indexes or {}) do
    local key = ix.unique ~= false and not ix.where_sql and not ix.deferrable and {} or nil
    for m, cid in ipairs(key and ix.cols or {}) do
      local col = cid and def.columns[cid]
      local never = col and (col.notnull or cid == def.rowid)
      if not never or lower(ix.colls[m] or "binary") ~= collation_of(col) then
        key = nil
        break
      end
      key[m] = cid
    end
    if key and #key > 0 then
      keys[#keys + 1] = key
    end
  end
  if def.rowid and #keys == 0 then
    keys[1] = { def.rowid }
  end
  return keys
end

---The keys of a table or a view, each a list of its cids.
---@param session table
---@param schema string
---@param def table
---@param only boolean? without the rows of its subviews
---@return integer[][]
local function keys_of(session, schema, def, only)
  if not def.view then
    return table_keys(def)
  end
  local info = require("flatql.viewwrite").analyze(session, schema, def, only)
  local keys = {}
  if not info or info.branches then
    return keys
  elseif info.items then
    for _, item in ipairs(info.items) do
      keys[#keys + 1] = item.key
    end
    return keys
  end
  local shown = {}
  for i, c in ipairs(info.cols) do
    shown[c.base and info.base_by_name[lower(c.base)] or 0] = i
  end
  if def.of_type then -- (its self-referencing column: typedview.lua)
    keys[1] = { 1 }
  end
  for _, key in ipairs(keys_of(session, info.schema, info.base, info.item.one_table)) do
    local cids = {}
    for m, cid in ipairs(key) do
      cids[m] = shown[cid]
    end
    if #cids == #key then
      keys[#keys + 1] = cids
    end
  end
  return keys
end

M.keys = keys_of

-- Joins ----------------------------------------------------------------------------------

-- The ANDed terms of a condition.
local function terms(e, out)
  if e and e.kind == "binary" and e.op == "AND" then
    terms(e.left, out)
    terms(e.right, out)
  elseif e then
    out[#out + 1] = e
  end
  return out
end

-- The table and column a reference is, as { k, cid }, or nil: of this query, not an outer.
local function place(e, cx)
  if e.kind == "colref" then
    return { k = e.src or 1, cid = e.cid }
  elseif e.kind ~= "column" then
    return nil
  end
  local ok, x = pcall(planner.lookup_name, e, cx)
  if ok and x and x.src and x.cid and not x.using then
    return { k = x.src, cid = x.cid }
  end
  return nil
end

-- What the equalities of a join say: { from = a place or false (a constant), to = a place,
-- same (they are one value: compared as they are) }.
local function equalities(sel, cx)
  local scopes, out = cx.scopes, {}
  local function col(p)
    return scopes[p.k].def.columns[p.cid]
  end
  -- at: the table whose ON it is; an outer join's says nothing of the rows it keeps.
  local function add(from, to, coll, at)
    local sc = at and scopes[at]
    if sc and sc.left and (to.k ~= at or from and from.k == at) then
      return
    elseif sc and sc.right and (to.k == at or from and from.k ~= at) then
      return
    end
    local c = col(to)
    local kind = kind_of(c)
    if from and kind ~= "number" and kind ~= kind_of(col(from)) then
      return
    end
    out[#out + 1] = { from = from, to = to, coll = coll, same = coll == "binary" }
  end
  local function look(cond, at)
    for _, e in ipairs(terms(cond, {})) do
      if e.kind == "binary" and (e.op == "=" or e.op == "==") then
        local l, r = place(e.left, cx), place(e.right, cx)
        if l and r then
          local coll = shared_collation(col(l), col(r))
          add(l, r, coll, at)
          add(r, l, coll, at)
        elseif l or r then
          local c, lit = l or r, l and e.right or e.left
          ---@cast c table
          local number = type(lit.value) == "number" or T.is_decimal(lit.value)
          local fits = number and "number" or type(lit.value) == "string" and "text"
          if lit.kind == "literal" and fits == kind_of(col(c)) then
            add(false, c, collation_of(col(c)), at)
          end
        end
      end
    end
  end
  look(sel.where, nil)
  for k, sc in ipairs(scopes) do
    look(sc.on, (sc.left or sc.right) and k or nil)
    for name in pairs(sc.using_set or {}) do
      for m = 1, k - 1 do
        local cid = scopes[m].def.by_name[name]
        if cid then
          local l, r = { k = m, cid = cid }, { k = k, cid = sc.def.by_name[name] }
          local coll = shared_collation(col(l), col(r))
          local at = (sc.left or sc.right) and k or nil
          add(l, r, coll, at)
          add(r, l, coll, at)
          break
        end
      end
    end
  end
  return out
end

-- Whether a row of table k determines a row of every table of the join.
local function determines(k, items, eqs)
  local done, value, n = { [k] = true }, {}, 1
  local function known(p)
    return not p or done[p.k] or value[p.k] and value[p.k][p.cid] or false
  end
  local again = true
  while again do
    again = false
    for _, q in ipairs(eqs) do
      if q.same and not known(q.to) and known(q.from) then
        value[q.to.k] = value[q.to.k] or {}
        value[q.to.k][q.to.cid] = true
        again = true
      end
    end
    for m, item in ipairs(items) do
      for _, key in ipairs(done[m] and {} or item.keys) do
        local all = true
        for _, cid in ipairs(key) do
          local found = known({ k = m, cid = cid })
          for _, q in ipairs(found and {} or eqs) do
            found = found
              or q.to.k == m
                and q.to.cid == cid
                and q.coll == collation_of(item.def.columns[cid])
                and known(q.from)
          end
          all = all and found
        end
        if all then
          done[m], again, n = true, true, n + 1
          break
        end
      end
    end
  end
  return n == #items
end

-- Whether an outer join gives rows without one of table k.
local function extended(scopes, k)
  if scopes[k].left then
    return true
  end
  for m = k + 1, #scopes do
    if scopes[m].right then
      return true
    end
  end
  return false
end

---The view of a join: what viewwrite.analyze gives of it, or nil and why it is not
---updatable. { sel, items (the one-to-one tables: { k, schema, def, name, key (the view's
---columns that are its key), columns (the key's names in the table) }), all (every table
---is), cols (the view's columns: { bases = { [k] = the column of it }, why }), names,
---by_name, check }.
---@param session table
---@param schema string
---@param vdef table
---@param sel table
---@param check string?
---@return table? info, string? why
function M.analyze(session, schema, vdef, sel, check)
  local cdef = planner.view_def(session, schema, vdef)
  local plan = cdef.plan
  local cx = plan.cx
  local scopes = cx.scopes
  local tables = {}
  for k, sc in ipairs(scopes) do
    local f = sel.from[k]
    if sc.left and sc.right then
      return nil, "Views containing FULL JOIN are not automatically updatable."
    elseif sc.parted then
      return nil, "Views containing a partitioned join are not automatically updatable."
    end
    local item = { k = k, keys = {}, def = sc.def }
    if
      f.name and not (f.args or f.select or f.inner or f.tablesample or f.system_time or f.given)
    then
      local ok, s, def = pcall(session.dbs.find, session.dbs, f.schema, f.name)
      if ok and not (def.matview or def.system) then
        item.schema, item.def, item.name = s, def, def.name
        item.cdef = def.view and planner.view_def(session, s, def, f.one_table) or def
        item.def = item.cdef
        item.target = def
        item.keys = keys_of(session, s, def, f.one_table)
      end
    end
    tables[k] = item
  end
  -- The view's columns that are a table's: a USING column is one of both.
  local cols = {}
  local starred = {}
  for _, c in ipairs(sel.columns) do
    if not c.star then
      starred[c.expr] = false
    elseif c.table then
      starred.qualified = true
    end
  end
  for i, e in ipairs(plan.exprs) do
    local bases = {}
    local p = place(e, cx)
    if p then
      bases[p.k] = p.cid
      local name = lower(scopes[p.k].def.columns[p.cid].name)
      local own = starred[e] == nil and not starred.qualified
      if own or e.kind == "column" and not e.table then
        for m, sc in ipairs(scopes) do
          if sc.using_set and sc.using_set[name] then
            bases[m] = sc.def.by_name[name]
            for j = 1, m - 1 do
              bases[j] = bases[j] or scopes[j].def.by_name[name]
            end
          end
        end
      end
    end
    cols[i] = { bases = bases }
  end
  local eqs = equalities(sel, cx)
  local items, all = {}, true
  for k, item in ipairs(tables) do
    if item.target and not extended(scopes, k) and determines(k, tables, eqs) then
      for _, key in ipairs(item.keys) do
        local shown, columns = {}, {}
        for m, cid in ipairs(key) do
          for i, c in ipairs(cols) do
            if c.bases[k] == cid then
              shown[m], columns[m] = i, item.cdef.columns[cid].name
              break
            end
          end
        end
        local full = true
        for m = 1, #key do
          full = full and shown[m] ~= nil
        end
        if full then
          item.key, item.columns = shown, columns
          items[#items + 1] = item
          break
        end
      end
    end
    all = all and item.key ~= nil
  end
  if #items == 0 then
    return nil, "Views that are one-to-one with no table of a join are not updatable."
  end
  -- A column the view may write: of a one-to-one table, one that table lets write.
  local any = false
  for i, c in ipairs(cols) do
    local bases = {}
    for k, cid in pairs(c.bases) do
      local item = tables[k]
      if item.key and M.writes(session, item, cid) then
        bases[k] = item.cdef.columns[cid].name
        any = true
      elseif not item.key and not c.why then
        c.why = ('a row of table "%s" may be in several rows of the view, or its key not in it'):format(
          item.name or scopes[k].alias or "?"
        )
      end
    end
    cols[i] = { bases = bases, why = next(bases) == nil and c.why or nil }
  end
  if not any then
    return nil, "Views that show no column of a table they are one-to-one with are not updatable."
  end
  local names = {}
  for i, col in ipairs(cdef.columns) do
    names[i] = col.name
  end
  return {
    sel = sel,
    items = items,
    all = all,
    cols = cols,
    names = names,
    by_name = cdef.by_name,
    cdef = cdef,
    check = check,
  }
end

---Whether a table of a join, or a view of it, lets write its column cid.
---@param session table
---@param item table
---@param cid integer
---@return boolean
function M.writes(session, item, cid)
  local def = item.target
  if not def.view then
    return true
  end
  if item.view == nil then
    item.view = require("flatql.viewwrite").analyze(session, item.schema, def) or false
  end
  return item.view and M.writable(item.view, cid) or false
end

---Whether an updatable view's column i is one it lets write.
---@param info table viewwrite.analyze's
---@param i integer
---@return boolean
function M.writable(info, i)
  if info.branches then
    return M.writable(info.branches[1], i)
  elseif info.items then
    return next(info.cols[i].bases) ~= nil
  end
  return info.cols[i].base ~= nil
end

---A cursor FOR UPDATE's query of a join (cursor.lua): what the planner gives for a query of one
---table (its s.cursor), when the join is one-to-one with one table alone (14.3 SR 5), or nil.
---@param session table
---@param sel table
---@param plan table the query's
---@return table? cursor, boolean? join whether it is a join
function M.cursor(session, sel, plan)
  if not (sel.from and #sel.from > 1) or sel.ctes then
    return nil
  end
  local def = { name = "cursor", view = true, query = sel }
  def.query_schema, def.query_check = session.dbs.current, false
  local info = require("flatql.viewwrite").analyze(session, session.dbs.current, def)
  local item = info and info.items and info.items[1]
  if not (info and item) or #info.items > 1 or item.target.view or item.target.foreign then
    return nil, true
  end
  local _, _, st = session.dbs:find(item.schema, item.name)
  local bases = setmetatable({}, { __mode = "k" })
  local table_rows = st and st.rows or {}
  local function key_of(row, at)
    local k = {}
    for m, i in ipairs(at) do
      local v = T.key(row[i])
      k[m] = type(v) .. "\0" .. tostring(v)
    end
    return table.concat(k, "\0\0")
  end
  local cids = {}
  for m, name in ipairs(item.columns) do
    cids[m] = item.target.by_name[lower(name)]
  end
  local cursor = { schema = item.schema, def = item.target, store = st, bases = bases }
  if st and not sel.from[item.k].one_table then -- (with its subtables' rows)
    cursor.family = require("flatql.subtable").family(session, item.schema, item.target, st)
    table_rows = cursor.family and cursor.family.rows() or table_rows
  end
  cursor.alias = sel.from[item.k].alias and lower(sel.from[item.k].alias)
  -- The rows of the query, each noted with the table's row it has.
  function cursor.note(rows)
    local by = {}
    for _, row in ipairs(table_rows) do
      by[key_of(row, cids)] = row
    end
    for _, row in ipairs(rows) do
      bases[row] = by[key_of(row, item.key)]
    end
    return rows
  end
  -- A table row's result row now; one the join has no more is as it was.
  function cursor.values(row, was)
    local key = key_of(row, cids)
    local found = was
    for _, r in ipairs(anew(session, plan.run)) do
      if key_of(r, item.key) == key then
        found = r
        break
      end
    end
    bases[found] = row
    return found
  end
  return cursor
end

-- Unions ---------------------------------------------------------------------------------

-- The tables a query reads in its FROMs, and those the views among them do, as a set of
-- "schema.name" (its leaf generally underlying tables).
local function leaves(session, sel, out)
  for _, f in ipairs(sel.from or {}) do
    if f.select then
      leaves(session, f.select, out)
    elseif f.name and not f.args then
      local ok, schema, def = pcall(session.dbs.find, session.dbs, f.schema, f.name)
      if ok and def.view then
        leaves(session, (planner.view_query(def, schema, session, f.one_table)), out)
      elseif ok then
        out[schema .. "." .. lower(def.name)] = true
      end
    end
  end
  for _, c in ipairs(sel.compound or {}) do
    leaves(session, c.select, out)
  end
  return out
end

---The view of a UNION ALL: { branches (each a view of its own, as analyze gives it), names,
---by_name, cdef, check }, or nil and why it is not updatable.
---@param session table
---@param schema string
---@param vdef table
---@param sel table
---@param check string?
---@return table? info, string? why
function M.union(session, schema, vdef, sel, check)
  local cdef = planner.view_def(session, schema, vdef)
  local names, branches, seen = {}, {}, {}
  for i, col in ipairs(cdef.columns) do
    names[i] = col.name
  end
  local first = {}
  for k, v in pairs(sel) do
    first[k] = v
  end
  first.compound, first.order_by = nil, nil
  local list = { first }
  for _, c in ipairs(sel.compound) do
    if c.op ~= "union all" then
      return nil, "Views containing UNION, INTERSECT, or EXCEPT are not automatically updatable."
    end
    list[#list + 1] = c.select
  end
  for b, q in ipairs(list) do
    local own = leaves(session, q, {})
    for name in pairs(own) do
      if seen[name] then
        return nil, "Views reading a table in two queries of UNION ALL are not updatable."
      end
      seen[name] = true
    end
    local def = {
      name = vdef.name,
      view = true,
      sql = vdef.sql,
      query = q,
      query_columns = names,
      query_schema = schema,
      query_check = check or false,
      typed = vdef.of_type and require("flatql.typedview").shape(vdef) or nil,
    }
    local info, why = require("flatql.viewwrite").analyze(session, schema, def)
    if not info then
      return nil, why
    end
    info.def = def
    branches[b] = info
    for i = 1, #names do
      if M.writable(info, i) ~= M.writable(branches[1], i) then
        return nil,
          "Views whose UNION ALL has a column one query only lets write are not updatable."
      end
    end
  end
  return {
    sel = sel,
    branches = branches,
    names = names,
    by_name = cdef.by_name,
    cdef = cdef,
    check = check,
  }
end

-- Writes ---------------------------------------------------------------------------------

-- Tables in an order for their writes: a parent before the tables whose foreign keys name it.
local function parents_first(items)
  local left, out = { unpack(items) }, {}
  while #left > 0 do
    local at = 1
    for i, a in ipairs(left) do
      local free = true
      for _, fk in ipairs(a.target and a.target.fkeys or {}) do
        for j, b in ipairs(left) do
          free = free
            and not (
              i ~= j
              and b.target
              and b.schema == a.schema
              and lower(b.name) == lower(fk.table)
            )
        end
      end
      if free then
        at = i
        break
      end
    end
    out[#out + 1] = table.remove(left, at)
  end
  return out
end

local function reversed(list)
  local out = {}
  for i = #list, 1, -1 do
    out[#out + 1] = list[i]
  end
  return out
end

local ROWS = "view:rows" -- the names no statement writes
local ROW = "view:row"

-- Rows computed, as a table of FROM with the columns c1, c2...: a query's (plan), or those
-- RETURNING gave (no cols: of no type).
local function given(plan, rows)
  local names = {}
  local def ---@type table
  for i = 1, #plan.names do
    names[i] = "c" .. i
  end
  if plan.cols then
    def = planner.subquery_def(plan, ROWS, 1, names)
  else
    def = { name = ROWS, columns = {}, by_name = {} }
    for i, name in ipairs(names) do
      def.columns[i], def.by_name[name] = { name = name, affinity = "ANY" }, i
    end
  end
  -- (its metatable: viewwrite's copies of a statement share it)
  return setmetatable({
    def = def,
    schema = nil,
    store = { def = def, rows = rows, idx = {} },
    joined = true,
  }, {})
end

local function gives(i)
  return { kind = "column", table = ROWS, name = "c" .. i }
end

local function both(a, b)
  return a and { kind = "binary", op = "AND", left = a, right = b } or b
end

local function same(a, b)
  return { kind = "binary", op = "=", left = a, right = b }
end

-- A write of a join view: s of the view vdef (a branch of a UNION ALL's: item given).
-- exec.stage(session, s, param) stages a table's; exec.write runs an INSERT.
local function join_writer(session, s, param, schema, vdef, info, exec)
  local W = {}
  local alias = s.alias or s.table

  -- The view in a FROM: by its name, or a branch's rows.
  local function view_item(name)
    if not info.def then
      return { schema = s.schema, name = s.table, alias = name }
    end
    local plan = planner.view_plan(session, schema, info.def, param)
    local def = planner.subquery_def(plan, name, 1, info.names)
    local store = { def = def, rows = anew(session, plan.run), idx = {} }
    return { alias = name, given = { def = def, store = store, joined = true } }
  end

  -- The view's rows that have the keys rows gives (its first columns, of the table item), in
  -- their order.
  local function rows_with(item, plan, rows)
    return anew(session, function()
      local q = { kind = "select", distinct = false, columns = {}, from = {} }
      local g = given(plan, rows)
      for i, r in ipairs(rows) do
        r[#plan.names + 1] = i
      end
      local cols = g.def.columns
      cols[#cols + 1] = { name = "n", affinity = "INTEGER" }
      g.def.by_name.n = #cols
      q.from[1] = { given = g, alias = ROWS }
      q.from[2] = view_item(ROW)
      q.from[2].join = ","
      for i = 1, #info.names do
        q.columns[i] = { expr = { kind = "colref", src = 2, cid = i } }
      end
      for m, i in ipairs(item.key) do
        q.where = both(q.where, same({ kind = "colref", src = 2, cid = i }, gives(m)))
      end
      q.order_by = { { expr = { kind = "column", table = ROWS, name = "n" } } }
      return planner.select(session, q, param).run()
    end)
  end

  local ret, out
  if s.returning then
    local st = { def = info.cdef, rows = {}, idx = {} }
    ret, out = planner.returning(session, s.returning, info.cdef, schema, st, param), {}
  end
  local function returned(rows)
    for _, row in ipairs(rows) do
      out[#out + 1] = ret.values(row)
    end
  end

  -- The rows of the view a write picks: each one's keys in the tables, then the values.
  local function picked(items, exprs)
    if s.order_by and not s.limit then
      E.raise("ERROR", "ORDER BY without LIMIT on %s", s.kind:upper())
    end
    local from = {}
    for i, f in ipairs(s.from or {}) do
      from[i] = f
    end
    local v = view_item(alias)
    v.join = #from > 0 and "," or nil
    from[#from + 1] = v
    local columns, at = {}, {}
    for _, item in ipairs(items) do
      at[item] = #columns
      for _, i in ipairs(item.key) do
        columns[#columns + 1] = { expr = { kind = "colref", src = #from, cid = i } }
      end
    end
    local nkeys = #columns
    for _, e in ipairs(exprs) do
      columns[#columns + 1] = { expr = e }
    end
    for i, c in ipairs(columns) do
      c.alias = "c" .. i
    end
    local group
    if s.from and s.limit then
      group = {}
      for i = 1, nkeys do
        group[i] = columns[i].expr
      end
    end
    local plan = planner.select(session, {
      kind = "select",
      distinct = false,
      columns = columns,
      from = from,
      where = s.where,
      group_by = group,
      order_by = s.order_by,
      limit = s.limit,
      offset = s.offset,
    }, param)
    return plan, plan.run(), at, nkeys
  end

  -- The condition that a table's row is one of the rows given: its key's columns.
  local function on_key(item, at)
    local where
    for m, name in ipairs(item.columns) do
      where = both(where, same({ kind = "column", table = ROW, name = name }, gives(at + m)))
    end
    return where
  end

  -- The conditions on the rows written: this view's (with the option, or CASCADED above it),
  -- and those of the views above, over this one's columns.
  local checks = {}
  if info.check or s.check_cascaded then
    checks[1] = { view = vdef }
  end
  for _, c in ipairs(s.view_checks or {}) do
    checks[#checks + 1] = c
  end
  if s.kind == "delete" then
    checks = {}
  end
  local cascaded = s.check_cascaded or info.check == "cascaded" or nil

  local function key_of(row, n)
    local k = {}
    for i = 1, n do
      local v = T.key(row[i])
      k[i] = type(v) .. "\0" .. tostring(v)
    end
    return table.concat(k, "\0\0")
  end

  -- Each row written of a table (its key: rows) is still in the view, and meets c.expr.
  local function check(item, rows)
    for _, c in ipairs(checks) do
      local shown = anew(session, function()
        local columns = {}
        for m, i in ipairs(item.key) do
          columns[m] = { expr = { kind = "colref", cid = i } }
        end
        local q = { kind = "select", distinct = false, columns = columns, where = c.expr }
        q.from = { view_item(alias) }
        local set = {}
        for _, r in ipairs(planner.select(session, q, param).run()) do
          set[key_of(r, #item.key)] = true
        end
        return set
      end)
      for _, r in ipairs(rows) do
        if not shown[key_of(r, #item.key)] then
          local fmt = 'new row violates check option for view "%s"'
          require("flatql.constraint").fail({ def = c.view }, fmt, c.view.name)
        end
      end
    end
  end

  local function key_returning(item)
    local list = {}
    for m, name in ipairs(item.columns) do
      list[m] = { expr = { kind = "column", name = name }, alias = "k" .. m }
    end
    return list
  end

  -- The columns a name of the view is of its tables, or an error: why it is not written.
  local function bases(name, verb)
    local i = info.by_name[lower(name)]
    if not i then
      local insert = verb == "insert into"
      local fmt = insert and "table %s has no column named %s" or "no such column: %s"
      E.raise("ERROR", fmt, insert and vdef.name or name, name)
    end
    local c = info.cols[i]
    if next(c.bases) == nil then
      local fmt = 'cannot %s column "%s" of view "%s"'
      if c.why then
        E.raise("ERROR", fmt .. ": %s", verb, info.names[i], vdef.name, c.why)
      end
      E.raise("ERROR", fmt, verb, info.names[i], vdef.name)
    end
    return c.bases
  end

  local function done(n)
    local res = { changes = n }
    if ret then
      res.names, res.rows = ret.names, out
    end
    return res
  end

  function W.delete()
    local items = reversed(parents_first(info.items))
    local plan, rows, at = picked(items, {})
    if ret then
      returned(rows_with(items[1], plan, rows))
    end
    local go = {}
    for i, item in ipairs(items) do
      local list, columns = {}, {}
      for m, name in ipairs(item.columns) do
        list[m] = { kind = "column", table = ROW, name = name }
        columns[m] = { expr = gives(at[item] + m) }
      end
      go[i] = exec.stage(session, {
        kind = "delete",
        schema = item.schema,
        table = item.name,
        alias = ROW,
        where = {
          kind = "inlist",
          negated = false,
          expr = #list == 1 and list[1] or { kind = "vector", list = list },
          select = {
            kind = "select",
            distinct = false,
            columns = columns,
            from = { { given = given(plan, rows), alias = ROWS } },
          },
        },
      }, param)
    end
    return function()
      for _, f in ipairs(go) do
        f()
      end
      return done(#rows)
    end
  end

  function W.update()
    local sets, exprs = {}, {}
    for _, a in ipairs(s.set) do
      local e = a.expr
      if e.kind ~= "default" then
        exprs[#exprs + 1] = e
      end
      for k, name in pairs(bases(a.column, "update")) do
        sets[k] = sets[k] or {}
        table.insert(sets[k], { column = name, expr = e, at = e.kind ~= "default" and #exprs })
      end
    end
    local items = {}
    for _, item in ipairs(parents_first(info.items)) do
      if sets[item.k] then
        items[#items + 1] = item
      end
    end
    local plan, rows, at, nkeys = picked(items, exprs)
    local old = s.delta == "old"
    if ret and old then
      returned(rows_with(items[1], plan, rows))
    end
    local keep = #checks > 0 or ret and not old
    local go = {}
    for i, item in ipairs(items) do
      local set = {}
      for j, a in ipairs(sets[item.k]) do
        set[j] = { column = a.column, expr = a.at and gives(nkeys + a.at) or a.expr }
      end
      go[i] = exec.stage(session, {
        kind = "update",
        alg = s.alg,
        schema = item.schema,
        table = item.name,
        alias = ROW,
        set = set,
        from = { { given = given(plan, rows), alias = ROWS } },
        where = on_key(item, at[item]),
        returning = keep and key_returning(item) or nil,
        check_cascaded = cascaded,
      }, param)
    end
    return function()
      local n, written = 0, {}
      for i, f in ipairs(go) do
        local res = f()
        n = res.changes > n and res.changes or n
        written[i] = res
      end
      for i, item in ipairs(#checks > 0 and items or {}) do
        check(item, written[i].rows)
      end
      if ret and not old and items[1] then
        returned(rows_with(items[1], written[1], written[1].rows))
      end
      return done(n)
    end
  end

  function W.insert()
    if s.upsert then
      E.raise("ERROR", "cannot UPSERT a view") -- upsert.c
    elseif not info.all then
      E.raise(
        "ERROR",
        'cannot insert into view "%s": a row of it is not one new row of each of its tables',
        vdef.name
      )
    end
    local targets = s.default_values and {} or s.columns or info.names
    local n = #targets
    local cols = {} -- by table: { names, places }
    for i, name in ipairs(targets) do
      for k, cname in pairs(bases(name, "insert into")) do
        cols[k] = cols[k] or { names = {}, at = {} }
        table.insert(cols[k].names, cname)
        table.insert(cols[k].at, i)
      end
    end
    local function count_error(got)
      if s.columns then
        E.raise("ERROR", "%d values for %d columns", got, n)
      end
      E.raise("ERROR", "table %s has %d columns but %d values were supplied", vdef.name, n, got)
    end
    -- The rows computed once: DEFAULT is each table's own.
    local rows, plan, defaults = { {} }, nil, {}
    local sel = s.select
    if s.rows then
      local values = {}
      for r, exprs in ipairs(s.rows) do
        if #exprs ~= n then
          count_error(#exprs)
        end
        values[r], defaults[r] = {}, {}
        for i, e in ipairs(exprs) do
          defaults[r][i] = e.kind == "default"
          values[r][i] = defaults[r][i] and { kind = "literal", value = NULL } or e
        end
      end
      sel = { kind = "select", distinct = false, values = values }
    end
    if sel then
      plan = planner.select(session, sel, param)
      if #plan.names ~= n then
        count_error(#plan.names)
      end
      rows = plan.run()
    end
    local items = parents_first(info.items)
    return function()
      local written = {}
      for j, item in ipairs(items) do
        local c = cols[item.k]
        local all = { changes = 0, rows = {} }
        -- One INSERT of every row, but for those with a DEFAULT or no value for the table.
        local whole = c and #defaults == 0 and { rows }
        for r, row in ipairs(whole or rows) do
          local names, values = {}, {}
          for m, i in ipairs(c and c.at or {}) do
            if not (defaults[r] and defaults[r][i]) then
              names[#names + 1] = c.names[m]
              values[#values + 1] = { expr = gives(i) }
            end
          end
          local res = exec.write(session, {
            kind = "insert",
            alg = s.alg,
            schema = item.schema,
            table = item.name,
            columns = #names > 0 and names or nil,
            default_values = #names == 0 or nil,
            select = #names > 0
                and {
                  kind = "select",
                  distinct = false,
                  columns = values,
                  from = { { given = given(plan, whole and row or { row }), alias = ROWS } },
                }
              or nil,
            overriding = s.overriding,
            returning = key_returning(item),
            check_cascaded = cascaded,
          }, param)
          all.changes, all.names = all.changes + res.changes, res.names
          for _, x in ipairs(res.rows) do
            all.rows[#all.rows + 1] = x
          end
        end
        written[j] = all
      end
      for j, item in ipairs(#checks > 0 and items or {}) do
        check(item, written[j].rows)
      end
      if ret and written[1].names then
        returned(rows_with(items[1], written[1], written[1].rows))
      end
      return done(#rows)
    end
  end

  return W
end

---A write of a view of a join or a UNION ALL, staged: what is written is computed, and the
---function given writes it.
---@param session table
---@param s table an INSERT, UPDATE or DELETE
---@param param function
---@param schema string
---@param vdef table
---@param info table
---@param exec table { stage, write }: the executor's
---@return fun(): table result
function M.stage(session, s, param, schema, vdef, info, exec)
  if info.items then
    return join_writer(session, s, param, schema, vdef, info, exec)[s.kind]()
  end
  if s.kind == "insert" then
    E.raise("ERROR", 'cannot insert into view "%s": its query is a UNION ALL', vdef.name)
  elseif s.limit then
    E.raise("UNSUPPORTED", "LIMIT on %s of the UNION ALL view %s", s.kind:upper(), vdef.name)
  end
  local parts = {}
  for b, branch in ipairs(info.branches) do
    local go
    if branch.items then
      go = join_writer(session, s, param, schema, vdef, branch, exec)[s.kind]()
    else
      local n = require("flatql.viewwrite").rewrite(session, s, param, schema, vdef, branch)
      go = exec.stage(session, n, param)
    end
    local item = branch.items and branch.items[1]
      or { schema = branch.schema, target = branch.base }
    parts[b] =
      { go = go, b = b, schema = item.schema, target = item.target, name = item.target.name }
  end
  local order = parents_first(parts)
  if s.kind == "delete" then
    order = reversed(order)
  end
  return function()
    local done, res = {}, { changes = 0 }
    for _, p in ipairs(order) do
      done[p.b] = p.go()
    end
    for _, r in ipairs(done) do
      res.changes = res.changes + r.changes
      res.names = res.names or r.names
      for _, row in ipairs(r.rows or {}) do
        res.rows = res.rows or {}
        res.rows[#res.rows + 1] = row
      end
    end
    if res.names then
      res.rows = res.rows or {}
    end
    return res
  end
end

-- Keys of a query -----------------------------------------------------------------------

local keys_of_plan -- below

-- The keys of the table k of a FROM (its cids), those of its PRIMARY KEY with primary.
local function keys_of_scope(session, sc)
  if sc.def.plan then -- a view's, a subquery's, a CTE's
    return keys_of_plan(session, sc.def.plan)
  elseif not sc.def.indexes then
    return {}
  end
  local primary = {}
  for _, ix in ipairs(sc.def.indexes) do
    if ix.origin == "pk" then
      primary[table.concat(ix.cols, ",")] = true
    end
  end
  local out = {}
  for _, key in ipairs(table_keys(sc.def)) do
    key.primary = primary[table.concat(key, ",")] or #key == 1 and key[1] == sc.def.rowid
    table.insert(out, key.primary and 1 or #out + 1, key)
  end
  return out
end

-- The keys of one SELECT.
local function keys_of_select(session, plan)
  local sel, cx = plan.sel, plan.cx
  if not (sel and cx) or #cx.scopes == 0 or sel.grouping_sets then
    return {}
  end
  local tables = {}
  for k, sc in ipairs(cx.scopes) do
    if sc.left and sc.right or sc.parted then
      return {}
    end
    tables[k] = { keys = keys_of_scope(session, sc), def = sc.def }
  end
  local shown = {} -- [k] = { [cid] = the query's column }
  for i, e in ipairs(plan.exprs) do
    local at = place(e, cx)
    if at then
      shown[at.k] = shown[at.k] or {}
      shown[at.k][at.cid] = shown[at.k][at.cid] or i
    end
  end
  local eqs, found = equalities(sel, cx), {}
  for k in ipairs(tables) do
    if not extended(cx.scopes, k) and determines(k, tables, eqs) then
      for _, key in ipairs(tables[k].keys) do
        found[#found + 1] = { k = k, cids = key, primary = key.primary }
      end
    end
  end
  if plan.grouped then
    -- The grouping columns, all of them never NULL (4.19.13).
    local groups, primary = {}, false
    for n, e in ipairs(sel.group_by) do
      groups[n] = place(e, cx)
      if not (groups[n] and require("flatql.nullable").known(e, plan)) then
        return {}
      end
    end
    for _, f in ipairs(found) do
      local within = f.primary
      for _, g in ipairs(groups) do
        local has = false
        for _, cid in ipairs(f.cids) do
          has = has or g.k == f.k and g.cid == cid
        end
        within = within and has
      end
      primary = primary or within
    end
    found = { { groups = groups, primary = primary } }
  elseif plan.agg then
    return {}
  end
  local out = {}
  for _, f in ipairs(found) do
    local key = { primary = f.primary }
    for _, x in ipairs(f.groups or f.cids) do
      local k, cid = f.k, x
      if f.groups then
        k, cid = x.k, x.cid
      end
      key[#key + 1] = shown[k] and shown[k][cid]
    end
    if #key == #(f.groups or f.cids) then
      out[#out + 1] = key
    end
  end
  return out
end

-- The keys known of a query's rows (9075-2 4.19), each a list of its columns; primary: of a
-- PRIMARY KEY's.
function keys_of_plan(session, plan)
  if not plan.cores then
    return keys_of_select(session, plan)
  elseif plan.recursive then
    return {}
  end
  local keys = {}
  for k, core in ipairs(plan.cores) do
    local op = plan.ops[k]
    if k == 1 then
      keys = keys_of_plan(session, core)
    elseif op == "intersect" then
      for _, key in ipairs(keys_of_plan(session, core)) do
        keys[#keys + 1] = key
      end
    elseif op:find("^union") then
      keys = {}
    end
  end
  return keys
end

---The primary key of a query's rows, or else its preferred candidate key (4.20: here only one
---that is unique, not the row as a whole): { type = 1 | 2, [column] = true }, or nil.
---@param session table
---@param plan table
---@return table?
function M.key(session, plan)
  local best
  for _, key in ipairs(keys_of_plan(session, plan)) do
    if not best or key.primary and not best.primary then
      best = key
    end
  end
  if not best then
    return nil
  end
  local out = { type = best.primary and 1 or 2 }
  for _, i in ipairs(best) do
    out[i] = true
  end
  return out
end

return M
