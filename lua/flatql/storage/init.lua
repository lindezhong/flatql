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
local sysversion = require("flatql.sysversion")

local function lower(s)
  return (s:gsub("%u", string.lower))
end

local NULL = T.NULL
local short_int = txt.digits
local unpack = rawget(_G, "unpack") or rawget(table, "unpack") -- 5.1 / 5.2+
local MAXINT = T.MAXINT

-- Formats are found by extension in the realm (realm:format). A format descriptor
-- (design 16.13, flatql_api 1) has:
--   level         "cst" (written back in place), "rewrite" (encode writes the whole file)
--                 or "readonly" (a write fails)
--   infer         "typed" (values as the file types them) or "text" (CSV: inferred from text)
--   options       { name = { type = "TEXT" | "INTEGER" | "BOOLEAN", default = v } }: WITH (...)
--   decode(text, ctx) -> { columns, rows, place(r)? (where a row is, for the errors) }   every
--                 level: values only (ctx.number(literal), ctx.nested(json_text, _, tree?)
--                 make numbers and nested values)
--   classify(value) -> class, payload        how a CST value token reads (below); default:
--                 its kind is the class, its data (else text) the payload
--   nonfinite     "literal" (encode_value gets ("nonfinite", "nan" | "inf" | "-inf")), "text"
--                 (written as text) or nil (NaN and infinities cannot be written: MISMATCH)
--   container     true: a file is a database, not a table: a workbook (workbook.lua); decode gets
--                 it and the sheet as ctx.book and ctx.sheet
--   nested        "tree" (encode_value gets ("tree", decoded tree)), "text" (a cell's text is
--                 JSON's, as CSV's), else ("json", JSON text)
--   cst: parse, serialize, encode_value(doc, kind, data, old, col, value), new_record, new_field,
--        prepare_append, new_document(columns, ctx) (codec/cst.lua says what each does);
--        delete(doc, i) instead of cst.delete; blank: a record's value it lacks is NULL, not the
--        column's DEFAULT; guard(doc, value, column's name) raises when a value may not change,
--        guard_delete(doc, records) when records may not go
--   rewrite: encode(columns, rows, ctx) -> text  (rows of SQL values by column number)
-- The classes of a token: "value" (payload: the SQL value), "string" (payload: the text),
-- "number" (payload: the literal), "null", "true", "false", "json" (payload: JSON text), "tree"
-- (payload: decoded tree).

---A format's table options (WITH (...), design 16.13): given ({ name = text }) checked
---against the format's declared ones and converted to their types, the defaults filled in.
---An unknown option or a value of another type raises ERROR, at CREATE TABLE; reading a
---table (lenient) an unknown option is left out (flatql 0.1 recorded any).
---@param fmt table
---@param given table?
---@param lenient boolean?
---@return table
function M.options(fmt, given, lenient)
  local decl = fmt.options or {}
  local out = {}
  for k, v in pairs(given or {}) do
    local d = decl[lower(k)]
    if not d and lenient then
      d = false
    elseif not d then
      local names = {}
      for n in pairs(decl) do
        names[#names + 1] = n
      end
      table.sort(names)
      E.raise(
        "ERROR",
        "the %s format has no option %s%s",
        fmt.name,
        k,
        #names > 0 and " (" .. table.concat(names, ", ") .. ")" or ""
      )
    end
    local ty = d and (d.type or "TEXT"):upper()
    local x
    if not d then
      x = nil
    elseif ty == "INTEGER" then
      x = tonumber(v)
      if not x or x ~= math.floor(x) then
        x = nil
      end
    elseif ty == "BOOLEAN" then
      local l = lower(tostring(v))
      if l == "true" or l == "1" then
        x = true
      elseif l == "false" or l == "0" then
        x = false
      end
    else
      x = tostring(v)
    end
    if x ~= nil and d and d.values then
      local known = false
      for _, one in ipairs(d.values) do
        known = known or one == lower(x)
      end
      if not known then
        local list = table.concat(d.values, " or ")
        E.raise("ERROR", "the %s format's option %s is %s, not %s", fmt.name, k, list, x)
      end
      x = lower(x)
    end
    if x == nil and d then
      E.raise("ERROR", "the %s format's option %s takes %s, not %s", fmt.name, k, ty, tostring(v))
    end
    if x ~= nil then
      out[lower(k)] = x
    end
  end
  for k, d in pairs(decl) do
    if out[k] == nil and d.default ~= nil then
      out[k] = d.default
    end
  end
  return out
end

-- Tokens to values ------------------------------------------------------------------

-- A number literal of a file (design 13.8): an integer within +-(2^53-1) is an INTEGER,
-- beyond it a decimal, which only a DECIMAL or ANY column takes (convert); with a point it is a
-- decimal, with an exponent, inf or nan a REAL.
local function number(lit)
  if lit:find("^%-?%d+$") then
    local digits = lit:gsub("^%-", ""):gsub("^0+", "")
    local v = assert(tonumber(lit))
    if #digits > 16 or math.abs(v) > MAXINT then
      return assert(T.decimal(lit))
    end
    return v + 0
  elseif not lit:find("[eEa-zA-Z]") then
    return T.decimal(lit) or T.real(assert(tonumber(lit)))
  elseif lit == "inf" then
    return T.real(math.huge)
  elseif lit == "-inf" then
    return T.real(-math.huge)
  elseif lit == "nan" then
    return T.real(0 / 0)
  end
  local v = T.real(assert(tonumber(lit))) ---@type table
  v.lit = lit -- a DECFLOAT column's digits and exponent
  return v
end

-- The SQL value of a field's token, as the file says it (before any declared type).
local function token_value(fmt, tok)
  local class, payload
  if fmt.classify then
    class, payload = fmt.classify(tok)
  else
    class = tok.kind
    payload = tok.data
    if payload == nil then
      payload = tok.text
    end
  end
  if class == "string" or class == "value" then
    return payload
  elseif class == "number" then
    return number(payload)
  elseif class == "null" then
    return NULL
  elseif class == "true" then
    return true
  elseif class == "false" then
    return false
  elseif class == "json" then
    return T.json(payload)
  elseif class == "tree" then -- its text: as JSON
    return T.json(jsonvalue.encode(payload, true), payload)
  end
  error("unknown token class " .. tostring(class))
end

-- Inference (design 7.7) ------------------------------------------------------------

local KIND = {
  integer = "INTEGER",
  real = "REAL",
  decfloat = "ANY",
  decimal = "REAL", -- a number with a point, or an integer that is refused (convert)
  text = "TEXT",
  boolean = "BOOLEAN",
  json = "JSON",
  date = "DATE", -- (a workbook's: no other format has dates of its own)
  time = "TIME",
  timestamp = "TIMESTAMP",
}

-- Two kinds in one column that a third holds.
local BOTH = {
  INTEGER = { REAL = "REAL" },
  REAL = { INTEGER = "REAL" },
  DATE = { TIMESTAMP = "TIMESTAMP" },
  TIMESTAMP = { DATE = "TIMESTAMP" },
}

-- The narrowest type of a column, its values seen one at a time: add(v), and result(). Of typed
-- values (JSON, YAML, a workbook): one kind, INTEGER with REAL is REAL, DATE with TIMESTAMP is
-- TIMESTAMP, any other mix is ANY.
local function infer_typed()
  local kind
  return function(v)
    if v ~= NULL then
      local k = KIND[T.typeof(v)] or "ANY"
      if kind == nil or kind == k then
        kind = k
      else
        kind = BOTH[kind] and BOTH[kind][k] or "ANY"
      end
    end
  end, function()
    return kind or "ANY"
  end
end

-- Of texts (CSV): numbers and booleans only when their text comes back as it was ("007", "1.50",
-- "+5" stay TEXT).
local function infer_text()
  local ints, reals, bools, others = false, false, false, false
  return function(v)
    if v ~= NULL and not others then
      local short, after = short_int(v, 1) -- (most integers: "0", "12", not "007")
      if short and after == #v + 1 then
        ints = true
        return
      end
      local n = tonumber(v)
      if v:find("^%-?%d+$") and n and math.abs(n) <= MAXINT and T.format_integer(n) == v then
        ints = true
      elseif n and v:find("^%-?%d") and v:find("[.eE]") and T.format_real(n) == v then
        reals = true
      elseif v == "true" or v == "false" then
        bools = true
      else
        others = true
      end
    end
  end, function()
    if others or bools and (ints or reals) then
      return "TEXT"
    elseif bools then
      return "BOOLEAN"
    elseif reals then
      return "REAL"
    elseif ints then
      return "INTEGER"
    end
    return "TEXT"
  end
end

---What infers the type of a column of a format's values: add(value), result().
---@param fmt table
---@param opts table as M.load's
---@return fun(v: any) add, fun(): string result
function M.inferrer(fmt, opts)
  if (opts.infer or fmt.infer) == "text" then
    return infer_text()
  end
  return infer_typed()
end

-- Loading ---------------------------------------------------------------------------

---A table definition inferred from data: its columns, typed, without constraints.
function M.inferred_def(name, columns, types)
  local cols, by_name = {}, {}
  for i, c in ipairs(columns) do
    cols[i] = { name = c, type = nil, affinity = types[i], notnull = false, pk = 0 }
    by_name[lower(c)] = i
  end
  return { name = name, columns = cols, by_name = by_name, indexes = {}, inferred = true }
end

---The declared columns must cover the data's keys, exactly (design 7.6, 7.9); without a
-- declaration no two keys may differ only in case.
function M.check_columns(columns, def, file)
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
      if col.virtual then
        E.raise_at(
          "CORRUPT",
          { file = file },
          "the data has a column %q, which is a VIRTUAL generated column of %s",
          key,
          def.name
        )
      end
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

-- The types whose values a file has as JSON (encoding).
local STRUCTURED = { ARRAY = true, MULTISET = true, ROW = true, OBJECT = true }

---What converts a record's values ({ [key] = value }) to a row of a table, its columns by number,
---in their types: a function of the record and its number.
---@param def table
---@param fmt table
---@param opts table as M.load's
---@param where fun(r: integer): fun(fmt: string, ...) reports an error at record r
---@param cids integer[]? only these columns (nil: every one)
---@return fun(raw: table, r: integer): table
function M.converter(def, fmt, opts, where, cids)
  local columns, texts = def.columns, (opts.infer or fmt.infer) == "text"
  local as_text = texts or fmt.nested == "text" -- JSON, arrays and rows are texts of JSON
  if not cids then
    cids = {}
    for cid = 1, #columns do
      cids[cid] = cid
    end
  end
  local as_is = {}
  for _, cid in ipairs(cids) do
    local col = columns[cid]
    if not (col.xtype and col.xtype.input) then
      as_is[cid] = col.affinity == "INTEGER" and "number" or col.affinity == "TEXT" and "string"
    end
  end
  return function(raw, r)
    local row = {}
    for n = 1, #cids do
      local cid = cids[n]
      local col = columns[cid]
      local v = raw[col.name]
      if texts and as_is[cid] == "number" and type(v) == "string" then
        local short, after = short_int(v, 1)
        v = short and after == #v + 1 and short or v
      end
      if v == nil then
        v = NULL -- a missing key (design 7.6): the DEFAULT, which may be false
        if opts.default then
          v = opts.default(def, cid)
        end
      elseif col.generated then
        -- STORED: what the file has, computed again by opts.fill (the expression wins).
        local listed = STRUCTURED[col.affinity] or col.affinity == "XML"
        v = v ~= NULL and (listed and T.store(v, col, true) or T.coerce(v, col.affinity)) or NULL
      elseif as_is[cid] == type(v) then
        local _ = v -- (what most values are: a number of an INTEGER column, a text of a TEXT one)
      elseif v ~= NULL then
        local aff = col.affinity
        local c
        if T.is_decimal(v) and v.e == 0 and aff ~= "DECIMAL" and (aff ~= "ANY" or not opts.def) then
          where(r)(
            "the integer %s is beyond flatql's range (+-(2^53-1)); write it as %s.0 or text",
            v.s,
            v.s
          )
        end
        if aff == "BLOB" and type(v) == "string" then
          c = base64.decode(v)
          c = c and T.blob(c)
        elseif aff == "JSON" and type(v) == "string" and not as_text then
          c = T.json(jsonvalue.quote(v)) -- (a JSON string; CSV has JSON's text)
        elseif aff == "DECIMAL" or aff == "DECFLOAT" then
          c = T.store(v, col, true)
        elseif aff == "XML" then
          local ok, x = pcall(T.store, v, col, true) -- (a sequence is read, xmlvalue.lua)
          if not ok then
            where(r)("column %s: %s", col.name, type(x) == "table" and x.message or tostring(x))
          end
          c = x
        elseif STRUCTURED[aff] then
          -- a JSON array, a row's object; in CSV and in a cell its text
          if type(v) == "string" and as_text then
            v = T.coerce(v, "JSON") or v
          end
          c = T.is_json(v) and T.store(v, col, true) or nil
        else
          c = T.coerce(v, aff)
          if T.is_real(c) then
            c.lit = nil
          end
        end
        local xt = col.xtype
        if c ~= nil and xt and xt.input then
          -- A data type's value checked and made canonical (design 16.10).
          local ok, x = pcall(xt.input, c)
          if not ok then
            where(r)("column %s: %s", col.name, type(x) == "table" and x.message or tostring(x))
          end
          c = x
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
    if def.sysperiod and def.sysperiod.mark then
      sysversion.read_mark(def, row, raw[sysversion.MARK] ~= nil, where(r))
    end
    return row
  end
end

-- The definition (declared, or inferred from the raw values) and the rows by column
-- number, converted to the columns' types; where(r) reports an error at record r. schema: the
-- file's members but its rows (a tree), when it has any.
local function convert_rows(columns, raws, fmt, opts, where, schema)
  local def = opts.def
  local function infer(c)
    local add, result = M.inferrer(fmt, opts)
    for _, row in ipairs(raws) do
      local v = row[c]
      add(v == nil and NULL or v)
    end
    return result()
  end
  if not def and schema and opts.describe then
    -- What the file's $schema says (tableschema.lua); the columns it leaves out from the values.
    def = opts.describe(schema)
    for _, c in ipairs(def and columns or {}) do
      if not def.by_name[lower(c)] then
        def.columns[#def.columns + 1] = { name = c, notnull = false, pk = 0, infer = true }
        def.by_name[lower(c)] = #def.columns
      end
    end
    for _, col in ipairs(def and def.columns or {}) do
      col.affinity = col.infer and infer(col.name) or col.affinity
    end
  end
  M.check_columns(columns, def, opts.file)
  if not def then
    local types = {}
    for i, c in ipairs(columns) do
      types[i] = infer(c)
    end
    def = M.inferred_def(opts.name, columns, types)
    def.text = (opts.infer or fmt.infer) == "text"
  end
  local rows, one = {}, M.converter(def, fmt, opts, where)
  for r, raw in ipairs(raws) do
    rows[r] = one(raw, r)
  end
  return def, rows
end

-- A declared table's generated columns computed in its rows (opts.fill: the planner's,
-- given by databases), after the values read from the file were kept.
local function fill(opts, def, rows)
  if opts.fill and def and def.has_generated then
    opts.fill(def, rows)
  end
end

-- In UTC: what a file's text is does not depend on the session's zone.
local function convert(columns, raws, fmt, opts, where, schema)
  return T.in_utc(convert_rows, columns, raws, fmt, opts, where, schema)
end

---The context of a format's decode: its options, and what makes SQL values.
---@param fmt table
---@param opts table as M.load's
---@return table
function M.decoding(fmt, opts)
  return {
    file = opts.file,
    book = opts.book,
    sheet = opts.sheet,
    options = M.options(fmt, opts.options, true),
    number = number,
    integers = true,
    nested = function(raw, _, tree)
      if tree then -- YAML: a tree; its text as JSON
        return T.json(jsonvalue.encode(tree, true), tree)
      end
      return T.json(raw)
    end,
  }
end

-- A table of a format without a CST (rewrite, readonly): its values, by decode. An error
-- names the file (decode does not say where).
local function load_values(text, fmt, opts)
  local file = opts.file
  local ok, t = pcall(fmt.decode, text, M.decoding(fmt, opts))
  if not ok then
    if type(t) == "table" then
      error(t, 0)
    end
    E.raise_at("CORRUPT", { file = file }, "%s", tostring(t):gsub("^[^:\n]*:%d+: ", ""))
  end
  local def, rows = convert(t.columns or {}, t.rows or {}, fmt, opts, function(r)
    return function(f, ...)
      E.raise_at("CORRUPT", { file = file }, "%s%s", t.place and t.place(r) or "", f:format(...))
    end
  end, t.schema)
  fill(opts, def, rows)
  local store = { def = def, rows = rows, fmt = fmt, file = file }
  sysversion.split(store)
  return store
end

---Read a table from its text, with its CST (to write it back).
---@param text string
---@param fmt table the format descriptor
---@param opts table { file, name, def?, options?, default?, infer?, describe? }; describe: the
---definition the file's own schema gives (without def), or nil
---@return table store
function M.load(text, fmt, opts)
  if fmt.level ~= "cst" then
    return load_values(text, fmt, opts)
  end
  local file = opts.file
  local doc = fmt.parse(text, {
    file = file,
    options = M.options(fmt, opts.options, true),
    book = opts.book,
    sheet = opts.sheet,
  })
  if not doc.records then
    txt.fail(text, file, 1, "%s", doc.not_table or "not a table")
  end
  local function where(r)
    local rec = doc.records[r]
    return function(fmt_, ...)
      if doc.place then
        E.raise_at("CORRUPT", { file = file }, "%s%s", doc.place(r), fmt_:format(...))
      end
      txt.fail(text, file, rec.pos or 1, fmt_, ...)
    end
  end
  local raws = {}
  for r, rec in ipairs(doc.records) do
    local row = {}
    for _, f in ipairs(rec.fields) do
      row[f.key] = token_value(fmt, f.value)
    end
    for _, c in ipairs(fmt.blank and doc.columns or {}) do
      if row[c] == nil then
        row[c] = NULL
      end
    end
    raws[r] = row
  end
  local def, rows = convert(doc.columns or {}, raws, fmt, opts, where, doc.schema)
  local store = {
    def = def,
    rows = rows,
    fmt = fmt,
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
  fill(opts, def, rows)
  sysversion.split(store)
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
  if fmt.level ~= "cst" then
    return load_values(text, fmt, opts)
  end
  local ok, store = pcall(function()
    local function fail()
      error(FAST, 0)
    end
    local t = fmt.decode(text, M.decoding(fmt, opts))
    local def, rows = convert(t.columns, t.rows, fmt, opts, function()
      return fail
    end, t.schema)
    fill(opts, def, rows)
    local s = {
      def = def,
      rows = rows,
      fmt = fmt,
      file = opts.file,
      lazy = true,
      around = t.schema and { schema = t.schema, head = t.head, tail = t.tail } or nil,
    }
    sysversion.split(s)
    return s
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
  -- Each old row's new one, for who holds old ones (flatql_fdw's scans: executor only).
  local was = setmetatable({}, { __mode = "k" })
  for i, r in ipairs(rows) do
    was[r] = full.rows[i]
  end
  store.was = was
  for i = #rows, 1, -1 do
    rows[i] = nil
  end
  for i, r in ipairs(full.rows) do
    rows[i] = r
  end
  store.history = full.history
  store.doc, store.recof, store.orig, store.lazy = full.doc, full.recof, full.orig, nil
  store.around = nil
end

---A store for a table that has no file yet (created on its first write). opts: { file, options,
---itself }; itself: what a $schema that names the file is, when it may have one.
function M.empty(fmt, def, opts)
  opts = opts or {}
  if fmt.level ~= "cst" then
    return { def = def, rows = {}, fmt = fmt, file = opts.file, new = true }
  end
  local doc = fmt.new_document(M.column_names(def), {
    file = opts.file,
    options = M.options(fmt, opts.options, true),
    itself = opts.itself,
    book = opts.book,
    sheet = opts.sheet,
    def = def,
  })
  return {
    def = def,
    rows = {},
    fmt = fmt,
    doc = doc,
    recof = {},
    orig = {},
    file = opts.file,
    new = true,
  }
end

---The columns a table's file has: every column but a VIRTUAL generated one.
function M.column_names(def)
  local names = {}
  for _, c in ipairs(def.columns) do
    if not c.virtual then
      names[#names + 1] = c.name
    end
  end
  return names
end

-- A table's rows as its file has them (no VIRTUAL generated column).
local function file_rows(def, rows)
  if not def.has_virtual then
    return rows
  end
  local out = {}
  for i, row in ipairs(rows) do
    local r = {}
    for cid, c in ipairs(def.columns) do
      if not c.virtual then
        r[#r + 1] = row[cid]
      end
    end
    out[i] = r
  end
  return out
end

---A row of a store was replaced by another (an UPDATE): the new one stands for its record.
function M.replaced(store, old, new)
  local rec = store.recof and store.recof[old]
  if rec then
    store.recof[new] = rec
  end
end

-- Writing back ----------------------------------------------------------------------

-- The (kind, data) a format encodes a value with (design 8.6): null, true, false,
-- number (its literal), string, nonfinite ("nan", "inf", "-inf"), json (JSON text) or tree
-- (the decoded JSON, for a format that writes it in its own style).
-- In a column of type ANY a REAL has an exponent (1.5e0), since a number with a point alone is a
-- decimal; a DECFLOAT there is written as the decimal it is read back as. An array or a multiset
-- is the JSON array (a tree) of what a column of its elements' type has, a row the object of its
-- fields; one of a structured type that is a subtype of the declared one has its type's name too.
local encoding
local TYPE = require("flatql.rowvalue").TYPE

-- The tree of a value in one of them, whose type is of.
local function subtree(x, fmt, of)
  local kind, data = encoding(x, fmt, { affinity = of and T.affinity(of), type = of })
  if kind == "tree" then
    return data
  elseif kind == "json" then
    return T.json_tree(x)
  elseif kind == "null" then
    return { t = "z" }
  elseif kind == "true" or kind == "false" then
    return { t = "b", v = kind == "true" }
  end -- (an infinity is text here in every format)
  return { t = kind == "number" and "n" or "s", v = data }
end

function encoding(v, fmt, col) ---@return string, any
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
      if fmt.nonfinite == "literal" then
        return "nonfinite", x ~= x and "nan" or (x > 0 and "inf" or "-inf")
      elseif fmt.nonfinite == "text" then
        return "string", T.format_real(x)
      end
      E.raise("MISMATCH", "%s cannot hold %s", fmt.name:upper(), T.format_real(x))
    end
    local s = T.format_real(x)
    return "number", col and col.affinity == "ANY" and not s:find("e") and s .. "e0" or s
  elseif t == "decimal" then
    return "number", v.s
  elseif t == "decfloat" then
    return "number", col and col.affinity == "ANY" and T.coerce(v, "DECIMAL").s or v.s
  elseif t == "text" then
    return "string", v
  elseif t == "xml" then
    if rawget(v, "seq") or col and (col.type or ""):upper() == "XML(SEQUENCE)" then
      return "tree", T.json_tree(T.json(require("flatql.xmlvalue").json_text(v)))
    end
    return "string", v.s
  elseif t == "blob" then
    return "string", base64.encode(v.s)
  elseif t == "array" or t == "multiset" then
    ---@cast v table
    local tree = { t = "a", n = v.n }
    for i = 1, v.n do
      tree[i] = subtree(v[i], fmt, v.t)
    end
    return "tree", tree
  elseif t == "row" then
    ---@cast v table
    local tree = { t = "o", keys = {}, map = {} }
    if v.ty.object and T.row_type(col and (col.domain and col.domain.base or col.type)) ~= v.ty then
      tree.keys[1], tree.map[TYPE] = TYPE, { t = "s", v = v.ty.title } -- (a subtype's)
    end
    for i, name in ipairs(v.ty.names) do
      tree.keys[#tree.keys + 1], tree.map[name] = name, subtree(v[i], fmt, v.ty.types[i])
    end
    return "tree", tree
  elseif t == "json" then
    -- JSON keeps its text (design 13.11); a format may write the tree in its own style.
    if fmt.nested == "tree" then
      return "tree", T.json_tree(v)
    end
    return "json", v.s
  elseif T.is_datetime(v) then
    -- A date/time: its text as PostgreSQL's JSON gives it (2024-01-31T08:00:00+00:00).
    return "string", require("flatql.datetime").xsd(v)
  end
  error("cannot encode " .. t)
end

-- Whether two values of the same text are of the same types: a value of a structured type and one
-- of its subtype may have one text.
local function typed_alike(a, b)
  if not (T.is_row(a) or T.is_collection(a)) then
    return true
  elseif a.ty ~= b.ty then
    return false
  end
  for i = 1, a.n do
    if not typed_alike(a[i], b[i]) then
      return false
    end
  end
  return true
end

-- Whether a value is the one the file has: 1.5 is not 1.50, nor 1E+2 100. A multiset is with its
-- elements in the order the file has them.
local function same(a, b)
  if T.typeof(a) ~= T.typeof(b) then
    return false
  elseif T.is_xml(a) then
    return a.s == b.s
  elseif T.is_multiset(a) or T.is_row(a) or T.is_array(a) and T.xml then
    return T.totext(a) == T.totext(b) and typed_alike(a, b)
  elseif T.compare(a, b) ~= 0 then
    return false
  end
  return not (T.is_decimal(a) or T.is_decfloat(a) or T.is_array(a)) or a.s == b.s
end

---Raises when a row may not become another, for a value of it that the file does not let change
---(a formula's cell); before anything is changed.
---@param store table
---@param old table
---@param new table
function M.guard(store, old, new)
  local check = store.fmt and store.fmt.guard
  local rec = check and store.recof and store.recof[old]
  for cid, col in ipairs(rec and store.def.columns or {}) do
    local f = rec.by_name[col.name]
    if f and not same(old[cid], new[cid]) then
      check(store.doc, f.value, col.name)
    end
  end
end

---Raises when rows may not be deleted from the file; before anything is changed.
---@param store table
---@param gone table[]
function M.guard_delete(store, gone)
  local check = store.fmt and store.fmt.guard_delete
  if check and store.recof and gone[1] then
    local recs = {}
    for _, row in ipairs(gone) do
      recs[#recs + 1] = store.recof[row]
    end
    check(store.doc, recs)
  end
end

local function literal(store, col, v, old)
  local kind, data = encoding(v, store.fmt, col)
  local text, k, d, extra = store.fmt.encode_value(store.doc, kind, data, old, col, v)
  local lit = { text = text, kind = k, data = d, extra = extra }
  if extra then
    lit.reindent, lit.indent = extra.reindent, extra.indent
  end
  return lit
end

---A column's keys that records lack written at the next sync, with the values they read as
---now: a missing key reads as the column's DEFAULT (design 7.6), which ALTER COLUMN SET /
---DROP DEFAULT is about to change. A format that writes the file whole writes every key.
---@param store table
---@param cid integer
function M.write_missing(store, cid)
  if not (store.doc and store.recof) then
    return
  end
  local name = store.def.columns[cid].name
  for _, row in ipairs(sysversion.all(store)) do
    local rec = store.recof[row]
    if rec and rec.by_name and not rec.by_name[name] then
      local orig = store.orig[rec]
      -- Unlike the value, so that sync writes it.
      if row[cid] == NULL then
        orig[cid] = false
      else
        orig[cid] = NULL
      end
    end
  end
end

---Apply the rows' changes since the last sync to the CST (design 8.7). Returns whether
---the text changed. keep(row): whether a row belongs in the file (default: all).
---@param store table
---@param keep (fun(row: table): boolean)?
---@return boolean
function M.sync(store, keep)
  if store.fmt.level == "readonly" then
    E.raise(
      "READONLY",
      "%s is in the %s format, which flatql only reads",
      store.file,
      store.fmt.name
    )
  elseif store.fmt.level ~= "cst" then
    store.keep = keep
    return true -- rewritten whole (M.text)
  end
  local doc, def = store.doc, store.def
  local rows = sysversion.all(store)
  if keep then
    local kept = {}
    for _, row in ipairs(rows) do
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
      local delete = store.fmt.delete or cst.delete
      delete(doc, i)
      store.orig[rec] = nil
      changed = true
    end
  end
  local names = {}
  for cid, col in ipairs(def.columns) do
    names[cid] = col.name
  end
  for _, row in ipairs(rows) do
    local rec = store.recof[row]
    if rec then
      local orig = store.orig[rec]
      for cid, col in ipairs(def.columns) do
        local v = row[cid]
        if not col.virtual and not same(orig[cid], v) then
          local f = rec.by_name[col.name]
          if f then
            local lit = literal(store, col, v, f.value)
            cst.set_value(f, lit.text, lit.kind, lit.data, lit.extra)
          elseif not (col.omit_null and v == NULL) then
            local lit = literal(store, col, v)
            cst.add_field(store.fmt, doc, rec, col.name, lit.text, lit.kind, lit.data, lit.extra)
          end
          orig[cid] = v
          changed = true
        end
      end
    else
      local lits, keys = {}, names
      for cid, col in ipairs(def.columns) do
        if col.virtual or (col.omit_null and row[cid] == NULL) then
          keys = keys == names and { unpack(names, 1, cid - 1) } or keys
        else
          lits[#lits + 1] = literal(store, col, row[cid])
          if keys ~= names then
            keys[#keys + 1] = names[cid]
          end
        end
      end
      local new = cst.append(store.fmt, doc, keys, lits)
      store.recof[row] = new
      local copy = {}
      for cid = 1, #def.columns do
        copy[cid] = row[cid]
      end
      store.orig[new] = copy
      changed = true
    end
  end
  return changed or store.new == true or store.altered == true
end

-- A document copied, node for node (values' decoded data shared): ALTER TABLE edits the
-- copy, the old store keeps its own.
local function copy_tree(t, seen)
  local c = seen[t]
  if c then
    return c
  end
  c = {}
  seen[t] = c
  for k, v in pairs(t) do
    if type(v) == "table" and k ~= "data" and getmetatable(v) == nil then
      v = copy_tree(v, seen)
    end
    c[k] = v
  end
  return c
end

---A store under a new definition (ALTER TABLE): a new store; the old one stays as it was,
---for the undo. map[cid] is the old column number of each new column, or false for one
---added (its value: value). op is the format's alter op (codec/json.lua M.alter), made on
---a copy of the document: the rows' changes not yet written are written at the commit, as
---any. file: the new store's file when it moves (RENAME TO; it is then new there).
---@param store table not lazy (Dbs:materialize)
---@param def table
---@param map (integer|false)[]
---@param value any
---@param op table?
---@param file string?
---@return table store
function M.altered(store, def, map, value, op, file)
  local new, _ = {}, store.rows -- (a streamed table's are loaded now)
  for k, v in pairs(store) do
    new[k] = v
  end
  new.def, new.idx, new.ord, new.ord_last, new.check_order_of = def, {}, nil, nil, nil
  new.maxid, new.keep = nil, nil
  if file then
    new.file, new.new, new.source = file, true, nil
  end
  local function remap(row)
    local r = {}
    for cid, o in ipairs(map) do
      if o then
        r[cid] = row[o]
      else
        r[cid] = value
      end
    end
    return r
  end
  local rows, old = {}, store.history and {} or nil
  new.rows, new.history = rows, old
  local fmt = store.fmt
  if not (fmt and fmt.level == "cst" and store.doc) then
    for i, row in ipairs(store.rows) do
      rows[i] = remap(row)
    end
    for i, row in ipairs(old and store.history or {}) do
      old[i] = remap(row)
    end
    return new
  end
  local seen = {}
  local doc = copy_tree(store.doc, seen)
  new.doc = doc
  if op then
    if not fmt.alter then
      E.raise(
        "UNSUPPORTED",
        "the %s format cannot %s a column (its extension has no alter hook)",
        fmt.name or "?",
        op.op
      )
    end
    if op.op == "add" then
      op.literal = literal(new, op.col, value)
    end
    local ok, err = pcall(fmt.alter, doc, op)
    new.altered = ok and err ~= false or nil -- written at the commit whatever the rows
    if not ok then
      if E.is(err) then
        error(err, 0)
      end
      E.raise("ERROR", "format %s: %s", fmt.name or "?", tostring(err))
    end
    if op.op == "rename" and doc.schema and not fmt.notes then
      require("flatql.tableschema").rename(doc.schema, op.old, op.new)
    end
  end
  new.recof, new.orig = {}, {}
  for rec, vals in pairs(store.orig) do
    local r = seen[rec]
    if r then
      new.orig[r] = remap(vals)
    end
  end
  local function copied(list, into)
    for i, row in ipairs(list) do
      local r = remap(row)
      into[i] = r
      local rec = store.recof[row]
      if rec and seen[rec] then
        new.recof[r] = seen[rec]
      end
    end
  end
  copied(store.rows, rows)
  if old then
    copied(store.history, old)
  end
  return new
end

---VACUUM (design 8.8): the store with its document written anew in the format's canonical
---layout (its rows appended to an empty document as an INSERT appends them), the format's
---vacuum hook keeping the comments; written at the commit. nil when there is nothing to
---do: a format without the hook (its comments would be lost) or that only reads. keep:
---as sync's.
---@param store table
---@param keep (fun(row: table): boolean)?
---@return table?
function M.vacuumed(store, keep)
  local fmt = store.fmt
  if not fmt or fmt.level == "readonly" then
    return nil
  end
  if fmt.tidy and store.doc then -- (a sheet keeps its looks)
    local map = {}
    for cid in ipairs(store.def.columns) do
      map[cid] = cid
    end
    local copy = M.altered(store, store.def, map)
    fmt.tidy(copy.doc)
    copy.altered = true
    return copy
  end
  local new = {}
  for k, v in pairs(store) do
    new[k] = v
  end
  new.altered = true
  if fmt.level ~= "cst" then
    return new -- written whole from the rows at every commit: canonical already
  end
  if not fmt.vacuum or not (store.doc and store.doc.records) then
    return nil
  end
  local ctx = { file = store.file, options = M.options(fmt, store.def.format_options, true) }
  local doc, finish = fmt.vacuum(store.doc, M.column_names(store.def), ctx)
  new.doc, new.recof, new.orig = doc, {}, {}
  M.sync(new, keep)
  if finish then
    local row_of = {}
    for row, rec in pairs(new.recof) do
      row_of[rec] = row
    end
    local olds = {}
    for i, rec in ipairs(doc.records) do
      local row = row_of[rec]
      olds[i] = row and store.recof[row] or false
    end
    finish(olds)
  end
  return new
end

---What a store's file says of its table: its members but the rows, a tree; nil when it is only
---records.
---@param store table
---@return table?
function M.schema(store)
  local part = store.lazy and store.around or store.doc
  local fmt = store.fmt
  return part and fmt and (fmt.describe or fmt.notes) and part.schema or nil
end

---Write other members into the text around a store's rows (the format's describe); the rows are
---not read. Returns whether the text changed, and all of it when the store is lazy.
---@param store table one M.schema gives a tree for
---@param members table[] { key, node or false }
---@return boolean changed, string? text
function M.describe(store, members)
  local part = store.lazy and store.around or store.doc
  local head, tail = store.fmt.describe(part.head, part.tail, members)
  local text
  if head == part.head and tail == part.tail then
    return false
  elseif store.lazy then
    text = head .. store.source:sub(#part.head + 1, #store.source - #part.tail) .. tail
  end
  if part.rows_at then -- (YAML: where an empty table's [] goes)
    part.rows_at = part.rows_at + #head - #part.head
  end
  part.head, part.tail = head, tail
  local old, schema, named = part.schema, { t = "o", keys = {}, map = {} }, {}
  local function put(key, node)
    if node then
      schema.keys[#schema.keys + 1] = key
      schema.map[key] = node
    end
  end
  for _, m in ipairs(members) do
    put(m[1], m[2])
    named[m[1]] = true
  end
  for _, k in ipairs(old.keys) do
    put(k, not named[k] and old.map[k])
  end
  part.schema = schema
  return true, text
end

---The rows of a system table that a commit would write, those it would remove and what the
---changed ones were: which tables they are of (databases.lua).
---@param store table with its CST
---@return table[]
function M.changes(store)
  local out, live = {}, {}
  for _, row in ipairs(store.rows) do
    local rec = store.recof[row]
    local orig = rec and store.orig[rec]
    if rec then
      live[rec] = true
    end
    local changed = not orig
    for cid = 1, orig and #store.def.columns or 0 do
      changed = changed or not same(orig[cid], row[cid])
    end
    if changed then
      out[#out + 1] = row
      out[#out + 1] = orig
    end
  end
  for rec, orig in pairs(store.orig) do
    if not live[rec] then
      out[#out + 1] = orig
    end
  end
  return out
end

---The text of a store's document; a rewrite format's: its rows encoded.
function M.text(store)
  local fmt = store.fmt
  if fmt.level ~= "cst" then
    local rows = sysversion.all(store)
    if store.keep then
      local kept = {}
      for _, row in ipairs(rows) do
        if store.keep(row) then
          kept[#kept + 1] = row
        end
      end
      rows = kept
    end
    return fmt.encode(
      M.column_names(store.def),
      file_rows(store.def, rows),
      { file = store.file, options = M.options(fmt, store.def.format_options, true) }
    )
  end
  return fmt.serialize(store.doc)
end

return M
