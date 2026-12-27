-- Which collation compares texts (the standard's 9075-2 9.15, as PostgreSQL's parse_collate.c
-- applies it): one written with COLLATE, else the session's (SET COLLATION), in the statements
-- given directly, else a column's declared one, else a data type's own order, else CHAR(n)'s,
-- else BINARY. Two of the same rank that order differently are an error, whichever is on the
-- left (SQLite takes the left one's).
--
-- The operands are the planner's compiled expressions: coll the collation (nil: none), explicit
-- when COLLATE gave it. A collation is { name, compare, key }, name what its order is (realm.lua):
-- one of CREATE COLLATION's (flatql.collations: a built-in or an extension's, its source, with
-- or without padding) has its source's, or "pad:" before it, and its own row (row); indexes and
-- comparisons know the order only.
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local NULL, lower = T.NULL, catalog.lower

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

-- A collation's name as an error tells it.
local function label(c)
  return c.row and tostring(c.row[2]) or c.name
end

-- The collation of a value made of columns of different ones (a UNION ALL's column): no
-- comparison can tell which to use, unless it has a COLLATE. text: what the two are.
local function undetermined(a, b)
  local function fail()
    E.raise("ERROR", "could not determine which collation to use for string comparison")
  end
  return { name = a.name, compare = fail, key = fail, conflict = { label(a), label(b) } }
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
    mismatch("explicit", label(l.coll), label(r.coll))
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

-- Names ---------------------------------------------------------------------------------

local padded = setmetatable({}, { __mode = "k" })

---A collation whose order takes no notice of spaces at the end.
---@param base table
---@return table
function M.padded(base)
  local c = padded[base]
  if not c then
    local function strip(s)
      return (s:gsub(" +$", ""))
    end
    c = {
      name = "pad:" .. base.name:lower(),
      compare = function(a, b)
        return base.compare(strip(a), strip(b))
      end,
      key = base.key and function(s)
        return base.key(strip(s))
      end,
    }
    padded[base] = c
  end
  return c
end

-- A user's own, by its row.
local function of_row(realm, row)
  local c = realm:collation(catalog.order_of(row))
  return { name = c.name, compare = c.compare, key = c.key, row = row }
end

---The collation a column or a domain is declared with (catalog.lua: collation, coll_row).
---@param realm table
---@param col table
---@return table?
function M.of_column(realm, col)
  if not col.collation then
    return nil
  end
  return col.coll_row and of_row(realm, col.coll_row) or realm:collation(col.collation)
end

-- The row of flatql.collations a name means, with its unit: of the object's database (home, the
-- session's name of it), then TEMP's; in a statement TEMP's, then the current database's; along
-- the SQL path when there is one (as a type: domain.lua of_cast); or of the database it names.
local function find(session, name, home)
  local dbs = session.dbs
  local function of(sch, n)
    local ok, d, sc = pcall(dbs.unit_of, dbs, sch)
    local row = ok and d.catalog and d.catalog:collation_row(sc, n)
    if row then
      return { d = d, sc = row[1], row = row, schema = dbs:name_of(d, row[1]) }
    end
  end
  local path = home and require("flatql.sqlpath").of(dbs, home) or session.path
  for _, sch in ipairs(path or home and { home, "temp" } or { "temp", dbs.current }) do
    local x = of(sch, name)
    if x then
      return x
    end
  end
  local at, bare = catalog.type_parts(name)
  return at and of(dbs:database(at) or at, bare) or nil
end

---The collation a name written in a statement (or an object of the database home) means; without
---one an error.
---@param session table
---@param name string
---@param home string?
---@return table
function M.resolve(session, name, home)
  local x = session.dbs and find(session, name, home)
  if x then
    return of_row(session.realm, x.row)
  elseif name:find("^pad:") then
    E.raise("ERROR", "no such collation sequence: %s", name)
  end
  return session.realm:collation(name)
end

-- A user's own as an object of the unit d, in its database sc, names it; nil in another unit.
local function named_in(x, d, sc)
  if x.d ~= d then
    return nil
  end
  local name = tostring(x.row[2])
  return d.catalog:collation_row(sc, name) == x.row and name or x.row[1] .. "." .. name
end

---Whether a database has a user's own.
---@param session table
---@return boolean
function M.any(session)
  local dbs = session.dbs
  local found = dbs.catalog ~= nil and dbs.catalog.rows.collations[1] ~= nil
  for _, a in ipairs(dbs.attached) do
    found = found or a.dbs.catalog ~= nil and a.dbs.catalog.rows.collations[1] ~= nil
  end
  return found
end

---The database to write before a name in the text of an object of the database own (sqlpath.lua):
---nil when it is found from there.
---@param session table
---@param name string
---@param own string
---@return string?
function M.bound(session, name, own)
  local x = find(session, name)
  local mine = x and find(session, name, own)
  if x and not (mine and mine.row == x.row) then
    return x.schema
  end
  return nil
end

---The name a column, a domain or an index of a database keeps for one written with COLLATE:
---found from there again, whatever the SQL path is then.
---@param session table
---@param name string
---@param schema string the session's name of the database
---@return string
function M.check(session, name, schema)
  local d, sc = session.dbs:unit_of(schema)
  local x = find(session, name, schema ~= "temp" and schema or nil)
    or session.path and find(session, name)
  if not x then
    M.resolve(session, name) -- no such collation sequence
    return name
  end
  local kept = named_in(x, d, sc)
  if not kept then
    E.raise("ERROR", 'collation "%s" is of another database', name)
  end
  ---@cast kept -nil
  return kept
end

---The session's name of the database a user's own is in, by its row, with its unit.
---@param session table
---@param row table
---@return string
---@return table
function M.home(session, row)
  local dbs = session.dbs
  local units = { dbs }
  for _, a in ipairs(dbs.attached or {}) do
    units[#units + 1] = a.dbs
  end
  for _, d in ipairs(units) do
    for _, r in ipairs(d.catalog and d.catalog.rows.collations or {}) do
      if r == row then
        return dbs:name_of(d, row[1]), d
      end
    end
  end
  return row[1], dbs
end

---The name a column of a database takes for the collation of another column (or of a domain): the
---same one; from another unit, the one it was made from.
---@param session table
---@param of table { coll_name?, collation, coll_row? }
---@param schema string
---@return string
function M.declared(session, of, schema)
  local row = of.coll_row
  if not row then
    return of.coll_name or of.collation
  end
  local d, sc = session.dbs:unit_of(schema)
  local _, unit = M.home(session, row)
  local order = catalog.order_of(row)
  local kept = named_in({ d = unit, row = row }, d, sc)
  if not kept and order:find("^pad:") then
    E.raise("ERROR", 'collation "%s" is of another database', row[2])
  end
  return kept or order
end

---The collation a column made of a query's (CREATE TABLE AS) keeps: a declared one's or COLLATE's,
---not the session's, a data type's own order or CHAR(n)'s.
---@param session table
---@param x table the query's column
---@param schema string
---@return string?
function M.kept(session, x, schema)
  local c = x.coll
  if c and c.session then
    c = x.own_coll
  end
  if
    not c
    or c.conflict
    or c.pad
    or c.name:find("^type:")
    or c.name:lower() == "binary" and not c.row
  then
    return nil
  end
  return M.declared(session, { collation = c.name, coll_row = c.row }, schema)
end

---The name an index of a column takes when it is given none: the column's.
---@param session table
---@param col table
---@param schema string
---@return string
function M.own(session, col, schema)
  return col.coll_row and M.declared(session, col, schema) or T.own_collation(col)
end

---Whether a user's own is of PAD SPACE.
---@param row table of flatql.collations
---@return boolean
function M.pads(row)
  local order = catalog.order_of(row)
  return order == "rtrim" or order:find("^pad:") ~= nil
end

-- The character sets a collation is for that says none: Unicode's.
local UNICODE = { UTF8 = true, SQL_TEXT = true }

-- CREATE COLLATION and DROP COLLATION (F690; 9075-2 11.43, 11.44) ---------------------------

local function writable(session, schema)
  if session.dbs.readonly or session.dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
end

---CREATE COLLATION [IF NOT EXISTS] [db.]c [FOR charset] FROM source [NO PAD | PAD SPACE].
---@param session table
---@param s table
---@return integer
function M.create(session, s)
  local dbs, declare = session.dbs, require("flatql.declare")
  local schema = s.schema and dbs:need_database(s.schema) or dbs.current
  dbs:holds(schema, "collation")
  local d, sc = dbs:unit_of(schema)
  if not d.catalog then
    E.raise("ERROR", "cannot create a collation in database %s", schema)
  end
  writable(session, schema)
  local set = NULL ---@type any
  if s.charset then
    set = select(2, require("flatql.charset").valid(session, s.charset, schema))
    set = (set or UNICODE[require("flatql.charset").named(s.charset).name] == nil) and s.charset
      or NULL
    if set ~= NULL then
      require("flatql.usercharset").known(session, "text CHARACTER SET " .. set, schema)
    end
  end
  local had = s.name:find("^pad:") or pcall(session.realm.collation, session.realm, s.name)
  for _, row in ipairs(d.catalog.rows.collations) do
    had = had or row[1] == sc and lower(tostring(row[2])) == lower(s.name)
  end
  if had and s.if_not_exists then
    declare.notify(session, "notice", 'collation "%s" already exists, skipping', s.name)
    return 0
  elseif had then
    E.raise("ERROR", 'collation "%s" already exists', s.name)
  end
  local from, pad = M.resolve(session, s.source), s.pad
  local source = from.name
  if from.row then
    source = from.row[3]
    if pad == nil and from.row[4] ~= NULL then
      pad = from.row[4]
    end
  elseif source:find("^type:") then
    E.raise("ERROR", "no such collation sequence: %s", s.source)
  end
  if pad == nil then
    pad = NULL
  end
  session.journal:push(
    d.catalog:insert_rows({ { "collations", { sc, s.name, source, pad, set } } })
  )
  declare.collation_created(session, d, sc, lower(source), s.name)
  return 0
end

---What names a user's own in any database's texts (callers.drop's); its columns, domains and
---indexes are not among them: M.release.
---@param session table
---@param x table { d, sc, row }
---@return table[]
function M.uses(session, x)
  local callers, out, seen = require("flatql.callers"), {}, {}
  callers.each_object(session, tostring(x.row[2]), function(o, tree)
    local home, found = o.schema ~= "temp" and o.schema or nil, false
    callers.each_node(tree, function(node)
      for _, name in ipairs({ node.kind == "collate" and node.collation or false, node.collate }) do
        if not found and type(name) == "string" then
          local y = find(session, name, node.home or home)
          found = y ~= nil and y.row == x.row
        end
      end
    end)
    seen[o.row] = seen[o.row] or {} -- (a row may have two texts)
    if found and not seen[o.row][o.label] then
      seen[o.row][o.label], out[#out + 1] = true, o
    end
  end)
  return out
end

---The columns, domains and indexes of a user's own are of the default collation again (11.44 GR 2,
---3), and the indexes made again: never against a UNIQUE, as the default tells more apart.
---@param session table
---@param d table its unit
---@param row table
---@param but string? a database that goes away itself
function M.release(session, d, row, but)
  local cat, tables, dbs = d.catalog, {}, session.dbs
  for _, t in ipairs(cat.rows.tables) do
    local def = t[1] ~= but and (t[3] == "table" or t[3] == "matview") and cat:def(t[1], t[2])
    if def then
      local cid
      for n, col in ipairs(def.columns) do
        cid = cid or col.coll_row == row and n or nil
      end
      for _, ix in ipairs(def.indexes) do
        for _, r in pairs(ix.coll_rows or {}) do
          cid = cid or r == row and 1 or nil
        end
      end
      if cid then
        local schema = dbs:name_of(d, t[1])
        local _, _, st = dbs:find(schema, t[2])
        if st then
          dbs:materialize(st) -- (read before its definition changes)
        end
        tables[#tables + 1] = { schema, t[2], cid }
      end
    end
  end
  local AT = { columns = 9, domains = 4, index_columns = 8 }
  session.journal:push(cat:edit({ "columns", "domains", "index_columns" }, function(t, r)
    local name = r[AT[t]]
    if type(name) ~= "string" or r[1] == but or cat:collation_row(r[1], name) ~= row then
      return nil
    end
    local new = {}
    for k, v in pairs(r) do
      new[k] = v
    end
    new[AT[t]] = t == "index_columns" and "BINARY" or NULL
    return new
  end))
  for _, t in ipairs(tables) do
    require("flatql.syswrite").rebuild(session, t[1], t[2], t[3])
  end
end

---DROP COLLATION [IF EXISTS] [db.]c, ... [RESTRICT | CASCADE]: a view, a trigger, a CHECK, a
---routine that names one keeps it, or goes with it.
---@param session table
---@param s table
---@param run fun(s: table)
---@return integer
function M.drop(session, s, run)
  local declare = require("flatql.declare")
  for _, n in ipairs(s.names) do
    local at = n.schema and session.dbs:need_database(n.schema)
    local x = find(session, at and at .. "." .. n.name or n.name)
    if not x and not n.schema and pcall(session.realm.collation, session.realm, n.name) then
      E.raise("ERROR", "cannot drop collation %s because it is built in", n.name)
    elseif not x and not s.if_exists then
      E.raise("ERROR", 'collation "%s" does not exist', n.name)
    elseif not x then
      declare.notify(session, "notice", 'collation "%s" does not exist, skipping', n.name)
    else
      writable(session, x.schema)
      local deps = M.uses(session, x)
      if #deps > 0 and not s.cascade then
        local what = "cannot drop collation %s because other objects depend on it"
        E.raise("ERROR", what, x.row[2])
      elseif #deps > 0 then
        local what = #deps == 1 and deps[1].label or #deps .. " other objects"
        declare.notify(session, "notice", "drop cascades to %s", what)
        require("flatql.callers").drop(session, function()
          return M.uses(session, x)[1]
        end, run)
      end
      M.release(session, x.d, x.row)
      session.journal:push(x.d.catalog:edit({ "collations" }, function(_, r)
        if r == x.row then
          return false
        end
        return nil
      end))
      M.forget(session, x.row)
    end
  end
  return 0
end

-- The session's collation (F693; 9075-2 19.10) ------------------------------------------

-- A collation's name in a text: an identifier, or one in quotes; its database's before it.
local function read_name(text)
  for _, form in ipairs({ '^(".-")%.(.+)$', '^([^".]+)%.(.+)$' }) do
    local at, name = text:match(form)
    at, name = at and read_name(at), name and read_name(name)
    if at and name then
      return at .. "." .. name
    end
  end
  local quoted = text:match('^"(.+)"$')
  if quoted then
    return not quoted:gsub('""', ""):find('"') and quoted:gsub('""', '"') or nil
  end
  return text:match("^[%a_\128-\255][%w_$\128-\255]*$")
end

---SET COLLATION text, SET NO COLLATION (nil) [FOR charsets] (19.10).
---@param session table
---@param text string?
---@param sets string[]? the character sets' names as written; nil: every one
function M.set(session, text, sets)
  local charset = require("flatql.charset")
  local names = {} -- (strings without a character set are of UTF8 and SQL_TEXT, one here)
  for i, name in ipairs(sets or {}) do
    local x = charset.valid(session, name)
    names[i] = x.name == "SQL_TEXT" and "UTF8" or x.name
  end
  local set
  if text then
    local name = read_name(text)
    local ok, d = pcall(M.resolve, session, name or "")
    if not name or not ok or name:find("^type:") then
      E.raise("ERROR", "invalid collation name: %s", text)
    end
    set = { name = d.name, compare = d.compare, key = d.key, row = d.row, session = true }
    setmetatable(set, {}) -- (no node of a statement: mark)
  end
  if sets then
    -- One for each character set: those not named keep theirs (by[name], or all's).
    local before = session.collation
    local by = {}
    for k, v in pairs(before and before.by or {}) do
      by[k] = v
    end
    for _, name in ipairs(names) do
      by[name] = set or false
    end
    local all = before and (before.by and before.all or not before.by and before) or nil
    set = setmetatable({ by = by, all = all, session = true }, {})
  end
  session.collation = set
  session.dbs.gen = (session.dbs.gen or 0) + 1 -- prepared statements plan again
end

---The session has no collation any more that was dropped (row).
---@param session table
---@param row table
function M.forget(session, row)
  local set = session.collation
  if set and set.row == row then
    M.set(session, nil)
  elseif set and set.by then
    for k, c in pairs(set.by) do
      if c and c.row == row then
        set.by[k] = false
      end
    end
    if set.all and set.all.row == row then
      set.all = nil
    end
    session.dbs.gen = (session.dbs.gen or 0) + 1
  end
end

---The session's collation of an expression, when character sets have one each.
---@param set table
---@param e table
---@param cx table
---@return table?
function M.of_set(set, e, cx)
  local x = T.charsets and require("flatql.charset").of(e, cx)
  local c = set.by[x and x.name ~= "SQL_TEXT" and x.name or "UTF8"]
  if c == nil then
    c = set.all
  end
  return c or nil
end

-- The statements that make an object: what is in them is not the session's.
---@param s table
---@return boolean
function M.keeps(s)
  local k = s.kind or ""
  return k:find("^create_") ~= nil or k:find("^alter_") ~= nil
end
local keeps = M.keeps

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
---parts do not agree on one. A user's own has its database's before it.
---@param session table
---@param x table a compiled expression
---@return any
function M.name(session, x)
  local c = x.coll
  if c and c.session then
    c = x.own_coll
  end
  if c and c.conflict then
    return NULL
  end
  local function quoted(name)
    return name:find("^[%l_][%l%d_$]*$") and name or '"' .. name:gsub('"', '""') .. '"'
  end
  if c and c.row then
    return quoted((M.home(session, c.row))) .. "." .. quoted(tostring(c.row[2]))
  end
  return quoted(not c and "binary" or c.pad and "rtrim" or c.name)
end

return M
