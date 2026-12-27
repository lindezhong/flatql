-- Polymorphic table functions (the standard's B200; SQL:2016 4.33, 7.6, 10.4): functions of FROM
-- with whole tables for arguments, the columns of whose result may depend on them. One is a
-- table-valued function of the realm (table_functions/<name>.lua, an extension's) with a table
-- among its params, or a function for its columns.
--
-- A call is a FROM item whose def has the function's own columns, then those of each table argument
-- that go with a row: the ones it is partitioned by, or all when the table is passed through (B205:
-- the function gives, with each of its rows, one of the table's or none). They keep the name of
-- the argument's table (qual), as the columns of joins in parentheses do: the call's alias and its
-- list of columns are for the function's own only (7.6).
--
-- Each table argument is computed, split by PARTITION BY and ordered; the function runs once for
-- each partition (the standard's virtual processors), one after another, or for each combination of
-- the partitions of several tables (B201, B207). A table with row semantics is one partition, as is
-- one without PARTITION BY. The tables of a COPARTITION (B202, B203) have their partitions matched
-- by their keys instead, as a FULL JOIN would.
--
-- The rules are from the grammar of SQL:2016 and the paper of its authors (SIGMOD Record 47(2)):
-- the text of the standard was not at hand. PostgreSQL and SQLite have no such functions.
local E = require("flatql.error")
local T = require("flatql.types")
local overload = require("flatql.overload")
local sort = require("flatql.sort")

local NULL = T.NULL
local lower = string.lower
local M = {}

-- A descriptor (B206), a list of columns, as the function gets it: { name, type? }..., its own.
local function columns_of(list)
  local out = {}
  for i, c in ipairs(list) do
    out[i] = { name = c.name, type = c.type }
  end
  return out
end

---Check a module of table_functions as a polymorphic one, into d.parameters: { name, table?,
---semantics?, empty?, pass_through?, descriptor?, default? }...; false when it is none: its
---columns and its params are names.
---@param d table
---@param ext string the extension's name
---@param name string
---@return boolean
function M.declared(d, ext, name)
  local params, polymorphic = {}, type(d.columns) == "function"
  local function bad(message, ...)
    E.raise("ERROR", "extension %s: table function %s: " .. message, ext, name, ...)
  end
  for _, p in ipairs(type(d.params) == "table" and d.params or {}) do
    polymorphic = polymorphic or type(p) == "table"
  end
  if not polymorphic then
    return false
  elseif type(d.columns) ~= "function" and type(d.columns) ~= "table" then
    bad("columns is a list or a function")
  end
  local seen, rowwise = {}, false
  for i, p in ipairs(d.params or {}) do
    p = type(p) == "table" and p or { name = p }
    if type(p.name) ~= "string" then
      bad("a parameter has a name")
    elseif seen[lower(p.name)] then
      bad("two parameters are named %s", p.name)
    elseif p.table and (p.default ~= nil or p.descriptor) then
      bad("%s: a table has no default and is no descriptor", p.name)
    elseif p.descriptor and p.default ~= nil and p.default ~= NULL then
      for _, c in ipairs(type(p.default) == "table" and p.default or { {} }) do
        if type(c) ~= "table" or type(c.name) ~= "string" then
          bad("%s: a descriptor's default is a list of { name =, type = }", p.name)
        end
      end
    end
    seen[lower(p.name)] = true
    local semantics = p.semantics or "set"
    if semantics ~= "set" and semantics ~= "row" then
      bad('%s: semantics is "set" or "row"', p.name)
    elseif p.table and semantics == "row" and rowwise then
      bad("one table may have row semantics")
    end
    rowwise = rowwise or p.table and semantics == "row"
    local empty = p.empty or semantics == "row" and "prune" or "keep"
    if empty ~= "prune" and (empty ~= "keep" or semantics == "row") then
      bad('%s: empty is "keep" or "prune", the latter with row semantics', p.name)
    end
    params[i] = {
      name = p.name,
      table = p.table or nil,
      semantics = semantics,
      empty = empty,
      pass_through = p.table and p.pass_through or nil,
      descriptor = p.descriptor or nil,
      default = p.default,
    }
    if params[i].pass_through then
      d.passes = d.passes or {}
      table.insert(d.passes, p.name)
    end
  end
  d.parameters = params
  return true
end

-- The arguments of a call by the parameters they are for; the first by place, or all named.
local function matched(f, params)
  local given, names = {}, f.arg_names
  for i, a in ipairs(f.args) do
    local k = i ---@type integer?
    local n = names and names[i]
    if n then
      k = nil
      for j, p in ipairs(params) do
        if lower(p.name) == lower(n) then
          k = j
        end
      end
      if not k then
        E.raise("ERROR", "%s() has no parameter named %s", f.name, n)
      end
    elseif names then
      E.raise("ERROR", "%s(): arguments are given all by name or all by place", f.name)
    elseif i > #params then
      E.raise("ERROR", "too many arguments on %s() - max %d", f.name, #params)
    end
    given[
      k --[[@as integer]]
    ] = a
  end
  return given
end

-- A table argument's node: one of the parser's, or a call of a table function.
local function table_node(f, p, a)
  a = a and a.table_arg or a
  if a and a.kind == "table_arg" then
    return a
  elseif a and a.kind == "call" then
    local item = { schema = a.schema, name = a.name, ntok = a.tok, stok = a.schema_tok }
    item.args, item.arg_names, item.home = a.args, a.arg_names, a.home
    local star = { { star = true } }
    return {
      kind = "table_arg",
      select = { kind = "select", distinct = false, columns = star, from = { item } },
    }
  end
  E.raise("ERROR", "%s(): the argument for %s is a table: TABLE (name or query)", f.name, p.name)
end

-- A descriptor argument: its columns, or NULL of CAST (NULL AS DESCRIPTOR).
local function descriptor(f, p, a)
  if a.kind == "descriptor" then
    return a.columns
  elseif a.kind == "cast" and a.type:upper() == "DESCRIPTOR" then
    if a.expr.kind == "literal" and a.expr.value == NULL then
      return NULL
    end
  end
  E.raise(
    "ERROR",
    "%s(): the argument for %s is a descriptor: DESCRIPTOR (columns) or CAST (NULL AS DESCRIPTOR)",
    f.name,
    p.name
  )
end

-- A column's type by its name, or nil.
local function type_name(session, col)
  local t = overload.of_column(session, col)
  return t and overload.name(t) or nil
end

-- A table argument planned: { plan, rows (gives its rows), names, types, partition, order (lists of
-- columns' numbers), compare_keys, compare, qual }.
local function table_input(cx, f, p, node, outer, planner)
  local session = cx.session
  local item = node.select.from[1]
  local visible = item.alias or item.name
  local plan, inner = planner.input(cx, node.select, outer, visible or p.name)
  local x = { plan = plan, rows = planner.rows_of(cx, plan), names = {}, types = {} }
  for i, c in ipairs(inner.def.columns) do
    x.names[i], x.types[i] = c.name, type_name(session, plan.cols[i])
  end
  if (node.partition or node.order or node.empty) and p.semantics == "row" then
    local what = node.partition and "PARTITION BY"
      or node.order and "ORDER BY"
      or node.empty:upper() .. " WHEN EMPTY"
    E.raise("ERROR", "%s(): %s has row semantics: no %s", f.name, p.name, what)
  end
  x.terms = {} -- of PARTITION BY, compiled
  x.prune = (node.empty or p.empty) == "prune"
  x.pass = p.pass_through and p.name or nil
  x.item = item
  x.qual = visible and { schema = not item.alias and item.schema or nil, table = visible } or nil
  -- PARTITION BY and ORDER BY: its columns, by its name too.
  local pcx = planner.context(session, nil, cx.param)
  pcx.scopes[1] = inner
  inner.realm, inner.index, inner.offset, inner.alias = session.realm, 1, 0, item.alias
  x.inner = inner
  local function column(e, what)
    local c = planner.lookup_name(e, pcx)
    if not c then
      E.raise("ERROR", "no such column: %s", e.table and e.table .. "." .. e.name or e.name)
    end
    planner.groupable(e, c, pcx, what)
    return c
  end
  local pterms, oterms = {}, {}
  x.partition, x.order = {}, {}
  local seen = {}
  for i, e in ipairs(node.partition or {}) do
    local c = column(e, "PARTITION BY")
    if seen[c.cid] then
      E.raise("ERROR", "duplicate column name in PARTITION BY: %s", e.name)
    end
    seen[c.cid] = true
    x.partition[i], x.terms[i] = c.cid, c
    pterms[i] = { cmp = planner.cmpfn(c.coll), nulls_first = true }
  end
  for i, o in ipairs(node.order or {}) do
    local c = column(o.expr, "ORDER BY")
    local desc = o.desc == true
    local nulls_first = not desc
    if o.nulls then
      nulls_first = o.nulls == "first"
    end
    x.order[i] = { cid = c.cid, desc = desc, nulls_first = nulls_first }
    oterms[i] = { cmp = planner.cmpfn(c.coll), desc = desc, nulls_first = nulls_first }
  end
  x.compare_keys, x.compare = planner.order_compare(pterms), planner.order_compare(oterms)
  return x
end

-- Affinities whose values have one order.
local NUMBER = {
  integer = "number",
  real = "number",
  decimal = "number",
  decfloat = "number",
  numeric = "number",
}

-- The tables of a COPARTITION, planned together: the parameters' numbers, by their names, and what
-- compares two partitions' keys, which all of them are then split by.
local function together(cx, group, inputs, taken, planner)
  local session = cx.session
  local members = {}
  for _, r in ipairs(group) do
    local found
    for k in pairs(inputs) do
      local q = inputs[k].qual
      local named = q and lower(q.table) == lower(r.name)
      if named and (not r.schema or q.schema and lower(q.schema) == lower(r.schema)) then
        if found then
          E.raise("ERROR", "COPARTITION: two table arguments are named %s", r.name)
        end
        found = k
      end
    end
    if not found then
      E.raise("ERROR", "COPARTITION: no table argument is named %s", r.name)
    elseif taken[found] then
      E.raise("ERROR", "COPARTITION: %s is there twice", r.name)
    end
    local x = inputs[found]
    if #x.partition == 0 then
      E.raise("ERROR", "COPARTITION: %s has no PARTITION BY", r.name)
    elseif members[1] and #inputs[members[1]].partition ~= #x.partition then
      E.raise("ERROR", "COPARTITION: the tables are not partitioned by as many columns")
    end
    taken[found] = true
    members[#members + 1] = found
    local base = x.inner.base
    if session.renaming and base and x.item.name and not x.item.alias then
      session.renaming.table(r, nil, base.def) -- (the table's own name)
    end
  end
  local first, terms = inputs[members[1]], {}
  for i, c in ipairs(first.terms) do
    local coll = c.coll
    for n = 2, #members do
      local o = inputs[members[n]].terms[i]
      local a, b = NUMBER[c.aff] or c.aff or "blob", NUMBER[o.aff] or o.aff or "blob"
      if a ~= b and a ~= "blob" and b ~= "blob" then
        local names = { first.names[c.cid], inputs[members[n]].names[o.cid] }
        E.raise("ERROR", "COPARTITION: %s and %s cannot be compared", names[1], names[2])
      end
      local l, r = { kind = "compiled", x = c }, { kind = "compiled", x = o }
      planner.compile({ kind = "binary", op = "=", left = l, right = r }, cx) -- (checked)
      coll = n == 2 and planner.collation(c, o) or coll
    end
    terms[i] = { cmp = planner.cmpfn(coll), nulls_first = true }
  end
  members.compare = planner.order_compare(terms)
  for _, k in ipairs(members) do
    inputs[k].compare_keys = members.compare
  end
  return members
end

-- What the function is told of a table argument: its columns, what it is partitioned by and
-- ordered by.
local function described(x)
  local out = { columns = {}, partition = {}, order = {} }
  for i, n in ipairs(x.names) do
    out.columns[i] = { name = n, type = x.types[i] }
  end
  for i, cid in ipairs(x.partition) do
    out.partition[i] = x.names[cid]
  end
  for i, o in ipairs(x.order) do
    out.order[i] = { name = x.names[o.cid], desc = o.desc, nulls_first = o.nulls_first }
  end
  return out
end

-- The partitions of a table argument that have rows, in the order of their keys: { key, rows }...
local function partitions(x)
  local rows, np, no = x.rows(), #x.partition, #x.order
  if #rows == 0 then
    return {}
  elseif np + no == 0 then
    return { { key = {}, rows = rows } }
  end
  local list = {}
  for i, row in ipairs(rows) do
    local pv, ov = {}, {}
    for k, cid in ipairs(x.partition) do
      pv[k] = row[cid]
    end
    for k, o in ipairs(x.order) do
      ov[k] = row[o.cid]
    end
    list[i] = { row = row, pv = pv, ov = ov }
  end
  sort.sort(list, function(a, b)
    local c = x.compare_keys(a.pv, b.pv)
    return c ~= 0 and c or x.compare(a.ov, b.ov)
  end)
  local out, part = {}, nil
  for _, r in ipairs(list) do
    if not part or x.compare_keys(part.key, r.pv) ~= 0 then
      part = { key = r.pv, rows = {} }
      out[#out + 1] = part
    end
    part.rows[#part.rows + 1] = r.row
  end
  return out
end

-- The partition of a table without rows, or without any of a key: its columns are NULL.
local function empty(x)
  local key = {}
  for k = 1, #x.partition do
    key[k] = NULL
  end
  return { key = key, rows = {} }
end

-- What the partitions of the tables of a unit (one, or those of a COPARTITION) that the function
-- runs for together are: { [parameter] = partition }...
local function combinations(unit, inputs)
  local lists, at, out = {}, {}, {}
  for n, k in ipairs(unit) do
    lists[n], at[n] = partitions(inputs[k]), 1
  end
  repeat
    local least
    for n, list in ipairs(lists) do
      local key = list[at[n]] and list[at[n]].key
      if key and (not least or unit.compare(key, least) < 0) then
        least = key
      end
    end
    local parts, whole = {}, true
    for n, k in ipairs(unit) do
      local part = lists[n][at[n]]
      if part and (not unit.compare or unit.compare(part.key, least) == 0) then
        at[n] = at[n] + 1
      else
        part = empty(inputs[k])
        whole = whole and not inputs[k].prune
      end
      parts[k] = part
    end
    if whole and (least or #out == 0) then
      out[#out + 1] = parts
    end
  until not least
  return out
end

-- A row as the function gets it: its own to change.
local function copy(row, n)
  local out = {}
  for i = 1, n do
    out[i] = row[i]
  end
  return out
end

---The def of a FROM item that calls a polymorphic function d of the realm.
---@param cx table the query's context
---@param f table the FROM item
---@param d table
---@param outer table? the context of the query around it
---@param planner table planner.lua's functions (ptf_planner)
---@return table def
---@return table origin the columns of tables its columns are, by number (for RENAME)
function M.def(cx, f, d, outer, planner)
  local session, realm = cx.session, require("flatql.realm")
  if not f.args then
    E.raise("ERROR", "%s takes a table: call it in FROM with its arguments", f.name)
  elseif f.ordinality then
    E.raise("ERROR", "WITH ORDINALITY cannot be used with %s(), a polymorphic function", f.name)
  end
  local params = d.parameters
  local given = matched(f, params)
  local ctx = { types = T, name = d.name, _session = session }
  local descriptors = {}
  local told, inputs, args = {}, {}, {} -- args: the values, but tables' and what is not constant
  for k in ipairs(params) do
    told[k] = given[k] ~= nil
  end
  realm.table_check(d, ctx, told)
  for k, p in ipairs(params) do
    local a = given[k]
    if d.made then -- by CREATE FUNCTION (sqlptf.lua)
      a = d.made(k, a)
      given[k] = a
    end
    if p.table then
      if not a then
        E.raise("ERROR", "%s() needs a table for %s", f.name, p.name)
      end
      inputs[k] = table_input(cx, f, p, table_node(f, p, a), outer, planner)
      args[k] = described(inputs[k])
      args[k].input = d.made and inputs[k] or nil
    elseif p.descriptor and (a or p.default ~= nil) then
      local list = a and descriptor(f, p, a) or p.default
      descriptors[k] = list
      args[k] = list == NULL and NULL or columns_of(list)
    elseif a and (a.kind == "table_arg" or a.kind == "descriptor") then
      local what = a.kind == "table_arg" and "table" or a.kind
      E.raise("ERROR", "%s(): the parameter %s takes no %s", f.name, p.name, what)
    elseif a and planner.is_constant(a) then
      args[k] = planner.compile(a, planner.context(session, nil, cx.param)).f(nil)
    elseif not a and p.default ~= nil then
      args[k] = T.fromlua(p.default)
    elseif not a then
      E.raise("ERROR", "%s() needs an argument for %s", f.name, p.name)
    end
  end

  -- The tables that are partitioned together, and each other one: { parameter..., compare? }.
  local units, taken, unit_of = {}, {}, {}
  for _, group in ipairs(f.args.copartition or {}) do
    local unit = together(cx, group, inputs, taken, planner)
    for _, k in ipairs(unit) do
      unit_of[k] = unit
    end
  end
  for k = 1, #params do
    if inputs[k] and not (unit_of[k] and unit_of[k].placed) then
      units[#units + 1] = unit_of[k] or { k }
      units[#units].placed = true
    end
  end

  -- The function's own columns, then the tables'.
  local own = realm.table_columns(d, ctx, args)
  local def = planner.typed_def(f, own, cx)
  local convs = def.tvf.convs
  if #own == 0 and not d.passes then -- (10.4)
    E.raise("ERROR", "%s() gives no columns", f.name)
  elseif #own == 0 and f.alias then -- (7.6)
    E.raise("ERROR", "%s() gives no columns of its own: it takes no alias", f.name)
  end
  planner.column_list(f.columns, #own, f.alias) -- (checked)
  def.by_name = {}
  for i, c in ipairs(def.columns) do
    c.name = f.columns and f.columns[i] or c.name
    c.qual = { table = f.alias or f.name }
    if def.by_name[lower(c.name)] then
      E.raise("ERROR", "%s() gives two columns named %s", f.name, c.name)
    end
    def.by_name[lower(c.name)] = i
  end
  for _, x in pairs(inputs) do
    if f.alias and x.qual and lower(x.qual.table) == lower(f.alias) then
      E.raise("ERROR", 'table name "%s" specified more than once', f.alias)
    end
  end
  local names, cols, quals, from, origin = {}, {}, {}, {}, {}
  for k = 1, #params do
    local x = inputs[k]
    for i = 1, x and (x.pass and #x.names or #x.partition) or 0 do
      local n = #names + 1
      local cid = x.pass and i or x.partition[i]
      names[n], cols[n], quals[n] = x.names[cid], x.plan.cols[cid], x.qual or false
      from[n] = { input = k, key = i, pass = x.pass }
      origin[#own + n] = { x.inner, cid }
    end
  end
  local added = planner.subquery_def({ names = names, cols = cols }, nil, 1, nil, quals)
  for _, c in ipairs(added.columns) do
    def.columns[#def.columns + 1] = c
    def.by_name[lower(c.name)] = def.by_name[lower(c.name)] or #def.columns
  end
  def.nested, def.ptf = true, true

  -- Its arguments that are values, computed for a row of the FROM (planner table_functions).
  def.tvf.arguments = function(_, at, compile)
    local fs = {}
    for k, p in ipairs(params) do
      local a = given[k]
      if a and not p.table and not p.descriptor then
        fs[k] = compile(a, at).f
      end
    end
    return fs
  end
  local called = { name = d.name, columns = own, params = {}, rows = d.rows, trusted = d.trusted }
  called.passes = d.passes
  def.tvf.open = function(fs)
    return function(row)
      local values = {}
      for k, p in ipairs(params) do
        if fs[k] then
          values[k] = fs[k](row)
        elseif not p.table then
          values[k] = args[k]
        end
      end
      local out = {}
      local function processor(parts)
        local now = {}
        local rows = {} -- the function's copy of a row -> the row
        for k = 1, #params do
          local x = inputs[k]
          if x then
            now[k] = described(x)
            now[k].input = d.made and x or nil
            now[k].rows = {}
            for i, r in ipairs(parts[k].rows) do
              local c = copy(r, #x.names)
              now[k].rows[i] = c
              if x.pass then
                rows[c] = { x, r }
              end
            end
          elseif descriptors[k] and descriptors[k] ~= NULL then
            now[k] = columns_of(descriptors[k])
          else
            now[k] = values[k]
          end
        end
        for r in realm.table_rows(called, ctx, now) do
          for _, x in pairs(inputs) do
            local passed = x.pass and r[x.pass]
            if passed and passed ~= NULL and not (rows[passed] and rows[passed][1] == x) then
              E.raise("ERROR", "%s: %s of a row is one of the table's rows", d.name, x.pass)
            end
          end
          for i, conv in ipairs(convs) do
            if own[i].type then
              r[i] = conv.finish(r[i])
            end
          end
          for i, c in ipairs(from) do
            if c.pass then
              local row_of = r[c.pass] ~= nil and r[c.pass] ~= NULL and rows[r[c.pass]]
              if row_of then
                r[#own + i] = row_of[2][c.key]
              else
                r[#own + i] = NULL
              end
            else
              r[#own + i] = parts[c.input].key[c.key]
            end
          end
          out[#out + 1] = r
        end
      end
      -- One processor for each combination of the units' partitions, the first's outermost.
      local lists = {}
      for n, unit in ipairs(units) do
        lists[n] = combinations(unit, inputs)
        if #lists[n] == 0 then
          return out
        end
      end
      local parts = {}
      local function combine(n)
        if not lists[n] then
          processor(parts)
          return
        end
        for _, of_unit in ipairs(lists[n]) do
          for k, part in pairs(of_unit) do
            parts[k] = part
          end
          combine(n + 1)
        end
      end
      combine(1)
      return out
    end
  end
  return def, origin
end

return M
