-- Referenceable views (the standard's S043; 9075-2 11.32): CREATE VIEW v OF person (REF IS oid USER
-- GENERATED) AS SELECT CAST(id AS REF(person)), name FROM t. The view's rows are persons with a
-- self-referencing column, so that references have it as their scope, and other views are UNDER it.
--
-- The query written gives the attributes' values in their order; before them the reference's, when
-- the type's references are of a type of the user's (REF USING); derived ones (REF FROM) are made
-- of the attributes here. That is what ONLY (v) reads. v itself also has the rows of its subviews
-- (9.28): ONLY (v) UNION ALL ONLY (each subview), a query like any other, whose writes are those of
-- a UNION ALL view (viewjoin.lua).
--
-- In flatql.tables the view's text has it all; of_type and under say again what it is of and under,
-- as a typed table's.
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local overload = require("flatql.overload")

local lower = catalog.lower
local M = {}

local function planner()
  return require("flatql.planner")
end

local function reference_text(scope)
  local at = scope[1] and catalog.quote_name(scope[1]) .. "." or ""
  return at .. catalog.quote_name(scope[2])
end

---What CREATE VIEW has between the view's name and AS, of a view of a type.
---@param s table the parser's: of { type, under? }, ref { name, generation }, options { { name,
---scope } }
---@return string
function M.header(s)
  local list = {}
  if s.ref then
    local way = s.ref.generation
    list[1] = "REF IS " .. catalog.quote_name(s.ref.name) .. (way and " " .. way or "")
  end
  for _, o in ipairs(s.options or {}) do
    list[#list + 1] = catalog.quote_name(o.name)
      .. " WITH OPTIONS SCOPE "
      .. reference_text(o.scope)
  end
  return " OF "
    .. catalog.type_sql(s.of.type)
    .. (s.of.under and " UNDER " .. catalog.quote_name(s.of.under.name) or "")
    .. (list[1] and " (" .. table.concat(list, ", ") .. ")" or "")
end

---A view's text with the scopes of its columns changed: fn(scope) gives a column's new one, nil for
---none.
---@param text string
---@param fn fun(scope: table): table?
---@return string
function M.rescoped(text, fn)
  local s = require("flatql.parser").parse(text)[1]
  local options = {}
  for _, o in ipairs(s.options or {}) do
    local scope = fn(o.scope)
    options[#options + 1] = scope and { name = o.name, scope = scope } or nil
  end
  s.options = options
  return catalog.view_sql(s)
end

local function statement(def)
  def.statement = def.statement or require("flatql.parser").parse(def.sql)[1]
  return def.statement
end

---A view of a type as a typed table's definition: name, of_type, of_attributes, columns (the
---self-referencing one first; name, type, domain), by_name, generation.
---@param def table Catalog:def's
---@return table
function M.shape(def)
  if def.shape then
    return def.shape
  end
  local cat = def.cat
  local dom = cat:domain(def.schema, def.of_type)
  if not dom or not dom.structured then
    E.raise("ERROR", 'type "%s" does not exist', def.of_type)
  end
  ---@cast dom table
  local root = require("flatql.subtable").root(cat, def)
  local ref = root.view and root.of_type and statement(root).ref
  if not ref then
    E.raise("ERROR", "view %s has no self-referencing column", def.name)
  end
  local columns, by_name = {}, {}
  local function add(name, typename, self)
    local i = #columns + 1
    if by_name[lower(name)] then
      E.raise("ERROR", 'column "%s" specified more than once', name)
    end
    local d = cat:domain(def.schema, typename)
    columns[i] = { name = name, type = typename, domain = d, self_ref = self, notnull = self }
    by_name[lower(name)] = i
  end
  local own = { false, def.name } ---@type table
  add(ref.name, T.make_ref_type(def.of_type, own), true)
  local scopes = {}
  for _, o in ipairs(statement(def).options or {}) do
    if scopes[lower(o.name)] then
      E.raise("ERROR", 'column "%s" specified more than once', o.name)
    end
    scopes[lower(o.name)] = o
  end
  for _, a in ipairs(dom.attributes) do
    local o, typename = scopes[lower(a.name)], a.type
    if o then
      local r = T.ref_type(a.type)
      if not r then
        E.raise("ERROR", 'column "%s" of type %s has no scope', a.name, a.type)
      end
      ---@cast r table
      typename = T.make_ref_type(r.of, o.scope)
      scopes[lower(a.name)] = nil
    end
    add(a.name, typename)
  end
  local _, left = next(scopes)
  if left then
    E.raise("ERROR", 'column "%s" does not exist', left.name)
  end
  local way, rep = require("flatql.typedtable").generation(dom)
  def.shape = {
    name = def.name,
    schema = def.schema,
    view = true,
    of_type = def.of_type,
    of_attributes = dom.attributes,
    under = def.under,
    columns = columns,
    by_name = by_name,
    generation = way,
    from = rep.rep.from,
  }
  return def.shape
end

---The definitions of the proper subviews of a view.
---@param def table
---@return table[]
function M.below(def)
  local out = {}
  for _, r in ipairs(require("flatql.subtable").proper(def.cat, def.schema, def.name)) do
    out[#out + 1] = def.cat:def(def.schema, r[2])
  end
  return out
end

-- The query's columns, those of a * written out: { expr }...; second: whether there was one.
local function columns_of(session, sel)
  local out, starred = {}, false
  for _, c in ipairs(sel.columns or {}) do
    if c.all then
      E.raise("UNSUPPORTED", "the fields of a row as columns of a view of a type")
    elseif c.star then
      starred = true
      local item = (sel.from or {})[1] or {}
      if not item.name or #sel.from > 1 then
        E.raise("ERROR", "the query of a view of a type reads one table")
      end
      local schema, def = session.dbs:find(item.schema, item.name)
      local cols = def.view and planner().view_def(session, schema, def).columns or def.columns
      for _, b in ipairs(cols) do
        local e = { kind = "column", table = item.alias or item.name, name = b.name }
        out[#out + 1] = not b.hidden and { expr = e } or nil
      end
    else
      out[#out + 1] = c
    end
  end
  return out, starred
end

-- The original query (11.32 GR 1 b): the one written, with derived references before its columns.
local function original(session, def, schema, shape)
  local kept = def.originals and def.originals[schema]
  if kept then
    return kept
  end
  local sel = require("flatql.parser").parse(def.sql)[1].select
  if schema ~= "temp" then
    planner().fix_schema(sel, schema)
  end
  local columns, starred = columns_of(session, sel)
  if shape.from then
    local key = {}
    for i, n in ipairs(shape.from) do
      local c = columns[shape.by_name[lower(n)] - 1]
      key[i] = c and c.expr or { kind = "literal", value = T.NULL } -- (too few: said when planned)
    end
    local e = key[1]
    if key[2] then
      e = { kind = "call", name = "json_array", args = key, distinct = false, star = false }
    end
    table.insert(columns, 1, { expr = e, alias = shape.columns[1].name })
  end
  sel.columns = columns
  if not starred then -- (a * is what the table has now)
    def.originals = def.originals or {}
    def.originals[schema] = sel
  end
  return sel
end

-- SELECT the columns names FROM ONLY (a view).
local function only(schema, name, names)
  local columns = {}
  for i, n in ipairs(names) do
    columns[i] = { expr = { kind = "column", name = n } }
  end
  return {
    kind = "select",
    distinct = false,
    columns = columns,
    from = { { schema = schema, name = name, one_table = true } },
  }
end

---A view's query and its columns' names, for planner.view_query; alone: the original one (ONLY).
---@param session table
---@param def table
---@param schema string the session's name of its database
---@param alone boolean?
---@return table select
---@return string[] names
---@return string? check its CHECK OPTION
function M.query(session, def, schema, alone)
  local shape = M.shape(def)
  local names = {}
  for i, c in ipairs(shape.columns) do
    names[i] = c.name
  end
  local below = not alone and M.below(def) or {}
  if not below[1] then
    local s = statement(def)
    def.query_sql = s.select_sql -- (INFORMATION_SCHEMA.VIEWS)
    return original(session, def, schema, shape), names, s.check_option
  end
  local sel = only(schema, def.name, names)
  sel.compound = {}
  for i, sub in ipairs(below) do
    sel.compound[i] = { op = "union all", select = only(schema, sub.name, names) }
  end
  return sel, names, nil -- (each has its own CHECK OPTION)
end

-- A type's designator without the scopes of references in it.
local function unscoped(t)
  return t and (t:gsub("\2[^ )]*", ""))
end

-- The type a query's column was declared with, that of a CAST too; nil for another expression's.
local function declared_of(m)
  return m.type or m.ast and m.ast.kind == "cast" and m.ast.type or nil
end

-- Whether a query's column is of an attribute's type (9.20): a length or a precision too.
local function identical(session, schema, col, m)
  local d, sc = session.dbs:unit_of(schema)
  local want = overload.designator(session, col.type, d, sc)
  if unscoped(want) ~= unscoped(overload.of_column(session, m)) then
    return false
  elseif col.domain and col.domain.key then
    return true
  end
  local function limits(name)
    return type(name) == "string" and (name:match("%b()") or ""):gsub("%s", "") or ""
  end
  local declared = col.domain and col.domain.base or col.type
  return limits(declared) == limits(declared_of(m))
end

---A planned query's columns made of the types of the view's (11.32 GR 1 e ii); alone: those of the
---query written are checked first (SR 21 l).
---@param session table
---@param def table
---@param schema string
---@param plan table
---@param alone boolean
function M.type_columns(session, def, schema, plan, alone)
  local shape = M.shape(def)
  if #plan.names ~= #shape.columns then
    local hidden = shape.from and 1 or 0
    local text = "the query of view %s has %d columns, not %d: those of type %s"
    local n = #shape.columns - hidden
    E.raise("ERROR", text, def.name, #plan.names - hidden, n, shape.of_type)
  end
  local function typed(list)
    for i, col in ipairs(shape.columns) do
      local m = {}
      for k, v in pairs(list[i]) do
        m[k] = v
      end
      local dom = col.domain
      if dom and dom.distinct then
        m.distinct, m.type = dom, col.type
      else
        m.type = m.type or not dom and col.type or nil
      end
      list[i] = m
    end
  end
  for i, col in ipairs(alone and shape.columns or {}) do
    if not (i == 1 and shape.from) and not identical(session, schema, col, plan.last[i]) then
      local text = 'column %d of the query of view %s is of type %s, not %s as "%s"'
      local t = overload.name(overload.of_column(session, plan.last[i]))
      local shown = not plan.last[i].distinct and declared_of(plan.last[i]) or t
      local want = T.ref_type(col.type) and T.make_ref_type(T.ref_type(col.type).of) or col.type
      E.raise("ERROR", text, i - (shape.from and 1 or 0), def.name, shown, want, col.name)
    end
  end
  typed(plan.last)
  if plan.cols ~= plan.last then
    typed(plan.cols)
  end
end

---An expression that stands for a column of the view where the statement is made one on its table
---(viewwrite.lua): of the column's reference type, which has its scope.
---@param shape table
---@param cid integer
---@param schema string
---@param e table
---@return table
function M.expression(shape, cid, schema, e)
  local col = shape.columns[cid]
  if not (col.domain and col.domain.ref) then
    return e
  end
  return { kind = "cast", made = true, expr = e, type = col.type, home = schema }
end

---The CAST of M.expression compiled: nothing is converted.
---@param e table
---@param cx table
---@param compile function
---@return table
function M.compile(e, cx, compile)
  local x = compile(e.expr, cx)
  local dom = require("flatql.domain").of_cast(cx.session, e.type, e.home)
  return { f = x.f, aff = x.aff, coll = x.coll, const = x.const, distinct = dom }
end

-- CREATE VIEW ... OF ------------------------------------------------------------------------

-- The query's one table (11.32 SR 21 m to q): FROM's item, the session's name of its database, its
-- definition.
local function basis(session, def, sel)
  local function refuse(what)
    E.raise("ERROR", "the query of view %s, of a type, %s", def.name, what)
  end
  local item = sel.from and sel.from[1]
  if sel.compound or sel.values or sel.ctes or sel.order_by or sel.limit or sel.offset then
    refuse("is one SELECT without WITH, ORDER BY, LIMIT")
  elseif sel.fetch then -- (FETCH FIRST)
    refuse("is one SELECT without WITH, ORDER BY, LIMIT")
  elseif sel.group_by or sel.having then
    refuse("has no GROUP BY nor HAVING")
  elseif
    not item
    or #sel.from > 1
    or not item.name
    or item.args
    or item.columns
    or item.tablesample
    or item.system_time
  then
    refuse("reads one table")
  end
  ---@cast item table
  local at, base = session.dbs:find(item.schema, item.name)
  if session.dbs:is_system(at) then
    refuse("reads one table")
  elseif require("flatql.reference").self_column(base) and not item.one_table then
    refuse(("reads ONLY (%s): it has references"):format(base.name))
  end
  return item, at, base
end

-- The definition of what the query of a view of a type reads.
local function basis_of(session, def, schema)
  local sel = require("flatql.parser").parse(def.sql)[1].select
  if schema ~= "temp" then
    planner().fix_schema(sel, schema)
  end
  local at, base = session.dbs:find(sel.from[1].schema, sel.from[1].name)
  return at, base
end

-- The number of the table's column a column of the query is, through CASTs when cast; nil if none.
local function underlying(e, cols, cast)
  while cast and e.kind == "cast" do
    e = e.expr
  end
  if e.kind ~= "column" or e.member then
    return nil
  end
  for i, c in ipairs(cols) do
    if lower(c.name) == lower(e.name) then
      return i
    end
  end
  return nil
end

-- What identifies a row of the view does so in the table (SR 21 r).
local function check_key(session, def, shape, sel, at, base)
  local cols = base.view and planner().view_def(session, at, base).columns or base.columns
  local keys = require("flatql.viewjoin").keys(session, at, base, true)
  if not shape.from then
    local e = sel.columns[1].expr
    local cid = e.kind == "cast" and underlying(e, cols, true)
    for _, key in ipairs(keys) do
      if #key == 1 and key[1] == cid then
        return
      end
    end
    local text = "column 1 of the query of view %s is no CAST of a key of %s, NOT NULL, as %s"
    E.raise("ERROR", text, def.name, base.name, T.make_ref_type(shape.of_type))
  end
  local has = {}
  for _, n in ipairs(shape.from) do
    has[underlying(sel.columns[shape.by_name[lower(n)]].expr, cols) or 0] = true
  end
  for _, key in ipairs(keys) do
    local all = true
    for _, cid in ipairs(key) do
      all = all and has[cid]
    end
    if all then
      return
    end
  end
  local text = "the columns the references of view %s are made of, %s, have no key of %s, NOT NULL"
  E.raise("ERROR", text, def.name, table.concat(shape.from, ", "), base.name)
end

-- The table of a subview is under that of its superview, and what is written through the one is
-- through the other (SR 21 s).
local function check_under(session, def, schema, base, up)
  local _, above = basis_of(session, up, schema)
  local x = base.above and base.above()
  while x and x ~= above do
    x = x.above and x.above()
  end
  if not x then
    E.raise("ERROR", "%s is not under %s, the table of view %s", base.name, above.name, up.name)
  end
  local analyze = require("flatql.viewwrite").analyze
  local theirs = analyze(session, schema, up, true)
  if not theirs then
    return
  end
  local own = analyze(session, schema, def, true)
  if not own then
    E.raise("ERROR", "view %s is updatable, its subview %s is not", up.name, def.name)
  end
  ---@cast own table
  for i, c in ipairs(theirs.cols) do
    local j = own.by_name[lower(theirs.names[i])]
    if c.base and lower(own.cols[j].base or "") ~= lower(c.base) then
      local text = 'column "%s" of view %s is not column %s of %s, as in view %s'
      E.raise("ERROR", text, theirs.names[i], def.name, c.base, base.name, up.name)
    end
  end
end

---The rules of 11.32 SR 21 for a view of a type just made.
---@param session table
---@param schema string the session's name of its database
---@param d table
---@param sc string
---@param s table the parser's
function M.check(session, schema, d, sc, s)
  local def = d.catalog:def(sc, s.name)
  local dom = d.catalog:domain(sc, s.of.type)
  if not dom and require("flatql.domain").of_cast(session, s.of.type) then
    E.raise("ERROR", "type %s is not of the database of view %s", s.of.type, s.name)
  elseif not dom then
    E.raise("ERROR", 'type "%s" does not exist', s.of.type)
  elseif not dom.structured then
    E.raise("ERROR", "type %s is no structured type", dom.name)
  end
  ---@cast dom table
  local up
  if s.of.under then
    up = require("flatql.subtable").above(session, s, d, sc, dom)
  elseif not s.ref then
    E.raise("ERROR", "view %s, of a type, needs REF IS: a self-referencing column", s.name)
  end
  local shape = M.shape(def)
  local way = s.ref and s.ref.generation
  if shape.generation == "SYSTEM GENERATED" or way == "SYSTEM GENERATED" then
    local text = "the references of view %s cannot be SYSTEM GENERATED"
    E.raise("ERROR", text, s.name)
  elseif way and way ~= shape.generation then
    local what = "the references to type %s are %s, not %s"
    E.raise("ERROR", what, dom.name, shape.generation, way)
  end
  for _, c in ipairs(shape.columns) do
    if c ~= shape.columns[1] and T.ref_type(c.type) then
      require("flatql.reference").check(session, c.type, schema)
    end
  end
  local sel = original(session, def, schema, shape)
  local _, at, base = basis(session, def, sel)
  local plan = planner().view_plan(session, schema, def, function()
    return T.NULL
  end, true)
  if plan.agg then
    E.raise("ERROR", "the query of view %s, of a type, %s", s.name, "has no aggregate functions")
  end
  check_key(session, def, shape, sel, at, base)
  if up then
    check_under(session, def, schema, base, up)
  end
end

return M
