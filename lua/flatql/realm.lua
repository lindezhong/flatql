-- The realm (ARCHITECTURE.md#functions-and-collations): functions, aggregates and
-- collations by name, the command line's output modes and the file formats by extension.
-- Each one is a descriptor table in its own file (design 16.12, 16.13):
-- functions/<name>.lua, aggregates/<name>.lua, collations/<name>.lua, cli/modes/<name>.lua,
-- table_functions/<name>.lua,
-- formats/<ext>/init.lua, named by the file. A format's file may be an alias,
-- { alias = "yaml" }: another extension of that format (16.9).
--
-- Enabled extensions (extension.lua) add their objects: each is registered by name when
-- the package is enabled (from its provides) and loaded when first used. A realm belongs
-- to one handle: what one enables, another does not see.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local extension = require("flatql.extension")
local xtype = require("flatql.xtype")

local NULL = T.NULL
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")

-- The built-in names (a module per name; listed so that a missing one is not a typo).
M.BUILTIN = {
  functions = {
    "abs",
    "acos",
    "acosh",
    "age",
    "asin",
    "asinh",
    "atan",
    "atan2",
    "atanh",
    "btrim",
    "ceil",
    "ceiling",
    "changes",
    "char",
    "char_length",
    "character_length",
    "coalesce",
    "col_description",
    "concat",
    "concat_ws",
    "cos",
    "cosh",
    "current_date",
    "current_time",
    "current_timestamp",
    "currval",
    "date",
    "date_part",
    "date_trunc",
    "datetime",
    "degrees",
    "exp",
    "floor",
    "format",
    "glob",
    "greatest",
    "hex",
    "ifnull",
    "instr",
    "json",
    "json_array",
    "json_array_insert",
    "json_array_length",
    "json_error_position",
    "json_extract",
    "json_insert",
    "json_object",
    "json_patch",
    "json_pretty",
    "json_quote",
    "json_remove",
    "json_replace",
    "json_set",
    "json_type",
    "json_valid",
    "jsonb",
    "jsonb_array",
    "jsonb_array_insert",
    "jsonb_extract",
    "jsonb_insert",
    "jsonb_object",
    "jsonb_patch",
    "jsonb_remove",
    "jsonb_replace",
    "jsonb_set",
    "julianday",
    "justify_days",
    "justify_hours",
    "justify_interval",
    "last_insert_rowid",
    "lastval",
    "least",
    "length",
    "like",
    "likelihood",
    "likely",
    "ln",
    "localtime",
    "localtimestamp",
    "log",
    "log10",
    "log2",
    "lower",
    "lpad",
    "ltrim",
    "make_date",
    "make_interval",
    "make_time",
    "make_timestamp",
    "make_timestamptz",
    "max",
    "min",
    "mod",
    "nextval",
    "normalize",
    "nullif",
    "obj_description",
    "octet_length",
    "overlay",
    "pi",
    "pow",
    "power",
    "printf",
    "quote",
    "radians",
    "random",
    "randomblob",
    "replace",
    "round",
    "rpad",
    "rtrim",
    "setval",
    "sign",
    "sin",
    "sinh",
    "soundex",
    "sqlite_compileoption_get",
    "sqlite_compileoption_used",
    "sqlite_source_id",
    "sqlite_version",
    "sqrt",
    "strftime",
    "substr",
    "substring",
    "tan",
    "tanh",
    "time",
    "timediff",
    "total_changes",
    "trim",
    "trunc",
    "typeof",
    "unhex",
    "unicode",
    "unistr",
    "unistr_quote",
    "unixepoch",
    "unlikely",
    "upper",
    "width_bucket",
    "cardinality",
    "trim_array",
    "zeroblob",
  },
  aggregates = {
    "any",
    "any_value",
    "array_agg",
    "collect",
    "fusion",
    "intersection",
    "avg",
    "bool_and",
    "bool_or",
    "count",
    "corr",
    "covar_pop",
    "covar_samp",
    "every",
    "group_concat",
    "json_arrayagg",
    "json_group_array",
    "json_group_object",
    "json_objectagg",
    "xmlagg",
    "jsonb_group_array",
    "jsonb_group_object",
    "listagg",
    "max",
    "median",
    "min",
    "percentile",
    "percentile_cont",
    "percentile_disc",
    "regr_avgx",
    "regr_avgy",
    "regr_count",
    "regr_intercept",
    "regr_r2",
    "regr_slope",
    "regr_sxx",
    "regr_sxy",
    "regr_syy",
    "some",
    "stddev_pop",
    "stddev_samp",
    "string_agg",
    "sum",
    "total",
    "var_pop",
    "var_samp",
  },
  collations = { "binary", "c", "nocase", "rtrim", "ucs_basic" },
  ["cli.modes"] = { "csv", "json", "line", "list", "table", "yaml" },
  formats = { "csv", "json", "jsonc", "xlsm", "xlsx", "yaml", "yml" },
  types = {},
  index_types = { "hash", "ordered" },
  table_functions = { "generate_series", "json_each", "json_tree", "jsonb_each", "jsonb_tree" },
  fdw = { "file_fdw_handler", "file_fdw_validator", "flatql_fdw_handler", "flatql_fdw_validator" },
}

-- The formats by extension: each canonical descriptor named (d.name: its directory), an
-- alias the descriptor it names.
local function formats(found)
  local out = {}
  for ext, d in pairs(found) do
    local seen = {}
    local name = ext
    while d.alias do
      if seen[d.alias] or not found[d.alias] then
        E.raise("ERROR", "format %s: bad alias %s", ext, tostring(d.alias))
      end
      seen[d.alias] = true
      name, d = d.alias, found[d.alias]
    end
    d.name = name
    out[ext] = d
  end
  return out
end

local function load(kind)
  local out = {}
  for _, name in ipairs(M.BUILTIN[kind]) do
    local d = require("flatql." .. kind .. "." .. name)
    if not d.alias then
      d.name = kind == "collations" and d.name or name
    end
    d.trusted = true
    out[name] = d
  end
  return out
end

local Realm = {}
Realm.__index = Realm

-- An extension's kind of object -> the realm's table of them.
local TABLE = {
  functions = "functions",
  aggregates = "aggregates",
  collations = "collations",
  ["cli/modes"] = "modes",
  formats = "formats",
  types = "types",
  index_types = "index_types",
  table_functions = "table_functions",
  fdw = "fdw",
}

---A realm with the built-in functions, aggregates, collations, modes and formats.
---@param opts table? { extension_path (string[]), fs = function returning the fs backend }
---@return table
function M.new(opts)
  opts = opts or {}
  local self = setmetatable({
    functions = load("functions"),
    aggregates = load("aggregates"),
    collations = load("collations"),
    modes = load("cli.modes"),
    formats = formats(load("formats")),
    types = {},
    index_types = load("index_types"),
    table_functions = load("table_functions"),
    fdw = load("fdw"),
    packages = {}, -- enabled extensions by name, in the order enabled (order)
    order = {},
    unavailable = {}, -- declared extensions that could not be enabled: name -> { version, reason }
    notices = {}, -- for the handle to give its user (open's on_event, db:events())
    generation = 0, -- changes when an extension is enabled or disabled
    pending = {}, -- [table][name] = package: provided, not loaded yet
    extension_path = opts.extension_path or {},
    fs_of = opts.fs,
  }, Realm)
  for _, t in pairs(TABLE) do
    self.pending[t] = {}
  end
  return self
end

-- The error code a failing hook of an extension's format raises (a message without one):
-- reading a file it cannot read is a corrupt file, writing a value it cannot hold a
-- mismatch.
local HOOK_CODE = { parse = "CORRUPT", decode = "CORRUPT", encode_value = "MISMATCH" }

-- An extension's format with its hooks guarded: an error that is not a flatql.Error
-- becomes one, "format txt: message".
local function guard_format(d, name)
  for k, f in pairs(d) do
    if type(f) == "function" then
      local function pack(...)
        return { n = select("#", ...), ... }
      end
      d[k] = function(...)
        local r = pack(pcall(f, ...))
        if not r[1] then
          local err = r[2]
          if type(err) == "table" then
            error(err, 0)
          end
          local msg = tostring(err):gsub("^[^:\n]*:%d+: ", "")
          E.raise(HOOK_CODE[k] or "ERROR", "format %s: %s", name, msg)
        end
        return unpack(r, 2, r.n)
      end
    end
  end
end

-- An extension's index type with its callbacks guarded: "index type trigram: message".
local function guard_index_type(d, name)
  local function pack(...)
    return { n = select("#", ...), ... }
  end
  for k, f in pairs(d) do
    if type(f) == "function" then
      d[k] = function(...)
        local r = pack(pcall(f, ...))
        if not r[1] then
          local err = r[2]
          if type(err) == "table" then
            error(err, 0)
          end
          local msg = tostring(err):gsub("^[^:\n]*:%d+: ", "")
          E.raise("ERROR", "index type %s: %s", name, msg)
        end
        return unpack(r, 2, r.n)
      end
    end
  end
end

-- The object of a kind by name: built in, loaded, or provided by an enabled package and
-- loaded now.
local function get(self, t, name)
  local d = self[t][name]
  if d ~= nil then
    return d
  end
  local pkg = self.pending[t][name]
  if not pkg then
    return nil
  end
  local kind = pkg.kinds[t]
  d = extension.load_object(self:fs(), pkg.env, pkg, kind, name)
  extension.check_object(pkg, kind, name, d)
  if t == "formats" then
    if d.alias then
      local target = get(self, t, d.alias)
      if not target then
        E.raise("ERROR", "extension %s: format %s: bad alias %s", pkg.name, name, d.alias)
      end
      d = target
    else
      d.name = name
      guard_format(d, name)
    end
  else
    d.name = name
    if t == "index_types" then
      guard_index_type(d, name)
    end
  end
  d.trusted, d.extension = false, pkg.name
  self[t][name] = d
  self.pending[t][name] = nil
  return d
end

---The file system backend extensions are read with.
function Realm:fs()
  local fs = self.fs_of and self.fs_of()
  if not fs then
    E.raise("ERROR", "no file system to read extensions from")
  end
  return fs
end

---The format of a file extension (case-insensitive), or nil. d.name is the format's name
---(yaml for .yml).
---@param ext string
---@return table?
function Realm:format(ext)
  return get(self, "formats", ext:lower())
end

---An index type by name (case-insensitive): ordered, hash, or an enabled extension's; nil
---when none (design 16.13).
---@param name string
---@return table?
function Realm:index_type(name)
  return get(self, "index_types", name:lower())
end

---An extension's data type by name (case-insensitive), or nil (design 16.10).
---@param name string
---@return table?
function Realm:type(name)
  return get(self, "types", name:lower())
end

---The extensions of the files that are tables, and of those that are databases (workbooks) unless
---only tables are asked for, sorted.
---@param tables boolean?
---@return string[]
function Realm:format_extensions(tables)
  local out = {}
  for ext, d in pairs(self.formats) do
    if not (tables and d.container) then
      out[#out + 1] = ext
    end
  end
  for ext in pairs(self.pending.formats) do
    out[#out + 1] = ext
  end
  table.sort(out)
  return out
end

-- Whether a name of a kind is flatql's own.
local function builtin(t, name)
  local kind = t == "modes" and "cli.modes" or t
  for _, n in ipairs(M.BUILTIN[kind]) do
    if n == name then
      return true
    end
  end
  return false
end

---What a "no such ..." error adds when declared extensions could not be enabled: they may
---be what provided it.
---@return string
function Realm:unavailable_hint()
  local names = {}
  for n in pairs(self.unavailable) do
    names[#names + 1] = n
  end
  if #names == 0 then
    return ""
  end
  table.sort(names)
  local parts = {}
  for i, n in ipairs(names) do
    parts[i] = self.unavailable[n].reason
  end
  return " (unavailable: " .. table.concat(parts, "; ") .. ")"
end

---The extension that provides an object of a kind (functions, aggregates, collations,
---modes, formats), or nil (flatql's own, or none).
---@param t string
---@param name string
---@return string?
function Realm:owner(t, name)
  name = name:lower()
  local pkg = self.pending[t][name]
  if pkg then
    return pkg.name
  end
  local d = self[t][name]
  return d and d.extension or nil
end

---Disable an enabled extension (an undone CREATE EXTENSION or LOAD, DROP EXTENSION): its
---objects are gone from the realm. What it required stays.
---@param name string
function Realm:disable(name)
  name = name:lower()
  local pkg = self.packages[name]
  if not pkg then
    return
  end
  for _, p in ipairs(pkg.provides) do
    local t = TABLE[p.kind]
    if self.pending[t][p.name] == pkg then
      self.pending[t][p.name] = nil
    end
    local d = self[t][p.name]
    if d and d.extension == name then
      self[t][p.name] = nil
    end
  end
  -- An alias format's other names.
  for ext, d in pairs(self.formats) do
    if d.extension == name then
      self.formats[ext] = nil
    end
  end
  self.packages[name] = nil
  self.generation = self.generation + 1
  for i, n in ipairs(self.order) do
    if n == name then
      table.remove(self.order, i)
      break
    end
  end
end

---Enable an extension: find its package in the search path, check what it provides (not
---flatql's names, nor another enabled package's; its files, when they can be listed), and
---register its objects. Its requires are enabled first. scope: "session" (LOAD: no file
---format, which changes what data means: CREATE EXTENSION) or "declared".
---@param name string
---@param scope "session"|"declared"
---@param seen table? (the requires being enabled, against cycles)
---@return table package
function Realm:enable(name, scope, seen)
  name = name:lower()
  local have = self.packages[name]
  if have then
    if scope == "declared" then
      have.scope = "declared"
    end
    return have
  end
  seen = seen or {}
  if seen[name] then
    E.raise("ERROR", "extension %s requires itself (through its requires)", name)
  end
  seen[name] = true
  local fs = self:fs()
  local pkg = extension.find(fs, self.extension_path, name)
  if not pkg then
    E.raise(
      "ERROR",
      "extension %s is not in the search path (%s)",
      name,
      #self.extension_path > 0 and table.concat(self.extension_path, ", ") or "none given"
    )
  end
  ---@cast pkg -nil
  for _, req in ipairs(pkg.requires) do
    local u = self.unavailable[req:lower()]
    if u then
      E.raise("ERROR", "extension %s requires %s, which is unavailable: %s", name, req, u.reason)
    end
    self:enable(req, scope, seen)
  end
  local found = extension.scan(fs, pkg)
  local ids = {}
  pkg.kinds = {}
  for _, p in ipairs(pkg.provides) do
    ids[p.id] = true
    local t = TABLE[p.kind]
    pkg.kinds[t] = p.kind
    if scope == "session" and (t == "formats" or t == "types" or t == "index_types") then
      E.raise(
        "ERROR",
        "extension %s provides the %s %s, which changes what data means: " .. "CREATE EXTENSION %s",
        name,
        t == "formats" and "file format" or t == "types" and "data type" or "index type",
        p.name,
        name
      )
    elseif builtin(t, p.name) then
      E.raise("ERROR", "extension %s: %s is flatql's own", name, p.id)
    end
    local other = self.pending[t][p.name] or (self[t][p.name] and self[t][p.name].extension)
    if other then
      E.raise(
        "ERROR",
        "extension %s: %s is also provided by extension %s",
        name,
        p.id,
        type(other) == "table" and other.name or other
      )
    end
    if found and not found[p.id] then
      E.raise("ERROR", "extension %s provides %s, which it has no file for", name, p.id)
    end
  end
  for id in pairs(found or {}) do
    if not ids[id] then
      E.raise("ERROR", "extension %s has %s, which its provides does not list", name, id)
    end
  end
  for _, p in ipairs(pkg.provides) do
    self.pending[TABLE[p.kind]][p.name] = pkg
  end
  pkg.scope = scope
  pkg.env = extension.environment(fs, self.packages)
  self.packages[name] = pkg
  self.order[#self.order + 1] = name
  self.generation = self.generation + 1
  return pkg
end

-- Whether a descriptor takes n arguments: nargs is a count, -1 (any number, at least
-- min_nargs) or a list of counts.
local function takes(d, n)
  local a = d.nargs
  if type(a) == "table" then
    for _, k in ipairs(a) do
      if k == n then
        return true
      end
    end
    return false
  elseif a == -1 then
    return n >= (d.min_nargs or 0)
  end
  return a == n
end

---The function a call names, with n arguments: "aggregate" or "scalar" and its descriptor.
---An aggregate wins over a function of the same name (min(x) and min(x, y), as SQLite).
---@param name string as written
---@param n integer
---@return "aggregate"|"scalar", table
function Realm:find_function(name, n)
  local key = name:lower()
  local agg, fn = get(self, "aggregates", key), get(self, "functions", key)
  agg = agg or require("flatql.hypothetical").find(key)
  if agg and takes(agg, n) then
    return "aggregate", agg
  elseif fn and takes(fn, n) then
    return "scalar", fn
  elseif agg or fn then
    E.raise("ERROR", "wrong number of arguments to function %s()", name)
  end
  ---@diagnostic disable-next-line: missing-return (E.raise does not return)
  E.raise("ERROR", "no such function: %s%s", name, self:unavailable_hint())
end

---Whether a scalar or aggregate function of this name exists (of any number of arguments).
---@param name string
---@return boolean
function Realm:has_function(name)
  local key = name:lower()
  return get(self, "aggregates", key) ~= nil or get(self, "functions", key) ~= nil
end

---A table-valued function by name (case-insensitive), or nil.
---@param name string
---@return table?
function Realm:table_function(name)
  return get(self, "table_functions", name:lower())
end

---A foreign-data wrapper's handler or validator by name (case-insensitive): a module of
---the kind fdw (built in, or an enabled extension's); nil when none.
---@param name string
---@return table?
function Realm:fdw_routine(name)
  return get(self, "fdw", name:lower())
end

-- CHAR(n)'s ordering: the collation of a column of the type that declares none. RTRIM's, so the
-- spaces a value is padded with, which a file may lack, make no difference; pad: a comparison
-- with a column of another character type is this one too (planner collation).
local rtrim = require("flatql.collations.rtrim")
local CHAR = { name = "type:char", compare = rtrim.compare, key = rtrim.key, pad = true }

---A collation by name (case-insensitive).
---@param name string
---@return table
function Realm:collation(name)
  if name == "type:char" then
    return CHAR
  end
  local of = name:match("^pad:(.+)$")
  if of then
    return require("flatql.collation").padded(self:collation(of))
  end
  local tname = xtype.collation_type(name)
  if tname then
    local d = self:type(tname)
    if d and d.compare then
      return xtype.collation(d, tname) -- a data type's ordering (design 16.10)
    end
  end
  local c = get(self, "collations", name:lower())
  if not c then
    E.raise("ERROR", "no such collation sequence: %s%s", name, self:unavailable_hint())
  end
  ---@cast c -nil
  return c
end

---The names of a kind's objects, built in and of enabled extensions, sorted (PRAGMA
---function_list, collation_list).
---@param t string the realm's table: functions, aggregates, collations, ...
---@return string[]
function Realm:names(t)
  local out = {}
  for n in pairs(self[t]) do
    out[#out + 1] = n
  end
  for n in pairs(self.pending[t]) do
    if self[t][n] == nil then
      out[#out + 1] = n
    end
  end
  table.sort(out)
  return out
end

---A kind's object by name (case-insensitive), loaded when an extension provides it, or nil.
---@param t string
---@param name string
---@return table?
function Realm:descriptor(t, name)
  return get(self, t, name:lower())
end

---The names of the command line's output modes, sorted (built in, and enabled extensions').
---@return string[]
function Realm:mode_names()
  local out = {}
  for n in pairs(self.modes) do
    out[#out + 1] = n
  end
  for n in pairs(self.pending.modes) do
    out[#out + 1] = n
  end
  table.sort(out)
  return out
end

---A command-line output mode (design 16.12: header, row, footer), or nil.
---@param name string
---@return table?
function Realm:mode(name)
  return get(self, "modes", name:lower())
end

-- An error raised by a function becomes an SQL error named after it (design 16.12).
local function rethrow(d, err)
  if type(err) == "table" then
    error(err, 0) -- already a flatql.Error
  end
  local msg = tostring(err):gsub("^[^:\n]*:%d+: ", "")
  E.raise("ERROR", "%s: %s", d.name, msg)
end

-- A value a function returned: built-in ones return flatql values, others Lua values
-- read as bound parameters are (design 13.7).
local function result(d, v)
  if v == nil then
    return NULL
  elseif d.trusted then
    return v
  end
  return T.fromlua(v)
end

---Call a scalar function with n arguments.
---@param d table the descriptor
---@param ctx table { types, name, collate? }
---@param args table
---@param n integer
---@return flatql.Value
function M.call(d, ctx, args, n)
  if d.returns_null_on_null then
    for i = 1, n do
      if args[i] == NULL then
        return NULL
      end
    end
  end
  if d.trusted then
    return result(d, d.fn(ctx, unpack(args, 1, n)))
  end
  local ok, v = pcall(d.fn, ctx, unpack(args, 1, n))
  if not ok then
    rethrow(d, v)
  end
  return result(d, v)
end

---The rows of a table-valued function: a list or an iterator of rows, each a list of its
---columns' values then (optionally) its parameters'. args[i] is the i-th parameter's
---value, nil when it is not given. An extension's values are Lua values, read as bound
---parameters are.
---@param d table the descriptor
---@param ctx table { types, name, constraints }
---@param args table
---@return fun(): table?
function M.table_rows(d, ctx, args)
  local ok, r = pcall(d.rows, ctx, args)
  if not ok then
    rethrow(d, r)
  end
  local list, k = nil, 0
  if type(r) == "table" then
    list = r
  elseif type(r) ~= "function" then
    E.raise("ERROR", "%s: rows returns a list or an iterator of rows", d.name)
  end
  return function()
    local row
    if list then
      k = k + 1
      row = list[k]
    elseif d.trusted then
      row = r()
    else
      local good, x = pcall(r)
      if not good then
        rethrow(d, x)
      end
      row = x
    end
    if row ~= nil and not d.trusted then
      if type(row) ~= "table" then
        E.raise("ERROR", "%s: a row is a list of values", d.name)
      end
      local out, nc = {}, #d.columns
      for i = 1, nc + #d.params do
        local v = row[i]
        if v ~= nil then
          out[i] = T.fromlua(v)
        elseif i <= nc then
          out[i] = NULL -- a parameter's column left out is its argument (the caller's)
        end
      end
      for _, name in ipairs(d.passes or {}) do
        out[name] = row[name] -- a row of a table argument passed through (ptf.lua)
      end
      row = out
    end
    return row
  end
end

---The columns of a polymorphic table function's own for a call (ptf.lua): { name, type? }...
---@param d table
---@param ctx table
---@param args table what is known of them when the call is planned
---@return table[]
function M.table_columns(d, ctx, args)
  local list = d.columns
  if type(list) == "function" then
    local ok, r = pcall(list, ctx, args)
    if not ok then
      rethrow(d, r)
    end
    list = r
  end
  if type(list) ~= "table" then
    E.raise("ERROR", "%s: columns gives a list of columns", d.name)
  end
  local out = {}
  for i, c in ipairs(list) do
    out[i] = type(c) == "table" and { name = c.name, type = c.type } or { name = c }
    local ty = out[i].type
    if type(out[i].name) ~= "string" or ty ~= nil and type(ty) ~= "string" then
      E.raise("ERROR", "%s: a column is a name, or { name =, type = }", d.name)
    end
  end
  return out
end

---Check the parameters a call of a table-valued function gives (given[i]: the i-th is).
function M.table_check(d, ctx, given)
  if d.check then
    local ok, err = pcall(d.check, ctx, given)
    if not ok then
      rethrow(d, err)
    end
  end
end

---Start an aggregate: its first state.
function M.init(d, ctx)
  if d.trusted then
    return d.init(ctx)
  end
  local ok, s = pcall(d.init, ctx)
  if not ok then
    rethrow(d, s)
  end
  return s
end

---One row of an aggregate: the new state, and whether this row is the one the aggregate
---chose (min and max: the row bare columns are read from, select.c).
function M.step(d, ctx, state, args, n)
  if d.trusted then
    return d.step(ctx, state, unpack(args, 1, n))
  end
  local ok, s = pcall(d.step, ctx, state, unpack(args, 1, n))
  if not ok then
    rethrow(d, s)
  end
  return s, false
end

---A row leaving a window's frame (window.c xInverse): the state without it, or nil when the
---aggregate cannot take it out exactly (the frame is then computed anew).
function M.inverse(d, ctx, state, args, n)
  if d.trusted then
    return d.inverse(ctx, state, unpack(args, 1, n))
  end
  local ok, s = pcall(d.inverse, ctx, state, unpack(args, 1, n))
  if not ok then
    rethrow(d, s)
  end
  return s
end

---The aggregate's current value, its state kept for more rows (window.c xValue); a built-in
---aggregate's final leaves its state as it was.
function M.value(d, ctx, state)
  local f = d.value or d.final
  if d.trusted then
    return result(d, f(ctx, state))
  end
  local ok, v = pcall(f, ctx, state)
  if not ok then
    rethrow(d, v)
  end
  return result(d, v)
end

---The result of an aggregate.
function M.final(d, ctx, state)
  if d.trusted then
    return result(d, d.final(ctx, state))
  end
  local ok, v = pcall(d.final, ctx, state)
  if not ok then
    rethrow(d, v)
  end
  return result(d, v)
end

return M
