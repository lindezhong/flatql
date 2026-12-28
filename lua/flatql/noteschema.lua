-- A table's structure in the notes of its sheet's header cells, as SQL (doc/schema-and-types.md,
-- "A table's schema in its file"): what a JSON or YAML file says with $schema (tableschema.lua),
-- and with the same limits: what only the database has (foreign keys, indexes, names of
-- constraints, domains) is in its metadata.
--
-- A column's note is its definition, as CREATE TABLE has it after its name; lines that begin with
-- -- are its comment. In the first column's note, a line TABLE: ... is a constraint of the table,
-- TABLE: -- ... its comment. A note that is none of this is its reader's own, and stays.
--
-- What a format's decode gives for it (schema): { notes = { [column] = text }, columns = names }.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")

local lower = string.lower

-- Notes read -------------------------------------------------------------------------------

-- The one table that CREATE TABLE t (text) makes, or nil.
local function parsed(text)
  local ok, list = pcall(require("flatql.parser").parse, "CREATE TABLE t (" .. text .. "\n)")
  local s = ok and list[1]
  if not s or list[2] or s.kind ~= "create_table" or s.as_select or #s.columns == 0 then
    return nil
  end
  return s
end

local NAMES = {}
for name in
  ([[INT INTEGER TINYINT SMALLINT MEDIUMINT BIGINT INT2 INT4 INT8 REAL FLOAT DOUBLE DECIMAL NUMERIC
  DEC DECFLOAT TEXT VARCHAR CHAR CHARACTER NCHAR NVARCHAR CLOB NCLOB BLOB BINARY VARBINARY BOOLEAN
  BOOL JSON JSONB ANY XML DATETIME]]):gmatch("%S+")
do
  NAMES[name] = true
end
for _, name in ipairs({
  "DOUBLE PRECISION",
  "CHARACTER VARYING",
  "CHAR VARYING",
  "CHARACTER LARGE OBJECT",
  "CHAR LARGE OBJECT",
  "NATIONAL CHARACTER",
  "NATIONAL CHAR",
  "NATIONAL CHARACTER VARYING",
  "NATIONAL CHAR VARYING",
  "NATIONAL CHARACTER LARGE OBJECT",
  "BINARY VARYING",
  "BINARY LARGE OBJECT",
}) do
  NAMES[name] = true
end

-- Whether a type is one flatql has: SQLite takes any words for one, a note may be just words.
local function is_type(name)
  local of = T.collection_type(name)
  if of then
    return is_type(of)
  elseif T.row_type(name) or T.datetime_type(name) then
    return true
  end
  local u = name:upper():gsub("%s+SET%s+.*$", " SET"):gsub("%s*%b()", ""):gsub("%s+", " ")
  return NAMES[(u:gsub(" CHARACTER SET$", ""))] or u:find("^XML") ~= nil
end

---A note's parts: { column = its definition's text, comment?, tables = { constraint... },
---table_comment? }; nil when it is no definition. known(name): whether a type's name not of
---flatql's own is one here (a domain's, an extension's).
---@param text string
---@param known (fun(name: string): boolean?)?
---@return table?
function M.parse(text, known)
  text = text:gsub("\r\n?", "\n")
  local first, rest = text:match("^([^\n]*):[ \t]*\n(.*)$") -- (Excel begins a note with its author)
  if first and first ~= "TABLE" then
    text = rest
  end
  local column, comment, tables, about = {}, {}, {}, {}
  local at = column
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local of_table = line:match("^%s*[Tt][Aa][Bb][Ll][Ee]:%s*(.*)$")
    local said = (of_table or line):match("^%s*%-%-%s?(.*)$")
    if said then
      local list = of_table and about or comment
      list[#list + 1] = said
    elseif of_table then
      at = { of_table }
      tables[#tables + 1] = at
    elseif line:find("%S") then
      at[#at + 1] = line
    end
  end
  local out = {
    column = table.concat(column, "\n"),
    comment = comment[1] and table.concat(comment, "\n"),
    table_comment = about[1] and table.concat(about, "\n"),
    tables = {},
  }
  if out.column ~= "" then
    local s = parsed("c " .. out.column)
    if not s or #s.columns ~= 1 then
      return nil
    end
    local ty = s.columns[1].type
    if ty and not (is_type(ty) or known and known(ty)) then
      return nil
    end
  end
  for i, t in ipairs(tables) do
    out.tables[i] = table.concat(t, "\n")
    local s = parsed("c, " .. out.tables[i])
    if not s or #s.columns ~= 1 then
      return nil
    end
  end
  if out.column == "" and not (out.comment or out.table_comment or tables[1]) then
    return nil
  end
  return out
end

---Whether some of a sheet's notes are definitions.
---@param notes table<string, string>
---@return boolean
function M.defines(notes)
  for _, text in pairs(notes) do
    if M.parse(text) then
      return true
    end
  end
  return false
end

local function knows(cat, schema)
  return function(name)
    return cat:domain(schema, name) ~= nil or cat.types ~= nil and cat.types.resolve(name) ~= nil
  end
end

---The definition a sheet's notes give its table; nil when none of them is one.
---@param tree table { notes, columns }
---@param o table as tableschema.describe's
---@return table? def
function M.describe(tree, o)
  local quote = require("flatql.catalog").quote_name
  local list, tables, comments, infer = {}, {}, { columns = {} }, {}
  local any = false
  for i, name in ipairs(tree.columns) do
    local note = tree.notes[name] and M.parse(tree.notes[name], knows(o.cat, o.schema))
    list[i] = quote(name) .. " " .. (note and note.column or "")
    if note then
      any = true
      comments.columns[lower(name)] = note.comment
      comments.table = comments.table or note.table_comment
      for _, t in ipairs(note.tables) do
        tables[#tables + 1] = t
      end
    end
  end
  if not any then
    return nil
  end
  local function fail(...)
    E.raise_at("CORRUPT", { file = o.file }, ...)
  end
  for _, t in ipairs(tables) do
    list[#list + 1] = t
  end
  local s = parsed(table.concat(list, "\n, "))
  if not s or #s.columns ~= #tree.columns then
    fail("the notes of table %s are no definition of it", o.name)
  end
  ---@cast s -nil
  for i, c in ipairs(s.columns) do
    infer[i] = c.type == nil or nil
    c.autoincrement, c.identity = false, nil -- (its values are the metadata's)
    if c.collate and o.collation and not o.collation(c.collate) then
      c.collate = nil
    end
  end
  local checks = {}
  for i, c in ipairs(s.checks) do
    checks[i] = { sql = c.sql, column = c.column }
  end
  s = {
    name = o.name,
    columns = s.columns,
    primary_key = s.primary_key,
    unique = s.unique,
    checks = checks,
    with = {},
  }
  return require("flatql.tableschema").define(s, o, infer, comments)
end

-- Notes written ----------------------------------------------------------------------------

local function comment_lines(out, prefix, text)
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    out[#out + 1] = (prefix .. "-- " .. line):gsub("%s+$", "")
  end
end

-- A type for who has only the file: without its domain, or its extension.
local function type_of(c)
  local name = c.type
  if c.domain and c.domain.structured then
    return "JSON"
  elseif c.domain then
    return c.domain.base
  elseif c.xtype then
    return c.xtype.affinity or "ANY"
  end
  return name and (is_type(name) and name or c.affinity) or nil
end

---What the notes of a table's sheet say, by column (nil: nothing): as they are written, or (key)
---as two are compared.
---@param def table
---@param comments table? as tableschema.of_def's
---@param key boolean?
---@return table<string, string>
function M.of_def(def, comments, key)
  local quote = require("flatql.catalog").quote_name
  comments = comments or { columns = {} }
  local tables, single = {}, {}
  local function names(cols)
    local out = {}
    for i, cid in ipairs(cols) do
      if not cid then
        return nil -- (of an expression)
      end
      out[i] = quote(def.columns[cid].name)
    end
    return table.concat(out, ", ")
  end
  for _, ix in ipairs(def.indexes or {}) do
    local list = ix.origin ~= "c" and not ix.period_name and not ix.entire and names(ix.cols)
    if list then
      local word = ix.origin == "pk" and "PRIMARY KEY" or "UNIQUE"
      if #ix.cols == 1 and not single[ix.cols[1]] then
        single[ix.cols[1]] = word
      else
        tables[#tables + 1] = word .. " (" .. list .. ")"
      end
    end
  end
  for _, ck in ipairs(def.checks or {}) do
    if ck.enforced and not ck.period and not ck.cid then
      tables[#tables + 1] = "CHECK (" .. ck.sql .. ")"
    end
  end
  local out, first = {}, nil
  for cid, c in ipairs(def.columns) do
    if not c.hidden then
      first = first or c.name
      local dom = c.domain
      local t = {}
      local ty = not c.infer and type_of(c)
      t[1] = ty and (key and ty:upper() or ty) or nil
      local pk = (c.pk or 0) > 0
      t[#t + 1] = single[cid]
      if (c.notnull or dom and dom.notnull) and not pk then
        t[#t + 1] = "NOT NULL"
      end
      local default = c.default_sql or dom and dom.default
      if default then
        t[#t + 1] = "DEFAULT " .. default
      end
      if c.collation and c.collation ~= "type:char" then
        t[#t + 1] = "COLLATE " .. quote(c.coll_name or c.collation)
      end
      if c.generated then
        t[#t + 1] = "AS (" .. c.generated.sql .. ")" .. (c.generated.stored and " STORED" or "")
      end
      for _, ck in ipairs(def.checks or {}) do
        if ck.cid == cid and ck.enforced and not ck.period then
          t[#t + 1] = "CHECK (" .. ck.sql .. ")"
        end
      end
      local lines = { t[1] and table.concat(t, " ") }
      local said = comments.columns[lower(c.name)]
      if said then
        comment_lines(lines, "", said)
      end
      if c.name == first then
        for _, s in ipairs(tables) do
          lines[#lines + 1] = "TABLE: " .. s
        end
        if comments.table then
          comment_lines(lines, "TABLE: ", comments.table)
        end
      end
      out[c.name] = lines[1] and table.concat(lines, "\n") or nil
    end
  end
  return out
end

-- What the notes say, as of_def's key has it; nil and why when they are wrong.
local function meaning(tree, def, cat)
  local ok, own = pcall(M.describe, tree, {
    schema = def.schema,
    name = def.name,
    file = def.name,
    cat = cat,
  })
  if not ok then
    return nil, E.is(own) and (own --[[@as flatql.Error]]).message or tostring(own)
  end
  return own and M.of_def(own, own.comments, true) or {}
end

---The notes to change for a table: { [column] = text, or false for none }, and whether there are
---any. A note that is its reader's own stays.
---@param tree table
---@param def table
---@param comments table
---@param cat table
---@return table<string, string|false> changes
---@return boolean any
function M.changes(tree, def, comments, cat)
  local said = meaning(tree, def, cat) or {}
  local want, text = M.of_def(def, comments, true), M.of_def(def, comments)
  local out, any = {}, false
  for _, name in ipairs(tree.columns) do
    local old = tree.notes[name]
    if said[name] ~= want[name] and not (old and not M.parse(old, knows(cat, def.schema))) then
      out[name], any = text[name] or false, true
    end
  end
  return out, any
end

---Whether a sheet's notes say something else than its table is (PRAGMA integrity_check): nil when
---they agree.
---@param tree table
---@param def table
---@param comments table
---@param cat table
---@return string? why
function M.difference(tree, def, comments, cat)
  local said, err = meaning(tree, def, cat)
  if not said then
    return err
  end
  local want = M.of_def(def, comments, true)
  for _, name in ipairs(tree.columns) do
    if said[name] ~= want[name] then
      return "column " .. name
    end
  end
  return nil
end

return M
