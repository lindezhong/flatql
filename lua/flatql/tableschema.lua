-- A table's structure as JSON Schema, and back: what a JSON or YAML file with $schema says of
-- its own rows (doc/schema-and-types.md, "A table's schema in its file"). Trees are
-- jsonvalue.lua's.
--
--   of_def    a definition (Catalog:def) and its comments -> the schema: { type, description,
--             properties = { rows = { type, items } } }, without $schema and the rows
--   to_def    a schema -> a definition, as Catalog:def gives one: its columns, keys and CHECKs
--             go through a catalog of their own (Catalog:add_table)
--   members   a definition -> what a file with a schema is to say of it, keeping what the file has
--             that is not the structure's (storage.describe writes it)
--   resolve   the schema that describes a file's rows: its own, or the one $schema names
--
-- What JSON Schema cannot say is in keys that start with x-: x-sql-type wherever the rest would
-- not give the declared type back (x-base-type: what it is without its domain or its
-- extension), x-default, x-primary-key, x-unique, x-check, x-collate, x-generated.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local jsonvalue = require("flatql.jsonvalue")

local lower = string.lower

-- Trees -------------------------------------------------------------------------------

local function str(s)
  return { t = "s", v = s }
end

local function object()
  return { t = "o", keys = {}, map = {} }
end

local function set(node, key, value)
  if value then
    if not node.map[key] then
      node.keys[#node.keys + 1] = key
    end
    node.map[key] = value
  end
  return node
end

local function array(list)
  local out = { t = "a", n = #list }
  for i, v in ipairs(list) do
    out[i] = v
  end
  return out
end

local function strings(list)
  local out = {}
  for i, s in ipairs(list) do
    out[i] = str(s)
  end
  return array(out)
end

-- A member of an object; nil when node is none or has none (of the kind t).
local function get(node, key, t)
  local v = node and node.t == "o" and node.map[key] or nil
  return v and (not t or v.t == t) and v or nil
end

-- A list of strings, or nil.
local function names_of(node)
  if not node or node.t ~= "a" or node.n == 0 then
    return nil
  end
  local out = {}
  for i = 1, node.n do
    if node[i].t ~= "s" then
      return nil
    end
    out[i] = node[i].v
  end
  return out
end

-- Types -------------------------------------------------------------------------------

local JSON_TYPES = {
  INTEGER = "integer",
  REAL = "number",
  DECIMAL = "number",
  DECFLOAT = "number",
  TEXT = "string",
  BOOLEAN = "boolean",
  BLOB = "string",
  DATE = "string",
  TIME = "string",
  TIMETZ = "string",
  TIMESTAMP = "string",
  TIMESTAMPTZ = "string",
  INTERVAL = "string",
}
local ALL_TYPES = { "string", "number", "boolean", "object", "array" }

-- A length a type limits its text to: VARCHAR(n), CHAR(n) and their other names.
local function length_of(typename)
  local name, n = typename:upper():match("^([%a ]+)%(%s*(%d+)%s*%)$")
  return name and name:find("CHAR", 1, true) and not name:find("BINARY") and n or nil
end

-- What JSON Schema says of a type: a node of its own, type a string (nil: anything).
local function node_of(typename, affinity)
  local node = object()
  if affinity == "ARRAY" or affinity == "MULTISET" then
    set(node, "type", str("array"))
    local of = T.collection_type(typename)
    if of then
      set(node, "items", M.type_node(of, nil, T.affinity(of), true))
    end
  elseif affinity == "ROW" or affinity == "OBJECT" then
    set(node, "type", str("object"))
    local row = T.row_type(typename)
    if row then
      local fields = object()
      for i, name in ipairs(row.names) do
        set(fields, name, M.type_node(row.types[i], nil, T.affinity(row.types[i]), true))
      end
      set(node, "properties", fields)
    end
  elseif affinity == "XML" then
    set(node, "type", not typename:upper():find("SEQUENCE", 1, true) and str("string"))
  elseif JSON_TYPES[affinity] then
    set(node, "type", str(JSON_TYPES[affinity]))
    if affinity == "TEXT" then
      local n = length_of(typename)
      set(node, "maxLength", n and { t = "n", v = n })
    elseif affinity == "BLOB" then
      set(node, "contentEncoding", str("base64"))
    elseif affinity == "DATE" or affinity == "TIMESTAMPTZ" then
      set(node, "format", str(affinity == "DATE" and "date" or "date-time"))
    end
  end
  return node
end

-- Whether a node's type list has "null", and the other names as a set with their number.
local function types_in(node)
  local t = get(node, "type")
  local list = t and (t.t == "s" and { t.v } or names_of(t)) or {}
  local out, n, null = {}, 0, false
  for _, name in ipairs(list) do
    if name == "null" then
      null = true
    elseif not out[name] then
      out[name], n = true, n + 1
    end
  end
  return out, n, null
end

-- What the JSON Schema words of a node say, in SQL: a type; "" for any value (no type); nil
-- when they are of a kind that is not mapped (the values tell).
local function plain_type(node)
  if node.t ~= "o" then
    return nil
  end
  local has, n = types_in(node)
  if n == 0 then
    for _, k in ipairs({ "$ref", "anyOf", "oneOf", "allOf", "enum", "const", "if", "not", "type" }) do
      if node.map[k] then
        return nil
      end
    end
    return ""
  elseif n == 2 and has.integer and has.number then
    return "REAL"
  elseif has.object and (n == 1 or n == 2 and has.array) or n == 1 and has.array then
    return "JSON"
  elseif n > 1 then
    return "ANY"
  elseif has.integer then
    return "INTEGER"
  elseif has.number then
    return "REAL"
  elseif has.boolean then
    return "BOOLEAN"
  elseif not has.string then
    return nil
  end
  local encoding, format = get(node, "contentEncoding", "s"), get(node, "format", "s")
  local max = get(node, "maxLength", "n")
  if encoding and encoding.v == "base64" then
    return "BLOB"
  elseif format and format.v == "date" then
    return "DATE"
  elseif format and format.v == "date-time" then
    return "TIMESTAMPTZ"
  elseif max and max.v:find("^[1-9]%d*$") then
    return "VARCHAR(" .. max.v .. ")"
  end
  return "TEXT"
end

---The schema of a type's values: base, what it is without its domain (nil: typename itself).
---@param typename string?
---@param base string?
---@param affinity string
---@param nullable boolean
---@return table node
function M.type_node(typename, base, affinity, nullable)
  local node = node_of(base or typename or "", affinity)
  -- (=OBJECT 1: how a structured type is known to a session alone, inside another type.)
  local known = (typename or ""):find("=OBJECT", 1, true)
  if not known and (typename or ""):upper() ~= plain_type(node) then
    set(node, "x-sql-type", str(typename or "ANY"))
  end
  if base and lower(base) ~= lower(typename or "") then
    set(node, "x-base-type", str((base:gsub("=OBJECT %d+", "JSON"))))
  end
  local t = get(node, "type", "s")
  if t and nullable then
    node.map.type = strings({ t.v, "null" })
  elseif not t and not nullable then
    table.insert(node.keys, 1, "type")
    node.map.type = strings(ALL_TYPES)
  end
  return node
end

-- Pieces of SQL ------------------------------------------------------------------------

-- One column's definition parsed (the text after its name): the column, and the CHECKs; nil
-- when it is not one column's alone.
---@param text string
---@return table? column
---@return table checks
local function column_of(text)
  local ok, list = pcall(require("flatql.parser").parse, "CREATE TABLE t (c " .. text .. "\n)")
  local s = ok and list[1]
  if not s or list[2] or s.kind ~= "create_table" or #s.columns ~= 1 then
    return nil, {}
  elseif s.primary_key or s.unique[1] or s.as_select or s.foreign_keys and s.foreign_keys[1] then
    return nil, {}
  end
  return s.columns[1], s.checks or {}
end

-- A type as SQL reads it: its name as the parser writes it; nil when text is no type.
local function type_name(text)
  local c, checks = column_of(text)
  if c and c.type and not (checks[1] or c.notnull or c.default_sql or c.generated) then
    return not (c.collate or c.identity or c.autoincrement) and c.type or nil
  end
  return nil
end

-- A DEFAULT's SQL as the parser keeps it, bare or in parentheses; nil when it is none.
local function default_sql(text)
  for _, form in ipairs({ text, "(" .. text .. ")" }) do
    local c, checks = column_of("DEFAULT " .. form)
    if c and c.default_sql and not (checks[1] or c.notnull or c.collate or c.generated) then
      return c.default_sql
    end
  end
  return nil
end

-- A constant of JSON as SQL: a string, a number, true, false, null, or JSON's own text.
local function constant_sql(node)
  if node.t == "n" then
    return node.v
  elseif node.t == "b" then
    return node.v and "true" or "false"
  elseif node.t == "z" then
    return "NULL"
  end
  local s = node.t == "s" and node.v or jsonvalue.encode(node, true)
  return "'" .. s:gsub("'", "''") .. "'"
end

-- A DEFAULT as a constant of JSON, where the column's type takes it as it is; nil: x-default.
local function constant_of(sql, affinity)
  local out
  local bare = lower(sql)
  if bare == "null" then
    return { t = "z" }
  elseif bare == "true" or bare == "false" then
    out = affinity == "BOOLEAN" and { t = "b", v = bare == "true" }
  elseif sql:find("^%-?%d") then
    local tree = jsonvalue.parse(sql, true)
    local whole = not sql:find("[^%d%-]")
    local t = affinity == "INTEGER" and whole or JSON_TYPES[affinity] == "number"
    out = t and tree and tree.t == "n" and tree
  elseif sql:find("^'") and JSON_TYPES[affinity] == "string" and affinity ~= "BLOB" then
    local s = sql:sub(2, -2):gsub("''", "'")
    out = str(s)
  end
  local same = out and constant_sql(out) == (affinity == "BOOLEAN" and bare or sql)
  return same and out or nil
end

-- A definition as a schema -----------------------------------------------------------------

-- A column's schema, and whether its key is always there. A domain's NOT NULL, DEFAULT and
-- COLLATE are its columns'; said (to_def): what the schema a column was read from had itself,
-- when it is that which is asked.
local function column_node(col, comment)
  local dom = col.domain
  local base = dom and dom.base or nil
  local affinity = col.affinity
  if dom and dom.structured then
    base = "JSON"
  elseif col.xtype then
    base = col.xtype.affinity or "ANY"
  end
  local pk = (col.pk or 0) > 0
  local said = col.said
  local notnull = pk or col.notnull or not said and dom and dom.notnull or false
  local node = M.type_node(col.type, base, affinity, not notnull)
  if said and said.base then
    set(node, "x-base-type", str(said.base))
  end
  set(node, "description", comment and str(comment))
  local sql = col.default_sql or not said and dom and dom.default
  if sql then
    local const = constant_of(sql, affinity)
    set(node, const and "default" or "x-default", const or str(sql))
  end
  if said then
    set(node, "x-collate", said.collate and str(said.collate))
  elseif col.collation and col.collation ~= "type:char" then
    set(node, "x-collate", str(col.coll_name or col.collation))
  end
  if col.generated then
    local text = "(" .. col.generated.sql .. ")" .. (col.generated.stored and " STORED" or "")
    set(node, "x-generated", str(text))
  end
  local always = notnull and not (sql or col.generated)
  return node, always
end

---The schema of a table. comments: { table?, columns = { [name in lowercase] = text } }.
---@param def table
---@param comments table?
---@return table tree
function M.of_def(def, comments)
  comments = comments or { columns = {} }
  local properties, required = object(), {}
  for _, col in ipairs(def.columns) do
    if not col.hidden then
      local node, always = column_node(col, comments.columns[lower(col.name)])
      set(properties, col.name, node)
      if always then
        required[#required + 1] = col.name
      end
    end
  end
  local items = object()
  set(items, "type", str("object"))
  set(items, "properties", properties)
  set(items, "required", required[1] and strings(required))
  local unique = {}
  for _, ix in ipairs(def.indexes or {}) do
    local cols = {}
    for i, cid in ipairs(ix.cols) do
      cols[i] = cid and def.columns[cid].name
    end
    if ix.origin == "pk" then
      set(items, "x-primary-key", strings(cols))
    elseif ix.origin == "u" and not ix.period_name then
      unique[#unique + 1] = strings(cols)
    end
  end
  set(items, "x-unique", unique[1] and array(unique))
  local checks = {}
  for _, c in ipairs(def.checks or {}) do
    if c.enforced and not c.period then
      checks[#checks + 1] = c.sql
    end
  end
  set(items, "x-check", checks[1] and strings(checks))
  local rows = set(set(object(), "type", str("array")), "items", items)
  local tree = set(object(), "type", str("object"))
  set(tree, "description", comments.table and str(comments.table))
  return set(tree, "properties", set(object(), "rows", rows))
end

-- A schema as a definition ------------------------------------------------------------------

---What a schema says of a record: properties.rows.items, when it lists columns; else nil.
---@param tree table?
---@return table?
function M.items(tree)
  local rows = get(get(tree, "properties", "o"), "rows", "o")
  local items = get(rows, "items", "o")
  local properties = get(items, "properties", "o")
  return properties and properties.keys[1] and items or nil
end

-- The system tables a definition is made of: the others are the database's (its domains).
local OWN = { "tables", "columns", "indexes", "index_columns", "constraints", "periods" }
OWN[#OWN + 1] = "comments"

---A definition from a table as CREATE TABLE's parser gives it, by a catalog of its own; for what a
---file says of its table. o: { schema, name, cat (the database's), file, format }; infer: { [i] =
---true }, the columns whose values tell their type.
---@param s table
---@param o table
---@param infer table<integer, boolean?>
---@param comments table
---@return table def
function M.define(s, o, infer, comments)
  local catalog = require("flatql.catalog")
  local rows = {}
  for t, list in pairs(o.cat.rows) do
    rows[t] = list
  end
  for _, t in ipairs(OWN) do
    rows[t] = {}
  end
  local own = catalog.new(rows)
  own.types = o.cat.types
  local ok, err = pcall(own.add_table, own, o.schema, s, o.format)
  if not ok then
    E.raise_at(
      "CORRUPT",
      { file = o.file },
      "%s",
      E.is(err) and (err --[[@as flatql.Error]]).message or tostring(err)
    )
  end
  local def = assert(own:def(o.schema, o.name))
  def.described, def.comments = true, comments
  for i in pairs(infer) do
    def.columns[i].infer = true
  end
  return def
end

---The definition a schema gives the table name of the database schema; nil when it describes
---no columns. cat: the database's catalog; opts: { file (its errors name it), collation =
---function(name): whether there is such a collation }. A column whose schema is not mapped has
---`infer`: its values tell its type.
---@param tree table
---@param schema string
---@param name string
---@param cat table
---@param opts table
---@return table? def, table? said what each column's schema had that a domain has too
function M.to_def(tree, schema, name, cat, opts)
  local items = M.items(tree)
  if not items then
    return nil
  end
  local function fail(...)
    E.raise_at("CORRUPT", { file = opts.file }, ...)
  end
  local required, keyed = {}, {}
  for _, k in ipairs(names_of(get(items, "required")) or {}) do
    required[k] = true
  end
  local key = get(items, "x-primary-key")
  local pk = key and (names_of(key) or fail("x-primary-key is not a list of columns"))
  for _, k in ipairs(pk or {}) do
    keyed[lower(k)] = true
  end

  -- x-sql-type while its domain or its extension is there, else x-base-type; else JSON's.
  local function sql_type(node, col)
    local own, base = get(node, "x-sql-type", "s"), get(node, "x-base-type", "s")
    if own and base and not cat:domain(schema, own.v) then
      own = cat.types and cat.types.resolve(own.v) and own or base
    end
    if not own then
      return plain_type(node)
    end
    return type_name(own.v) or fail("column %s: x-sql-type %s is no type", col, own.v)
  end

  local properties = assert(get(items, "properties", "o"))
  local columns, infer, said, comments = {}, {}, {}, { columns = {} }
  local top = get(tree, "description", "s")
  comments.table = top and top.v
  for i, col in ipairs(properties.keys) do
    local node = properties.map[col]
    local ty = sql_type(node, col)
    infer[i] = ty == nil or nil
    local c = { name = col, type = ty ~= "" and ty or nil, notnull = false, autoincrement = false }
    local function text(k)
      local v = get(node, k)
      if v and v.t ~= "s" then
        fail("column %s: %s is not a string", col, k)
      end
      return v and v.v
    end
    local default, const = text("x-default"), get(node, "default")
    if default then
      c.default_sql = default_sql(default)
        or fail("column %s: x-default %s is no DEFAULT", col, default)
    elseif const then
      c.default_sql = constant_sql(const)
    end
    local generated = text("x-generated")
    if generated then
      local g = column_of("AS " .. generated)
      if not (g and g.generated) then
        fail("column %s: x-generated %s is no generated column", col, generated)
      end
      ---@cast g -nil
      c.generated = g.generated
    end
    local collate = text("x-collate")
    if collate and opts.collation(collate) then
      c.collate = collate
    end
    said[i] = { base = text("x-base-type"), collate = collate }
    local _, n, null = types_in(node)
    if n > 0 and not null and not keyed[lower(col)] then
      c.notnull = required[col] or c.default_sql ~= nil or c.generated ~= nil
    end
    columns[i] = c
    local description = get(node, "description", "s")
    comments.columns[lower(col)] = description and description.v
  end

  local function key_of(list)
    local cols = {}
    for i, k in ipairs(list) do
      cols[i] = { name = k }
    end
    return { columns = cols }
  end
  local s = { name = name, columns = columns, unique = {}, checks = {}, with = {} }
  s.primary_key = pk and key_of(pk) or nil
  local unique, checks = get(items, "x-unique"), get(items, "x-check")
  if unique and unique.t ~= "a" then
    fail("x-unique is not a list of keys")
  end
  for i, k in ipairs(unique or {}) do
    s.unique[i] = key_of(names_of(k) or fail("x-unique is not a list of keys"))
  end
  for i, sql in ipairs(checks and (names_of(checks) or fail("x-check is no list of texts")) or {}) do
    local c, list = column_of("CHECK (" .. sql .. ")")
    if not (c and #list == 1) then
      fail("x-check %s is no expression", sql)
    end
    s.checks[i] = { sql = list[1].sql }
  end

  local def = M.define(
    s,
    { schema = schema, name = name, cat = cat, file = opts.file, format = opts.format },
    infer,
    comments
  )
  return def, said
end

-- A file's schema kept in step -----------------------------------------------------------------

---What $schema is in a file that has its own: a relative reference to the file.
---@param file string its name, without a directory
---@return string
function M.itself(file)
  return "./"
    .. file:gsub("[^%w%-._~!$&'()*+,;=@]", function(c)
      return ("%%%02X"):format(c:byte())
    end)
end

-- Whether a $schema is the file itself.
local function is_itself(ref, file)
  ref = ref:gsub("#.*$", "")
  return ref == "" or ref:gsub("^%./", "") == M.itself(file):sub(3) or ref:gsub("^%./", "") == file
end

---A column's new name in a file's schema (ALTER TABLE ... RENAME COLUMN), in place.
---@param tree table
---@param old string
---@param new string
function M.rename(tree, old, new)
  local items = M.items(tree)
  if not items then
    return
  end
  local properties = items.map.properties
  for i, k in ipairs(properties.keys) do
    if k == old then
      properties.keys[i] = new
      properties.map[new], properties.map[old] = properties.map[old], nil
    end
  end
  local function renamed(list)
    for i, v in ipairs(list and list.t == "a" and list or {}) do
      if v.t == "a" then
        renamed(v)
      elseif v.t == "s" and v.v == old then
        list[i] = str(new)
      end
    end
  end
  renamed(items.map.required)
  renamed(items.map["x-primary-key"])
  renamed(items.map["x-unique"])
end

-- What a schema says, in the words of_def has for it: nil when it describes nothing, or wrongly.
local function meaning(tree, def, cat)
  local ok, own, said = pcall(M.to_def, tree, def.schema, def.name, cat, {
    file = def.name,
    collation = function()
      return true
    end,
  })
  if not (ok and own and said) then
    return nil, not ok and own or nil
  end
  -- (What the values are to tell is what the table does not say.)
  for i, c in ipairs(own.columns) do
    c.type, c.said = c.infer and "?" or c.type, said[i]
  end
  return M.of_def(own, own.comments)
end

-- A tree as text to compare: a type's name in any case.
local function key_of(node)
  if not node then
    return nil
  end
  local text = jsonvalue.encode(node)
  return (text:gsub('"x%-%a+%-type":"[^"]*"', lower))
end

local function set_of(...)
  local out = {}
  for _, k in ipairs({ ... }) do
    out[k] = true
  end
  return out
end

local COLUMN = set_of("type", "description", "default", "maxLength", "contentEncoding", "items")
for _, k in ipairs({ "sql-type", "base-type", "default", "collate", "generated" }) do
  COLUMN["x-" .. k] = true
end
COLUMN.properties = true
local ITEMS = set_of("type", "properties", "required", "x-primary-key", "x-unique", "x-check")
local ROWS = set_of("type", "items")

-- An object with the keys of new, and those of old that are not the structure's (known), each
-- where old had it.
local function over(old, new, known)
  if not old or old.t ~= "o" then
    return new
  end
  local out = object()
  for _, k in ipairs(old.keys) do
    set(out, k, new.map[k] or not known[k] and old.map[k] or nil)
  end
  for _, k in ipairs(new.keys) do
    set(out, k, new.map[k])
  end
  return out
end

---The members a file with a schema is to have for its table, for storage.describe. A column whose
---schema says what the table does stays as it is written; the others are made again, with the
---keys they had that are not the structure's (title, examples...).
---@param tree table the file's members but rows
---@param def table
---@param comments table as of_def's
---@param cat table the database's catalog
---@param file string the file's name
---@return table[] members { key, node or false }
function M.members(tree, def, comments, cat, file)
  local new = M.of_def(def, comments)
  local ref = assert(get(tree, "$schema", "s"))
  local out = { { "$schema", is_itself(ref.v, file) and ref or str(M.itself(file)) } }
  local old = M.items(tree)
  local said = old and meaning(tree, def, cat)
  local properties = new.map.properties
  if said and key_of(said.map.properties) == key_of(properties) then
    out[2] = { "type", tree.map.type or false }
    properties = tree.map.properties
  else
    out[2] = { "type", new.map.type }
    local items = assert(M.items(new))
    local columns, saying = items.map.properties, said and assert(M.items(said)).map.properties
    for _, k in ipairs(columns.keys) do
      local had = old and old.map.properties.map[k]
      if had and saying and key_of(saying.map[k]) == key_of(columns.map[k]) then
        columns.map[k] = had
      elseif had then
        local format = get(had, "format", "s")
        local known = setmetatable({}, { __index = COLUMN })
        known.format = columns.map[k].map.format ~= nil
          or format ~= nil and (format.v == "date" or format.v == "date-time")
        columns.map[k] = over(had, columns.map[k], known)
      end
    end
    local had = get(tree, "properties", "o")
    local rows = get(had, "rows", "o")
    local made = properties.map.rows
    set(made, "items", over(get(rows, "items"), items, ITEMS))
    set(properties, "rows", over(rows, made, ROWS))
    properties = over(had, properties, set_of("rows"))
  end
  out[3] = { "description", new.map.description or false }
  out[4] = { "properties", properties }
  return out
end

---Whether a file's own schema says something else than its table is (PRAGMA integrity_check): nil
---when it agrees or describes nothing.
---@param tree table
---@param def table
---@param comments table
---@param cat table
---@return string? why
function M.difference(tree, def, comments, cat)
  if not M.items(tree) then
    return nil
  end
  local said, err = meaning(tree, def, cat)
  if not said then
    return E.is(err) and (err --[[@as flatql.Error]]).message or tostring(err)
  end
  local want = M.of_def(def, comments)
  if key_of(said) == key_of(want) then
    return nil
  end
  local a, b = assert(M.items(said)).map.properties, assert(M.items(want)).map.properties
  for _, k in ipairs(b.keys) do
    if key_of(a.map[k]) ~= key_of(b.map[k]) then
      return "column " .. k
    end
  end
  for _, k in ipairs(a.keys) do
    if not b.map[k] then
      return "column " .. k
    end
  end
  local x, y = assert(M.items(said)), assert(M.items(want))
  for _, k in ipairs({ "required", "x-primary-key", "x-unique", "x-check" }) do
    if key_of(x.map[k]) ~= key_of(y.map[k]) then
      return k
    end
  end
  return key_of(said.map.description) ~= key_of(want.map.description) and "description"
    or "the order of its columns"
end

-- Where the schema is -----------------------------------------------------------------------

-- The path a relative reference names from a file's directory: nil when it leaves dir (the
-- names of its directories under the database's). Percent-encoded as in a URI.
local function within(dir, ref)
  local out = {}
  for _, p in ipairs(dir) do
    out[#out + 1] = p
  end
  ref = ref:gsub("%%(%x%x)", function(h)
    return string.char(tonumber(h, 16))
  end)
  if ref:find("^[/\\]") or ref:find("%z") then
    return nil
  end
  for p in ref:gmatch("[^/\\]+") do
    if p == ".." then
      if #out == 0 then
        return nil
      end
      out[#out] = nil
    elseif p ~= "." then
      out[#out + 1] = p
    end
  end
  return table.concat(out, "/")
end

---The schema that describes a file's rows: the file's own, else the file $schema names, inside
---the database's directory; nil when there is none to read (the values tell): an address, or
---a schema without rows.
---@param tree table the file's members but rows
---@param dir string[] the file's directory, under the database's
---@param file string the file (errors name it)
---@param read fun(path: string): string? the text of a file of the database's directory
---@return table? tree
function M.resolve(tree, dir, file, read)
  if M.items(tree) then
    return tree
  end
  local ref = assert(get(tree, "$schema", "s")).v:gsub("[#?].*$", "")
  if ref == "" or ref:find("^%a[%w+.-]*:") or ref:find("^//") then
    return nil
  end
  local path = within(dir, ref)
  if not path then
    E.raise_at("CORRUPT", { file = file }, "$schema %s is outside the database's directory", ref)
  end
  ---@cast path -nil
  local text = read(path)
  if not text then
    E.raise_at("CORRUPT", { file = file }, "$schema %s: there is no such file", ref)
  end
  ---@cast text -nil
  local other, err
  if lower(path):find("%.ya?ml$") then
    other = require("flatql.codec.yaml").tree(text, { file = path })
  else
    other, err = jsonvalue.parse((text:gsub("^\239\187\191", "")))
    if not other then
      E.raise_at("CORRUPT", { file = path }, "%s", tostring(err))
    end
  end
  return M.items(other) and other or nil
end

---The definition a file's own $schema gives its table, nil when it gives none.
---@param tree table the file's members but rows; a sheet's notes (noteschema.lua)
---@param o table { schema, name, format, file, under (resolve's dir), read, cat, realm }
---@return table? def
function M.describe(tree, o)
  if tree.notes then
    return require("flatql.noteschema").describe(tree, {
      schema = o.schema,
      name = o.name,
      format = o.format,
      file = o.file,
      cat = o.cat,
      collation = function(name)
        return o.realm:collation(name) ~= nil or o.cat:collation_row(o.schema, name) ~= nil
      end,
    })
  end
  local found = M.resolve(tree, o.under, o.file, o.read)
  return found
    and M.to_def(found, o.schema, o.name, o.cat, {
      file = o.file,
      format = o.format,
      collation = function(name)
        return o.realm:collation(name) ~= nil or o.cat:collation_row(o.schema, name) ~= nil
      end,
    })
end

return M
