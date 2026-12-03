-- Storage (ARCHITECTURE.md#storage-and-cst, design 7.6, 7.7, 8.6, 8.7): a table's file text
-- as rows, and the rows' changes back into the text. A format (formats/<ext>/) parses the
-- text into the CST; here each record becomes a row of SQL values, by the table's declared
-- types or, without a declaration, by the types inferred from the data; and at a commit,
-- each row that changed edits its record (a value replaced, a missing key added), deleted
-- rows lose their records and new rows are appended. What did not change keeps its bytes.
--
-- A store: { def, rows, fmt, doc, recof = { [row] = record }, orig = { [record] = values
-- as last written }, file } . Rows are identified by identity: an UPDATE that makes a new
-- row says so (M.replaced).
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local cst = require("flatql.codec.cst")
local txt = require("flatql.codec.text")
local base64 = require("flatql.storage.base64")
local jsonvalue = require("flatql.jsonvalue")

local NULL = T.NULL
local MAXINT = T.MAXINT

---The format descriptor of a file extension (json, jsonc, csv, yaml, yml), or nil.
---@param ext string
---@return table?
function M.format(ext)
  local e = ext:lower()
  if e == "json" or e == "jsonc" or e == "csv" or e == "yaml" or e == "yml" then
    return require("flatql.formats." .. e)
  end
  return nil
end

M.EXTENSIONS = { "json", "jsonc", "csv", "yaml", "yml" }

---The format a file extension is in (aliases to their format): json, csv, yaml.
M.FORMAT_NAME = { json = "json", jsonc = "json", csv = "csv", yaml = "yaml", yml = "yaml" }

-- Tokens to values ------------------------------------------------------------------

-- A number literal of a file (design 13.8): an integer within +-(2^53-1) is an INTEGER,
-- beyond it an error; with a point, an exponent, inf or nan, a REAL.
local function number(lit, where)
  if lit:find("^%-?%d+$") then
    local digits = lit:gsub("^%-", ""):gsub("^0+", "")
    local v = assert(tonumber(lit))
    if #digits > 16 or math.abs(v) > MAXINT then
      where(
        "the integer %s is beyond flatql's range (+-(2^53-1)); write it as %s.0 or text",
        lit,
        lit
      )
    end
    return v + 0
  elseif lit == "inf" then
    return T.real(math.huge)
  elseif lit == "-inf" then
    return T.real(-math.huge)
  elseif lit == "nan" then
    return T.real(0 / 0)
  end
  return T.real(assert(tonumber(lit)))
end

-- The SQL value of a field's token, as the file says it (before any declared type).
local function token_value(tok, where)
  local k = tok.kind
  if k == "string" or k == "single" or k == "double" or k == "block" or k == "quoted" then
    return tok.data
  elseif k == "plain" then
    local t = tok.type
    if t == nil then -- CSV: text
      return tok.data
    elseif t == "int" or t == "float" then
      return number(tok.data, where)
    end
    return tok.data -- YAML: null, a boolean, text
  elseif k == "empty" or k == "null" then
    return NULL
  elseif k == "number" then
    return number(tok.text, where)
  elseif k == "true" then
    return true
  elseif k == "false" then
    return false
  elseif k == "object" or k == "array" then -- JSON: nested
    return T.json(tok.text)
  elseif k == "flow" or k == "nested" then -- YAML: nested, as a tree (its text: as JSON)
    local tree = tok.data
    return T.json(jsonvalue.encode(tree, true), tree)
  end
  error("unknown token kind " .. tostring(k))
end

-- Inference (design 7.7) ------------------------------------------------------------

local KIND =
  { integer = "INTEGER", real = "REAL", text = "TEXT", boolean = "BOOLEAN", json = "JSON" }

-- The narrowest type of a column of typed values (JSON, YAML): one kind, INTEGER with REAL
-- is REAL, any other mix is ANY.
local function infer_typed(values)
  local kind
  for _, v in ipairs(values) do
    if v ~= NULL then
      local k = KIND[T.typeof(v)] or "ANY"
      if kind == nil or kind == k then
        kind = k
      elseif (kind == "INTEGER" and k == "REAL") or (kind == "REAL" and k == "INTEGER") then
        kind = "REAL"
      else
        kind = "ANY"
      end
    end
  end
  return kind or "ANY"
end

-- The narrowest type of a column of texts (CSV): numbers and booleans only when their text
-- comes back as it was ("007", "1.50", "+5" stay TEXT).
local function infer_text(values)
  local ints, reals, bools, others = 0, 0, 0, 0
  for _, v in ipairs(values) do
    if v ~= NULL then
      local n = tonumber(v)
      if v:find("^%-?%d+$") and n and math.abs(n) <= MAXINT and T.format_integer(n) == v then
        ints = ints + 1
      elseif n and v:find("^%-?%d") and v:find("[.eE]") and T.format_real(n) == v then
        reals = reals + 1
      elseif v == "true" or v == "false" then
        bools = bools + 1
      else
        others = others + 1
      end
    end
  end
  if others > 0 or (bools > 0 and ints + reals > 0) then
    return "TEXT"
  elseif bools > 0 then
    return "BOOLEAN"
  elseif reals > 0 then
    return "REAL"
  elseif ints > 0 then
    return "INTEGER"
  end
  return "TEXT"
end

-- Loading ---------------------------------------------------------------------------

local function lower(s)
  return (s:gsub("%u", string.lower))
end

---A table definition inferred from data: its columns, typed, without constraints.
local function inferred_def(name, columns, types)
  local cols, by_name = {}, {}
  for i, c in ipairs(columns) do
    cols[i] = { name = c, type = nil, affinity = types[i], notnull = false, pk = 0 }
    by_name[lower(c)] = i
  end
  return { name = name, columns = cols, by_name = by_name, indexes = {}, inferred = true }
end

-- The declared columns must cover the data's keys, exactly (design 7.6, 7.9); without a
-- declaration no two keys may differ only in case.
local function check_columns(columns, def, file)
  if def then
    for _, key in ipairs(columns) do
      if not def.by_name[lower(key)] then
        E.raise_at(
          "CORRUPT",
          { file = file },
          "the data has a column %q the table %s does not declare",
          key,
          def.name
        )
      end
      local col = def.columns[def.by_name[lower(key)]]
      if col.name ~= key then
        E.raise_at(
          "CORRUPT",
          { file = file },
          "column name case differs: the data has %q, the table declares %q",
          key,
          col.name
        )
      end
    end
  else
    local seen = {}
    for _, key in ipairs(columns) do
      local l = lower(key)
      if seen[l] then
        E.raise_at("CORRUPT", { file = file }, "duplicate column name: %s and %s", seen[l], key)
      end
      seen[l] = key
    end
  end
end

-- The definition (declared, or inferred from the raw values) and the rows by column
-- number, converted to the columns' types; where(r) reports an error at record r.
local function convert(columns, raws, fmt, opts, where)
  local def = opts.def
  check_columns(columns, def, opts.file)
  if not def then
    local types = {}
    for i, c in ipairs(columns) do
      local values = {}
      for r, row in ipairs(raws) do
        values[r] = row[c] == nil and NULL or row[c]
      end
      types[i] = (opts.infer or fmt.infer) == "text" and infer_text(values) or infer_typed(values)
    end
    def = inferred_def(opts.name, columns, types)
    def.text = (opts.infer or fmt.infer) == "text"
  end
  local rows = {}
  for r, raw in ipairs(raws) do
    local row = {}
    for cid, col in ipairs(def.columns) do
      local v = raw[col.name]
      if v == nil then
        v = opts.default and opts.default(def, cid) or NULL -- a missing key (design 7.6)
      elseif v ~= NULL then
        local aff = col.affinity
        local c
        if aff == "BLOB" and type(v) == "string" then
          c = base64.decode(v)
          c = c and T.blob(c)
        else
          c = T.coerce(v, aff)
        end
        if c == nil then
          where(r)(
            "column %s: %s value %s does not fit its type %s",
            col.name,
            T.typeof(v):upper(),
            tostring(T.totext(v)),
            col.type or aff
          )
        end
        v = c
      end
      row[cid] = v
    end
    rows[r] = row
  end
  return def, rows
end

---Read a table from its text, with its CST (to write it back).
---@param text string
---@param fmt table the format descriptor
---@param opts table { file, name, format_name, def?, options?, default?, infer? }
---@return table store
function M.load(text, fmt, opts)
  local file = opts.file
  local doc = fmt.parse(text, { file = file, options = opts.options })
  if not doc.records then
    txt.fail(text, file, 1, "%s", doc.not_table or "not a table")
  end
  local function where(r)
    local rec = doc.records[r]
    return function(fmt_, ...)
      txt.fail(text, file, rec.pos or 1, fmt_, ...)
    end
  end
  local raws = {}
  for r, rec in ipairs(doc.records) do
    local w = where(r)
    local row = {}
    for _, f in ipairs(rec.fields) do
      row[f.key] = token_value(f.value, w)
    end
    raws[r] = row
  end
  local def, rows = convert(doc.columns or {}, raws, fmt, opts, where)
  local store = {
    def = def,
    rows = rows,
    fmt = fmt,
    fmt_name = opts.format_name,
    doc = doc,
    recof = {},
    orig = {},
    file = file,
  }
  for r, rec in ipairs(doc.records) do
    local row = rows[r]
    store.recof[row] = rec
    local copy = {}
    for i = 1, #def.columns do
      copy[i] = row[i]
    end
    store.orig[rec] = copy
  end
  return store
end

local FAST = {}

---Read a table from its text, values only (design 14.3: a read needs no CST): far less
---memory and time. The store is `lazy`; M.materialize gives it its CST before a write.
---Any error is found again by M.load, which says where it is.
---@param text string
---@param fmt table
---@param opts table as M.load's
---@return table store
function M.load_fast(text, fmt, opts)
  local ok, store = pcall(function()
    local function fail()
      error(FAST, 0)
    end
    local t = fmt.decode(text, {
      file = opts.file,
      options = opts.options,
      number = function(lit)
        return number(lit, fail)
      end,
      nested = function(raw, _, tree)
        if tree then -- YAML: a tree; its text as JSON
          return T.json(jsonvalue.encode(tree, true), tree)
        end
        return T.json(raw)
      end,
    })
    local def, rows = convert(t.columns, t.rows, fmt, opts, function()
      return fail
    end)
    return {
      def = def,
      rows = rows,
      fmt = fmt,
      fmt_name = opts.format_name,
      file = opts.file,
      lazy = true,
    }
  end)
  if ok then
    return store
  end
  return M.load(text, fmt, opts) -- raises, saying where
end

---Give a lazy store (M.load_fast) its CST from the text it was read from: its rows become
---the CST's (same values; the old row tables are dropped, so indexes must be rebuilt).
---@param store table
---@param text string
---@param opts table as M.load's (def: the store's)
function M.materialize(store, text, opts)
  if not store.lazy then
    return
  end
  local full = M.load(text, store.fmt, opts)
  local rows = store.rows
  for i = #rows, 1, -1 do
    rows[i] = nil
  end
  for i, r in ipairs(full.rows) do
    rows[i] = r
  end
  store.doc, store.recof, store.orig, store.lazy = full.doc, full.recof, full.orig, nil
end

---A store for a table that has no file yet (created on its first write).
function M.empty(fmt, def, opts)
  opts = opts or {}
  local doc = fmt.new_document(M.column_names(def), opts)
  return {
    def = def,
    rows = {},
    fmt = fmt,
    fmt_name = opts.format_name,
    doc = doc,
    recof = {},
    orig = {},
    file = opts.file,
    new = true,
  }
end

function M.column_names(def)
  local names = {}
  for i, c in ipairs(def.columns) do
    names[i] = c.name
  end
  return names
end

---A row of a store was replaced by another (an UPDATE): the new one stands for its record.
function M.replaced(store, old, new)
  local rec = store.recof and store.recof[old]
  if rec then
    store.recof[new] = rec
  end
end

-- Writing back ----------------------------------------------------------------------

-- The (kind, data) a format encodes a value with (design 8.6).
local function encoding(v, fmt_name)
  local t = T.typeof(v)
  if t == "null" then
    return "null"
  elseif t == "boolean" then
    return v and "true" or "false"
  elseif t == "integer" then
    return "number", T.format_integer(v)
  elseif t == "real" then
    local x = v.n
    if x ~= x or x == math.huge or x == -math.huge then
      if fmt_name == "yaml" then
        return "number", x ~= x and ".nan" or (x > 0 and ".inf" or "-.inf")
      elseif fmt_name == "csv" then
        return "string", T.format_real(x)
      end
      E.raise("MISMATCH", "JSON cannot hold %s", T.format_real(x))
    end
    return "number", T.format_real(x)
  elseif t == "text" then
    return "string", v
  elseif t == "blob" then
    return "string", base64.encode(v.s)
  elseif t == "json" then
    -- JSON keeps its text (design 13.11); YAML writes the tree in its own style.
    if fmt_name == "yaml" then
      return "json", T.json_tree(v)
    end
    return "raw", v.s
  end
  error("cannot encode " .. t)
end

local function same(a, b)
  return T.typeof(a) == T.typeof(b) and T.compare(a, b) == 0
end

local function literal(store, v, old)
  local kind, data = encoding(v, store.fmt_name)
  local text, k, d, extra = store.fmt.encode_value(store.doc, kind, data, old)
  local lit = { text = text, kind = k, data = d, extra = extra }
  if extra then
    lit.reindent, lit.indent = extra.reindent, extra.indent
  end
  return lit
end

---Apply the rows' changes since the last sync to the CST (design 8.7). Returns whether
---the text changed. keep(row): whether a row belongs in the file (default: all).
---@param store table
---@param keep (fun(row: table): boolean)?
---@return boolean
function M.sync(store, keep)
  local doc, def = store.doc, store.def
  local rows = store.rows
  if keep then
    local kept = {}
    for _, row in ipairs(store.rows) do
      if keep(row) then
        kept[#kept + 1] = row
      end
    end
    rows = kept
  end
  local changed = false
  local live = {}
  for _, row in ipairs(rows) do
    local rec = store.recof[row]
    if rec then
      live[rec] = true
    end
  end
  for i = #doc.records, 1, -1 do
    local rec = doc.records[i]
    if not live[rec] then
      cst.delete(doc, i)
      store.orig[rec] = nil
      changed = true
    end
  end
  local names = M.column_names(def)
  for _, row in ipairs(rows) do
    local rec = store.recof[row]
    if rec then
      local orig = store.orig[rec]
      for cid, col in ipairs(def.columns) do
        local v = row[cid]
        if not same(orig[cid], v) then
          local f = rec.by_name[col.name]
          local lit = literal(store, v, f and f.value)
          if f then
            cst.set_value(f, lit.text, lit.kind, lit.data, lit.extra)
          else
            cst.add_field(store.fmt, doc, rec, col.name, lit.text, lit.kind, lit.data, lit.extra)
          end
          orig[cid] = v
          changed = true
        end
      end
    else
      local lits = {}
      for cid = 1, #def.columns do
        lits[cid] = literal(store, row[cid])
      end
      local new = cst.append(store.fmt, doc, names, lits)
      store.recof[row] = new
      local copy = {}
      for cid = 1, #def.columns do
        copy[cid] = row[cid]
      end
      store.orig[new] = copy
      changed = true
    end
  end
  return changed or store.new == true
end

---The text of a store's document.
function M.text(store)
  return store.fmt.serialize(store.doc)
end

return M
