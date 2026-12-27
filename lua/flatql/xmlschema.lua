-- Registered XML schemas (9075-14 4.2.6, 11.6): CREATE XMLSCHEMA and DROP XMLSCHEMA, which are
-- flatql's (how a schema is registered is the implementation's), and which one a statement means.
-- They are the rows of flatql.xmlschemas; what they have is read (xsd.lua) when it is first asked
-- for. A schema imports those of its database registered before it: the first of a namespace is
-- the one its URI means, so that another one never changes what is there already.
--
-- One found is { row, d, sc, schema } or, of those that are always registered, { permanent }.
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local NULL, lower = T.NULL, catalog.lower

local M = {}

-- The schema (information_schema) the permanent ones are in; their names are the usual prefixes.
local HOME = "information_schema"
M.HOME = HOME

local PERMANENT = {
  { name = "xs", uri = "http://www.w3.org/2001/XMLSchema" },
  { name = "xsi", uri = "http://www.w3.org/2001/XMLSchema-instance" },
  { name = "sqlxml", uri = "http://standards.iso.org/iso/9075/2003/sqlxml" },
}
M.PERMANENT = PERMANENT

local function parsed(text)
  return require("flatql.xmlparse").parse(text, {})
end

local function none()
  return nil
end

local function permanent(p)
  if not p.components then
    local text = require("flatql.xsdbuiltin")[p.name]
    p.components = require("flatql.xsd").read(parsed(text), none, true)
  end
  return p.components
end

local read = setmetatable({}, { __mode = "k" }) -- by row

local load -- below

-- What an import or an include in the i-th row (or in one to come) means.
local function known_to(d, sc, i)
  return function(uri, location)
    local rows = d.catalog.rows.xmlschemas
    for k = 1, i - 1 do
      local r = rows[k]
      local at = r[4] ~= NULL and r[4] or nil
      if r[1] == sc and (uri and r[3] == uri or not uri and at == location) then
        return load(d, sc, k)
      end
    end
    for _, p in ipairs(uri and PERMANENT or {}) do
      if p.uri == uri then
        return permanent(p)
      end
    end
    if uri == require("flatql.xmlparse").XML_NS then
      return permanent({ name = "xml" }) -- (xml:lang and the like, known without being registered)
    end
    return nil
  end
end

function load(d, sc, i)
  local row = d.catalog.rows.xmlschemas[i]
  local S = read[row]
  if not S then
    S = require("flatql.xsd").read(parsed(row[5]), known_to(d, sc, i))
    read[row] = S
  end
  return S
end

local function place(d, row)
  for i, r in ipairs(d.catalog.rows.xmlschemas) do
    if r == row then
      return i
    end
  end
end

---What a schema has (xsd.lua's).
---@param x table M.find's
---@return table
function M.components(x)
  if x.permanent then
    return permanent(x.permanent)
  end
  return load(x.d, x.sc, place(x.d, x.row))
end

---The name of a schema and its database's.
---@param x table
---@return string
---@return string
function M.name(x)
  if x.permanent then
    return HOME, x.permanent.name
  end
  return x.schema, x.row[2]
end

---Whether two found are the same schema.
---@param a table
---@param b table
---@return boolean
function M.same(a, b)
  return a.permanent == b.permanent and a.row == b.row
end

local function row_of(cat, sc, ref)
  for _, row in ipairs(cat.rows.xmlschemas) do
    local found
    if ref.uri then
      local at = row[4] ~= NULL and row[4] or ""
      found = row[3] == ref.uri and (not ref.location or ref.location == at)
    else
      found = lower(row[2]) == lower(ref.name)
    end
    if found and row[1] == sc then
      return row
    end
  end
  return nil
end

local function always(ref)
  for _, p in ipairs(PERMANENT) do
    if
      ref.uri and p.uri == ref.uri and not ref.location or ref.name and lower(ref.name) == p.name
    then
      return { permanent = p }
    end
  end
  return nil
end

---The schema a clause means (11.6): by { schema?, name } or by { uri, location? }; in an object of
---the database home, or in a statement. nil without one.
---@param session table
---@param ref table
---@param home string?
---@return table?
function M.find(session, ref, home)
  local dbs = session.dbs
  local function of(sch)
    local ok, d, sc = pcall(dbs.unit_of, dbs, sch)
    local row = ok and d.catalog and row_of(d.catalog, sc, ref)
    return row and { d = d, sc = sc, row = row, schema = sch } or nil
  end
  local only = ref.schema and (dbs:database(ref.schema) or ref.schema)
  local path = only and { only }
    or home and require("flatql.sqlpath").of(dbs, home)
    or not home and session.path
    or home and { home, "temp" }
    or { "temp", dbs.current }
  for _, sch in ipairs(path) do
    local x = of(sch)
    if x then
      return x
    end
  end
  return (not only or only == HOME) and always(ref) or nil
end

---The same for the type of what is declared in a database (a column, a domain, an attribute): of
---that database, of main too for TEMP's.
---@param cat table
---@param sc string the database's name in it
---@param ref table
---@return table?
function M.within(cat, sc, ref)
  local at = ref.schema
  for _, sch in ipairs({ at and lower(at) or sc, not at and sc == "temp" and "main" or nil }) do
    local row = row_of(cat, sch, ref)
    if row then
      return { d = { catalog = cat }, sc = sch, row = row, schema = sch }
    end
  end
  return (not at or lower(at) == HOME) and always(ref) or nil
end

---The same; an error without one.
---@param session table
---@param ref table
---@param home string?
---@return table
function M.need(session, ref, home)
  return M.find(session, ref, home) or M.missing(ref)
end

---The error of a clause that means no schema.
---@param ref table
---@return table never
function M.missing(ref)
  if ref.uri then
    local at = ref.location and (' at "%s"'):format(ref.location) or ""
    E.raise("ERROR", 'no XML schema of the namespace "%s"%s is registered', ref.uri, at)
  end
  E.raise("ERROR", 'XML schema "%s" does not exist', ref.name)
  return {}
end

-- XML(DOCUMENT(XMLSCHEMA ...)) and XML(CONTENT(XMLSCHEMA ...)) (6.1) ----------------------------
--
-- Such a type is, wherever a domain may be, one without a name of its own: XML(DOCUMENT(ANY)) or
-- XML(CONTENT(ANY)) whose values are valid by the schema (domain.lua check). Its name is written
-- by M.modifier alone, so that M.type_of reads that only.

local function literal(s)
  return "'" .. s:gsub("'", "''") .. "'"
end

---The modifier of such a type as its name has it.
---@param what string DOCUMENT or CONTENT
---@param a table the clause (parsexml.lua)
---@return string
function M.modifier(what, a)
  local quote = catalog.quote_name
  local out = { "XMLSCHEMA" }
  if a.uri then
    out[2] = a.uri == "" and "NO NAMESPACE" or "URI " .. literal(a.uri)
    out[3] = a.location and "LOCATION " .. literal(a.location) or nil
  else
    out[2] = "ID " .. (a.schema and quote(a.schema) .. "." or "") .. quote(a.name)
  end
  if a.namespace then
    out[#out + 1] = a.namespace == "" and "NO NAMESPACE" or "NAMESPACE " .. literal(a.namespace)
  end
  if a.element then
    out[#out + 1] = "ELEMENT " .. quote(a.element)
  end
  return what .. "(" .. table.concat(out, " ") .. ")"
end

local types = {} -- by name, false: another type

---What the name of such a type says: { what, ref } (ref the clause); nil for another type.
---@param name any
---@return table?
function M.type_of(name)
  if type(name) ~= "string" then
    return nil
  end
  local ty = types[name]
  if ty == nil then
    local what, rest = name:match("^[xX][mM][lL]%((%a+)%(XMLSCHEMA (.*)%)%)$")
    ty = false
    if what then
      local i, ref = 1, {}
      local function quoted(q) -- a text in quotes, or a name without
        local out = {}
        if rest:sub(i, i) ~= q then
          local word = rest:match("^[^%s.]+", i)
          i = i + #word
          return word
        end
        repeat
          local e = rest:find(q, i + 1, true) --[[@as integer]]
          out[#out + 1] = rest:sub(i + 1, e - 1)
          i = e + 1
        until rest:sub(i, i) ~= q
        return table.concat(out, q)
      end
      while i <= #rest do
        local word, after = rest:match("^%s*(%u+)%s*()", i)
        i = after
        if word == "ID" then
          ref.name = quoted('"')
          if rest:sub(i, i) == "." then
            i = i + 1
            ref.schema, ref.name = ref.name, quoted('"')
          end
        elseif word == "ELEMENT" then
          ref.element = quoted('"')
        elseif word == "NO" then
          i = i + #"NAMESPACE"
          ref[(ref.name or ref.uri) and "namespace" or "uri"] = ""
        else
          ref[word:lower()] = quoted("'")
        end
      end
      ty = { what = what:lower(), ref = ref }
    end
    types[name] = ty
  end
  return ty or nil
end

---Whether the name of a type has that of such a type in it.
---@param name any
---@return boolean
function M.in_type(name)
  return type(name) == "string" and name:find("(XMLSCHEMA ", 1, true) ~= nil
end

---Such a type as Catalog:domain gives a domain; nil for another. find: the schema its clause means.
---@param name string
---@param schema string
---@param find fun(ref: table): table?
---@return table?
function M.domain(name, schema, find)
  local ty = M.type_of(name)
  return ty
      and {
        schema = schema,
        name = name,
        base = "XML(" .. ty.what:upper() .. "(ANY))",
        notnull = false,
        checks = {},
        unnamed = true,
        checked = true,
        xmlschema = { name = name, what = ty.what, ref = ty.ref, found = find(ty.ref) },
      }
    or nil
end

-- fn(ref) for each such type in a type; whether one gave true.
local function each_ref(typename, fn)
  return M.in_type(typename)
    and require("flatql.domain").mentions(typename, function(t)
      local ty = M.type_of(t)
      return ty and fn(ty.ref) or false
    end)
end

---An error when a type names a schema that is none, or one of another database than schema, that of
---what is declared with it; or an element the schema does not declare.
---@param session table
---@param typename any
---@param schema string?
function M.known(session, typename, schema)
  each_ref(typename, function(ref)
    local x = M.need(session, ref, schema)
    if schema then
      local d, sc = session.dbs:unit_of(schema)
      local mine = d.catalog and M.within(d.catalog, sc, ref)
      if not mine then
        E.raise("ERROR", 'XML schema "%s" is of another database', ref.name or ref.uri)
      end
      x = mine --[[@as table]]
    end
    require("flatql.xmlvalid").of_type({ what = "content", ref = ref, found = x })
  end)
end

---A type whose schemas have the databases M.bound tells before their names; nil when none has.
---@param session table
---@param typename string
---@param own string
---@return string?
function M.bound_type(session, typename, own)
  local any = false
  local name = M.in_type(typename)
    and require("flatql.domain").retyped(typename, function(t)
      local ty = M.type_of(t)
      local at = ty and M.bound(session, ty.ref, own)
      if not (ty and at) then
        return nil
      end
      any = true
      local ref = setmetatable({ schema = at }, { __index = ty.ref })
      return "XML(" .. M.modifier(ty.what:upper(), ref) .. ")"
    end)
  return any and name or nil
end

-- CREATE XMLSCHEMA, DROP XMLSCHEMA ---------------------------------------------------------------

local function writable(session, schema)
  if session.dbs.readonly or session.dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
end

---CREATE XMLSCHEMA [IF NOT EXISTS] [db.]x [LOCATION 'uri'] AS 'text'.
---@param session table
---@param s table
---@return integer
function M.create(session, s)
  local dbs, declare = session.dbs, require("flatql.declare")
  local schema = s.schema and dbs:need_database(s.schema) or dbs.current
  dbs:holds(schema, "registered XML schema")
  local d, sc = dbs:unit_of(schema)
  if not d.catalog then
    E.raise("ERROR", "cannot create an XML schema in database %s", schema)
  end
  writable(session, schema)
  local rows = d.catalog.rows.xmlschemas
  for _, row in ipairs(rows) do
    if row[1] == sc and lower(row[2]) == lower(s.name) then
      if s.if_not_exists then
        declare.notify(session, "notice", 'XML schema "%s" already exists, skipping', s.name)
        return 0
      end
      E.raise("ERROR", 'XML schema "%s" already exists', s.name)
    end
  end
  local ok, doc = pcall(parsed, s.text)
  if not ok then
    local e = doc --[[@as any]]
    E.raise("ERROR", "invalid XML schema: %s", type(e) == "table" and e.message or tostring(e))
  end
  local valid, why = require("flatql.xsdcheck").validate(permanent(PERMANENT[1]), doc)
  if not valid then
    E.raise("ERROR", "invalid XML schema: %s", why)
  end
  local S = require("flatql.xsd").read(doc, known_to(d, sc, #rows + 1))
  local row = { sc, s.name, S.target, s.location or NULL, s.text }
  session.journal:push(d.catalog:insert_rows({ { "xmlschemas", row } }))
  return 0
end

---A type of a column of the database sc of a catalog as LIKE declares it in its database into, or
---(nil) in another directory, where it has no schema; nil when it stays as it is.
---@param cat table
---@param sc string
---@param typename string
---@param into string?
---@return string?
function M.liked(cat, sc, typename, into)
  local ty = M.type_of(typename)
  local x = ty and M.within(cat, sc, ty.ref)
  if not ty or not x or x.permanent then
    return nil
  elseif not into then
    return "XML(" .. ty.what:upper() .. ")"
  end
  local mine = M.within(cat, into, ty.ref)
  if mine and mine.row == x.row then
    return nil
  end
  local ref = { schema = x.sc, name = x.row[2] }
  ref.namespace, ref.element = ty.ref.namespace, ty.ref.element
  return "XML(" .. M.modifier(ty.what:upper(), ref) .. ")"
end

---The database to write before a schema's name in the text of an object of the database own
---(sqlpath.lua): nil when it is found from there.
---@param session table
---@param ref table
---@param own string
---@return string?
function M.bound(session, ref, own)
  local x = ref.name and not ref.schema and M.find(session, ref)
  local mine = x and M.find(session, ref, own)
  if x and not x.permanent and not (mine and M.same(mine, x)) then
    return x.schema
  end
  return nil
end

-- Whether a node of an object's text names the schema x: by ACCORDING TO XMLSCHEMA, or in a type.
local function names(session, node, home, x)
  local function is(ref)
    local y = M.find(session, ref, node.home or home)
    return y ~= nil and M.same(x, y)
  end
  local a = node.kind == "call" and node.std and type(node.opts) == "table" and node.opts.according
  if a and is(a) then
    return true
  end
  for at, field in pairs(require("flatql.domain").NAMES) do
    if node[at] and each_ref(node[field], is) then
      return true
    end
  end
  return false
end

---What a catalog has declared with a type: columns, domains and types, by add.
---@param cat table
---@param is fun(sc: string, typename: string): boolean? whether a type is it or has it in it
---@param add fun(row: table, label: string, drop: table)
function M.declared_with(cat, is, add)
  for _, c in ipairs(cat.rows.columns) do
    if is(c[1], c[5]) and not (cat:def(c[1], c[2]) or {}).of_type then
      local drop = { kind = "alter_table", action = "drop_column", table = c[2], column = c[4] }
      add(c, "column " .. c[4] .. " of table " .. c[2], drop)
    end
  end
  for _, r in ipairs(cat.rows.domains) do
    if is(r[1], r[3]) then
      add(r, "type " .. r[2], { kind = "drop_domain", names = { { name = r[2] } } })
    end
  end
  for _, r in ipairs(cat.rows.types) do
    local list = require("flatql.method").types_of(r)
    list[#list + 1] = r[3] ~= NULL and r[3] or nil
    for _, a in ipairs(require("flatql.structured").attributes(r) or {}) do
      list[#list + 1] = a.type
    end
    for _, t in ipairs(list) do
      if is(r[1], t) then
        add(r, "type " .. r[2], { kind = "drop_type", names = { { name = r[2] } }, cascade = true })
        break
      end
    end
  end
end

---What needs a schema (callers.drop's): the schemas that import it, what validates by it and what
---is declared with a type of it; not what names none (it takes the one there is).
---@param session table
---@param x table { d, sc, row }
---@return table[]
function M.uses(session, x)
  local out, seen, callers = {}, {}, require("flatql.callers")
  local S = M.components(x)
  for i, row in ipairs(x.d.catalog.rows.xmlschemas) do
    if row ~= x.row and row[1] == x.sc then
      for _, other in ipairs(load(x.d, x.sc, i).uses) do
        if other == S then
          out[#out + 1] = {
            row = row,
            label = "XML schema " .. row[2],
            schema = session.dbs:name_of(x.d, row[1]),
            unit = x.d,
            drop = { kind = "drop_xmlschema", names = { { name = row[2] } } },
          }
          break
        end
      end
    end
  end
  local cat = x.d.catalog
  M.declared_with(cat, function(sc, typename)
    return each_ref(typename, function(ref)
      local y = M.within(cat, sc, ref)
      return y ~= nil and M.same(x, y)
    end)
  end, function(row, label, drop)
    local schema = session.dbs:name_of(x.d, row[1])
    drop.schema = drop.kind == "alter_table" and schema or nil
    out[#out + 1] = { unit = x.d, row = row, schema = schema, label = label, drop = drop }
  end)
  callers.each_object(session, { "xmlschema" }, function(o, tree)
    local home, found = o.schema ~= "temp" and o.schema or nil, false
    callers.each_node(tree, function(node)
      found = found or names(session, node, home, x)
    end)
    seen[o.row] = seen[o.row] or {} -- (a row may have two texts)
    if found and not seen[o.row][o.label] then
      seen[o.row][o.label], out[#out + 1] = true, o
    end
  end)
  return out
end

---DROP XMLSCHEMA [IF EXISTS] [db.]x, ... [RESTRICT | CASCADE].
---@param session table
---@param s table
---@param run fun(s: table)
---@return integer
function M.drop(session, s, run)
  local declare = require("flatql.declare")
  local found = {}
  for i, n in ipairs(s.names) do
    local at = n.schema and session.dbs:need_database(n.schema)
    found[i] = M.find(session, { schema = at or nil, name = n.name }) or false
  end
  for i, n in ipairs(s.names) do
    local x = found[i]
    if x and x.row and not place(x.d, x.row) then
      x = nil -- (it went with one before it)
    elseif x and x.permanent then
      E.raise("ERROR", "cannot drop XML schema %s because it is always registered", n.name)
    elseif not x and not s.if_exists then
      E.raise("ERROR", 'XML schema "%s" does not exist', n.name)
    elseif not x then
      declare.notify(session, "notice", 'XML schema "%s" does not exist, skipping', n.name)
    else
      writable(session, x.schema)
      local deps = M.uses(session, x)
      if #deps > 0 and not s.cascade then
        local what = "cannot drop XML schema %s because other objects depend on it"
        E.raise("ERROR", what, x.row[2])
      elseif #deps > 0 then
        local what = #deps == 1 and deps[1].label or #deps .. " other objects"
        declare.notify(session, "notice", "drop cascades to %s", what)
        require("flatql.callers").drop(session, function()
          return M.uses(session, x)[1]
        end, run)
      end
      session.journal:push(x.d.catalog:edit({ "xmlschemas" }, function(_, r)
        if r == x.row then
          return false
        end
        return nil
      end))
    end
  end
  return 0
end

-- INFORMATION_SCHEMA (9075-14 20.12 to 20.14) -----------------------------------------------------

---What the views tell of a schema: { target, open, namespaces = { { uri, open, elements = { { name,
---open } } } } }, open what is non-deterministic, all in the order of the names.
---@param S table
---@return table
function M.described(S)
  local xsd = require("flatql.xsd")
  if S.described then
    return S.described
  end
  local by, out = {}, { target = S.target, namespaces = {} }
  for uri in pairs(S.namespaces) do
    by[uri] = { uri = uri, elements = {} }
    table.insert(out.namespaces, by[uri])
  end
  for _, decl in pairs(S.elements) do
    local ns, open = by[decl.uri], xsd.is_open(decl)
    table.insert(ns.elements, { name = decl.name, open = open })
    ns.open, out.open = ns.open or open, out.open or open
  end
  table.sort(out.namespaces, function(a, b)
    return a.uri < b.uri
  end)
  for _, ns in ipairs(out.namespaces) do
    table.sort(ns.elements, function(a, b)
      return a.name < b.name
    end)
  end
  S.described = out
  return out
end

return M
