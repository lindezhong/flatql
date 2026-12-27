-- Extensions (design 16): packages of functions, aggregates, collations, command-line
-- output modes and file formats, found by name in a search path the caller gives
-- (open's extension_path, FLATQL_EXTENSION_PATH, the CLI's -ext-dir) and never in the data
-- directory. A package is a directory named after it:
--
--   textkit/textkit.control           comment, version, flatql_api, requires, compatible,
--                                     provides (PG's key = 'value' lines, parsed only)
--   textkit/lua/flatql/functions/slugify.lua      an object, named by its file
--   textkit/lua/flatql/formats/txt/init.lua       a format, named by its directory
--   textkit/lua/textkit/util.lua      the package's own module: require("textkit.util")
--
-- Its code runs in an environment of its own (globals read through to _G, written to the
-- environment), whose require finds the package's modules first: flatql's package.path and
-- globals do not change. Objects load when first used (realm.lua).
local M = {}

local E = require("flatql.error")

M.API = 1

-- The kinds of objects a package may provide (provides = 'functions/slugify, ...'), and
-- where each one's file is.
M.KINDS = {
  functions = "lua/flatql/functions/%s.lua",
  aggregates = "lua/flatql/aggregates/%s.lua",
  collations = "lua/flatql/collations/%s.lua",
  ["cli/modes"] = "lua/flatql/cli/modes/%s.lua",
  formats = "lua/flatql/formats/%s/init.lua",
  types = "lua/flatql/types/%s/init.lua",
  index_types = "lua/flatql/index_types/%s/init.lua",
  table_functions = "lua/flatql/table_functions/%s.lua",
  fdw = "lua/flatql/fdw/%s.lua",
}

local function join(a, b)
  if a:sub(-1) == "/" or a:sub(-1) == "\\" then
    return a .. b
  end
  return a .. "/" .. b
end
M.join = join

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function list(s)
  local out = {}
  for item in (s or ""):gmatch("[^,]+") do
    item = trim(item)
    if item ~= "" then
      out[#out + 1] = item
    end
  end
  return out
end

---The search path: the option's directories (a string or a list), then
---FLATQL_EXTENSION_PATH's (':' between them; ';' on Windows).
---@param opt string|string[]|nil
---@return string[]
function M.search_path(opt)
  local out = {}
  if type(opt) == "string" then
    out[1] = opt
  elseif type(opt) == "table" then
    for _, d in ipairs(opt) do
      out[#out + 1] = d
    end
  end
  local env = os.getenv("FLATQL_EXTENSION_PATH")
  if env and env ~= "" then
    local sep = package.config:sub(1, 1) == "\\" and ";" or ":"
    for d in env:gmatch("[^" .. sep .. "]+") do
      out[#out + 1] = d
    end
  end
  return out
end

---A .control file's settings (PostgreSQL's format: key = 'value', # comments), checked.
---@param text string
---@param file string for errors
---@return table
function M.parse_control(text, file)
  local kv = {}
  local n = 0
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    local l = trim((line:gsub("\r$", "")))
    if l ~= "" and l:sub(1, 1) ~= "#" then
      local k, v = l:match("^([%a_][%w_]*)%s*=%s*(.-)%s*$")
      if v then
        local q = v:match("^'(.*)'%s*$") or v:match("^'(.*)'%s*#.*$")
        if q then
          v = q:gsub("''", "'")
        else
          v = trim((v:gsub("%s#.*$", "")))
        end
      end
      if not k then
        E.raise("ERROR", "%s:%d: expected key = 'value'", file, n)
      end
      kv[k] = v
    end
  end
  local api = tonumber(kv.flatql_api)
  if kv.version == nil or kv.version == "" then
    E.raise("ERROR", "%s: no version", file)
  elseif not M.version_name(kv.version) then
    E.raise(
      "ERROR",
      "%s: bad version name %s (no --, not starting or ending with -)",
      file,
      kv.version
    )
  elseif api ~= M.API then
    E.raise(
      "ERROR",
      "%s: flatql_api %s is not supported (this flatql has %d)",
      file,
      tostring(kv.flatql_api),
      M.API
    )
  end
  local provides = {}
  for _, p in ipairs(list(kv.provides)) do
    local kind, name = p:match("^(.+)/([^/]+)$")
    if not (kind and M.KINDS[kind]) or name:find("[^%w_]") then
      E.raise("ERROR", "%s: provides %s: not kind/name (functions, aggregates, ...)", file, p)
    end
    provides[#provides + 1] = { kind = kind, name = name:lower(), id = kind .. "/" .. name:lower() }
  end
  return {
    comment = kv.comment,
    version = kv.version,
    flatql_api = api,
    requires = list(kv.requires),
    compatible = list(kv.compatible),
    upgrades = list(kv.upgrades), -- the steps, for a backend that cannot list upgrade/
    provides = provides,
  }
end

---The package of an extension in the search path (the first directory that has it), or
---nil.
---@param fs table
---@param path string[]
---@param name string
---@return table? { name, dir, control fields... }
function M.find(fs, path, name)
  if not name:find("^[%w_%-]+$") then
    E.raise("ERROR", "bad extension name: %s", name)
  end
  for _, d in ipairs(path) do
    local dir = join(d, name)
    local file = join(dir, name .. ".control")
    if fs.exists(file) == "file" then
      local text, err = fs.read(file)
      if not text then
        E.raise("IOERR", "%s", tostring(err))
      end
      local ext = M.parse_control(text, file)
      ext.name, ext.dir, ext.control = name, dir, file
      return ext
    end
  end
  return nil
end

---A Lua chunk compiled in env (Lua 5.1 / LuaJIT: set the function's environment; 5.2+:
---load's env argument).
local set_env, load_string = rawget(_G, "setfenv"), rawget(_G, "loadstring")
local function compile(text, chunkname, env)
  if set_env then
    local f, err = load_string(text, chunkname)
    if f then
      set_env(f, env)
    end
    return f, err
  end
  return (load --[[@as function]])(text, chunkname, "t", env)
end

---The environment an extension's code runs in: its own globals over _G, and a require
---that finds modules of the enabled packages (lua/<module path>.lua) before flatql's.
---@param fs table
---@param packages table name -> package (the realm's enabled ones)
---@return table env
function M.environment(fs, packages)
  local env = setmetatable({}, { __index = _G })
  local loaded = {}
  env.require = function(mod)
    if loaded[mod] ~= nil then
      return loaded[mod]
    end
    local top = mod:match("^([^.]+)")
    local pkg = packages[top]
    if pkg then
      local file = join(pkg.dir, "lua/" .. mod:gsub("%.", "/") .. ".lua")
      local what = fs.exists(file)
      if what ~= "file" then
        file = join(pkg.dir, "lua/" .. mod:gsub("%.", "/") .. "/init.lua")
        what = fs.exists(file)
      end
      if what == "file" then
        local text = assert(fs.read(file))
        local f, err = compile(text, "@" .. file, env)
        if not f then
          error(err, 2)
        end
        local v = f(mod)
        if v == nil then
          v = true
        end
        loaded[mod] = v
        return v
      end
    end
    return require(mod)
  end
  return env
end

---Whether a version name is one (PostgreSQL's rule, extend.sgml: no "--", no "-" at either
---end); versions have no order.
---@param v string
---@return boolean
function M.version_name(v)
  return v ~= "" and not v:find("--", 1, true) and v:sub(1, 1) ~= "-" and v:sub(-1) ~= "-"
end

---A package's upgrade steps (design 16.5): the directories upgrade/<from>--<to>/ (or, for a
---backend that cannot list directories, its control file's upgrades = '<from>--<to>, ...'),
---each { from, to, dir }, sorted.
---@param fs table
---@param pkg table
---@return table[]
function M.steps(fs, pkg)
  local base = join(pkg.dir, "upgrade")
  local names = {}
  if fs.capabilities().listdir then
    for _, n in ipairs(fs.listdir(base) or {}) do
      if fs.exists(join(join(base, n), "init.lua")) == "file" then
        names[#names + 1] = n
      end
    end
  else
    names = pkg.upgrades or {}
  end
  table.sort(names)
  local out = {}
  for _, n in ipairs(names) do
    local from, to = n:match("^(.-)%-%-(.+)$")
    if from and M.version_name(from) and M.version_name(to) and from ~= to then
      out[#out + 1] = { from = from, to = to, name = n, dir = join(base, n) }
    end
  end
  return out
end

---Load an upgrade step's init.lua: { downgrade, row, decode_old }. Its ctx.require loads
---the step's own files (<step>/<module>.lua), in the package's environment.
---@param fs table
---@param env table
---@param pkg table
---@param step table from M.steps
---@return table
function M.load_step(fs, env, pkg, step)
  if step.d then
    return step.d
  end
  local file = join(step.dir, "init.lua")
  local text, err = fs.read(file)
  if not text then
    E.raise("ERROR", "extension %s: upgrade %s: %s", pkg.name, step.name, tostring(err))
  end
  local f, cerr = compile(text, "@" .. file, env)
  if not f then
    E.raise("ERROR", "extension %s: %s", pkg.name, tostring(cerr))
  end
  local ok, d = pcall(f, step.name)
  if not ok or type(d) ~= "table" then
    E.raise(
      "ERROR",
      "extension %s: upgrade %s: %s",
      pkg.name,
      step.name,
      ok and "init.lua does not return a table" or tostring(d)
    )
  end
  local loaded = {}
  step.require = function(mod)
    if loaded[mod] == nil then
      local path = join(step.dir, mod:gsub("%.", "/") .. ".lua")
      local t = fs.read(path)
      if not t then
        error(("upgrade %s has no %s.lua"):format(step.name, mod), 2)
      end
      local g = assert(compile(t, "@" .. path, env))
      local v = g(mod)
      loaded[mod] = v == nil and true or v
    end
    return loaded[mod]
  end
  step.d = d
  return d
end

---Load one object of a package: its descriptor table.
---@param fs table
---@param env table from M.environment
---@param pkg table
---@param kind string
---@param name string
---@return table
function M.load_object(fs, env, pkg, kind, name)
  local file = join(pkg.dir, M.KINDS[kind]:format(name))
  local text, err = fs.read(file)
  if not text then
    E.raise("ERROR", "extension %s: %s/%s: %s", pkg.name, kind, name, tostring(err))
  end
  local f, cerr = compile(text, "@" .. file, env)
  if not f then
    E.raise("ERROR", "extension %s: %s", pkg.name, tostring(cerr))
  end
  local ok, d = pcall(f, name)
  if not ok then
    E.raise("ERROR", "extension %s: %s", pkg.name, tostring(d))
  elseif type(d) ~= "table" then
    E.raise("ERROR", "extension %s: %s does not return a table", pkg.name, file)
  end
  return d
end

local REQUIRED = {
  functions = { "fn" },
  aggregates = { "step", "final" },
  collations = { "compare", "key" },
  ["cli/modes"] = { "row" },
  types = { "input" },
  index_types = { "build", "insert", "delete", "lookup" },
  table_functions = { "rows" },
}

-- The storage types a data type may be built on (design 16.10).
local STORAGE = {
  INTEGER = true,
  REAL = true,
  DECIMAL = true,
  DECFLOAT = true,
  NUMERIC = true,
  TEXT = true,
  BOOLEAN = true,
  JSON = true,
  BLOB = true,
}
local FORMAT_LEVEL = {
  cst = {
    "decode",
    "parse",
    "serialize",
    "encode_value",
    "new_record",
    "new_field",
    "prepare_append",
    "new_document",
  },
  rewrite = { "decode", "encode" },
  readonly = { "decode" },
}

---An extension's descriptor checked: the fields its kind needs (design 16.12, 16.13).
---@param pkg table
---@param kind string functions, aggregates, collations, cli/modes, formats
---@param name string
---@param d table
function M.check_object(pkg, kind, name, d)
  local need = REQUIRED[kind]
  if kind == "formats" and not d.alias then
    need = FORMAT_LEVEL[d.level or ""]
    if not need then
      E.raise(
        "ERROR",
        "extension %s: format %s: level must be cst, rewrite or readonly",
        pkg.name,
        name
      )
    end
  end
  for _, f in ipairs(need or {}) do
    if type(d[f]) ~= "function" then
      E.raise("ERROR", "extension %s: %s %s has no %s function", pkg.name, kind, name, f)
    end
  end
  if kind == "functions" or kind == "aggregates" then
    local a = d.nargs
    if type(a) ~= "number" and type(a) ~= "table" then
      E.raise("ERROR", "extension %s: %s %s has no nargs", pkg.name, kind, name)
    end
  end
  if kind == "functions" and d.returns ~= nil and type(d.returns) ~= "string" then
    E.raise("ERROR", "extension %s: function %s: returns is a type's name", pkg.name, name)
  end
  if kind == "index_types" then
    local function bad(fmt, ...)
      E.raise("ERROR", "extension %s: index type %s: " .. fmt, pkg.name, name, ...)
    end
    if type(d.operators) ~= "table" or #d.operators == 0 then
      bad("operators lists what it serves: =, <, LIKE, a function's name...")
    end
    for _, op in ipairs(d.operators) do
      if type(op) ~= "string" then
        bad("operators are strings")
      end
    end
    if d.ordered and type(d.scan) ~= "function" then
      bad("an ordered one has scan")
    end
    for _, f in ipairs({ "scan", "flush", "cost" }) do
      if d[f] ~= nil and type(d[f]) ~= "function" then
        bad("%s is a function", f)
      end
    end
  end
  if kind == "fdw" and type(d.scan) ~= "function" and type(d.validate) ~= "function" then
    E.raise(
      "ERROR",
      "extension %s: fdw %s has neither scan (a handler) nor validate (a validator)",
      pkg.name,
      name
    )
  end
  if kind == "table_functions" and require("flatql.ptf").declared(d, pkg.name, name) then
    d.polymorphic = true
  elseif kind == "table_functions" then
    local function names(f)
      local l = d[f]
      if f == "params" and l == nil then
        d.params = {}
        return
      end
      if type(l) ~= "table" or (f == "columns" and #l == 0) then
        E.raise("ERROR", "extension %s: table function %s: %s lists names", pkg.name, name, f)
      end
      for _, n in ipairs(l) do
        if type(n) ~= "string" then
          E.raise("ERROR", "extension %s: table function %s: %s are names", pkg.name, name, f)
        end
      end
    end
    names("columns")
    names("params")
  end
  if kind == "table_functions" then
    if d.check ~= nil and type(d.check) ~= "function" then
      E.raise("ERROR", "extension %s: table function %s: check is a function", pkg.name, name)
    end
  end
  if kind == "types" then
    local function bad(fmt, ...)
      E.raise("ERROR", "extension %s: type %s: " .. fmt, pkg.name, name, ...)
    end
    if type(d.storage) ~= "string" or not STORAGE[d.storage:upper()] then
      bad("storage must be INTEGER, REAL, DECIMAL, NUMERIC, TEXT, BOOLEAN, JSON or BLOB")
    end
    d.storage = d.storage:upper()
    for _, f in ipairs({ "params", "compare", "key", "to_text" }) do
      if d[f] ~= nil and type(d[f]) ~= "function" then
        bad("%s is a function", f)
      end
    end
    if (d.compare == nil) ~= (d.key == nil) then
      bad("compare and key are functions, both or neither")
    elseif d.compare and d.storage ~= "TEXT" then
      bad("compare and key order and group TEXT values: its storage must be TEXT")
    end
  end
  if kind == "aggregates" and d.inverse ~= nil then
    if type(d.inverse) ~= "function" or type(d.value) ~= "function" then
      E.raise(
        "ERROR",
        "extension %s: aggregates %s: inverse and value are functions, both or neither",
        pkg.name,
        name
      )
    end
  end
  if kind == "aggregates" and d.init == nil then
    d.init = function()
      return nil
    end
  end
end

---With a backend that lists directories: the objects a package's files provide, as
---"kind/name" ids (to check provides against).
---@param fs table
---@param pkg table
---@return table? set of ids, nil when the backend cannot list
function M.scan(fs, pkg)
  if not fs.capabilities().listdir then
    return nil
  end
  local out = {}
  for kind, pattern in pairs(M.KINDS) do
    local dir = join(pkg.dir, pattern:match("^(.*)/[^/]*%%s"))
    for _, n in ipairs(fs.listdir(dir) or {}) do
      if pattern:find("/init%.lua$") then
        if fs.exists(join(join(dir, n), "init.lua")) == "file" then
          out[kind .. "/" .. n:lower()] = true
        end
      else
        local stem = n:match("^(.+)%.lua$")
        if stem then
          out[kind .. "/" .. stem:lower()] = true
        end
      end
    end
  end
  return out
end

-- The author's checks (check) ----------------------------------------------------------

-- A sample's rows as lists, for comparing two decodes.
local function rows_of(t)
  local out = {}
  for i, r in ipairs(t.rows or {}) do
    local cells = {}
    for k, c in ipairs(t.columns or {}) do
      local v = r[c]
      cells[k] = v == nil and "<missing>" or tostring(v)
    end
    out[i] = table.concat(cells, "\0")
  end
  return out
end

local function same_list(a, b)
  if #a ~= #b then
    return false
  end
  for i = 1, #a do
    if a[i] ~= b[i] then
      return false
    end
  end
  return true
end

-- A format against the package's samples/*.<ext>: decode reads each; a cst format parses
-- it into as many records and serializes it back byte for byte; a rewrite format's
-- encode of the rows decodes to the same rows.
local function check_format(fs, pkg, name, d, problem)
  if d.alias then
    return 0
  end
  local dir = join(pkg.dir, "samples")
  local n = 0
  local listed = fs.capabilities().listdir and fs.listdir(dir) or {}
  table.sort(listed)
  for _, f in ipairs(listed) do
    local ext = f:match("%.([^.]+)$")
    if ext and ext:lower() == name then
      n = n + 1
      local file = join(dir, f)
      local text = assert(fs.read(file))
      local ctx = { file = file, options = {} }
      for k, o in pairs(d.options or {}) do
        ctx.options[k] = o.default
      end
      local ok, t = pcall(d.decode, text, ctx)
      if not ok then
        problem("formats/%s: %s: decode fails: %s", name, f, tostring(t))
      elseif d.level == "cst" then
        local pok, doc = pcall(d.parse, text, ctx)
        if not pok then
          problem("formats/%s: %s: parse fails: %s", name, f, tostring(doc))
        else
          local back = d.serialize(doc)
          if back ~= text then
            problem("formats/%s: %s: serialize(parse(text)) is not the text", name, f)
          end
          if #(doc.records or {}) ~= #(t.rows or {}) then
            problem(
              "formats/%s: %s: parse has %d records, decode %d rows",
              name,
              f,
              #(doc.records or {}),
              #(t.rows or {})
            )
          end
        end
      elseif d.level == "rewrite" then
        local lists = {}
        for i, r in ipairs(t.rows or {}) do
          local l = {}
          for k, c in ipairs(t.columns or {}) do
            l[k] = r[c]
          end
          lists[i] = l
        end
        local eok, again = pcall(function()
          return d.decode(d.encode(t.columns or {}, lists, ctx), ctx)
        end)
        if not eok then
          problem("formats/%s: %s: encode fails: %s", name, f, tostring(again))
        elseif not same_list(rows_of(t), rows_of(again)) then
          problem("formats/%s: %s: decode(encode(rows)) is not the rows", name, f)
        end
      end
    end
  end
  if n == 0 then
    problem("formats/%s: no samples/*.%s to check it against", name, name)
  end
  return n
end

-- A collation against strings made up of letters, digits and spaces (the same each run),
-- and their upper- and lower-case variants: compare gives 0 exactly when the keys are
-- equal, and is antisymmetric.
local function check_collation(name, d, problem)
  local seed = 12345
  local function random(n)
    seed = (seed * 16807) % 2147483647 -- Park-Miller: exact in doubles on every Lua
    return seed % n
  end
  local alphabet = { "a", "A", "b", "B", "z", "0", "1", "2", "9", "00", "10", " ", "-", "é" }
  local strings = { "" }
  for _ = 1, 300 do
    local t = {}
    for k = 1, random(7) do
      t[k] = alphabet[random(#alphabet) + 1]
    end
    strings[#strings + 1] = table.concat(t)
  end
  local pairs_ = {}
  for i = 1, #strings do
    local s = strings[i]
    -- Near neighbours, and the variants a collation folds or does not.
    for _, t in ipairs({ s:upper(), s:lower(), s .. " ", "0" .. s }) do
      pairs_[#pairs_ + 1] = { s, t }
    end
    for j = i + 1, math.min(#strings, i + 40) do
      pairs_[#pairs_ + 1] = { s, strings[j] }
    end
  end
  for _, p in ipairs(pairs_) do
    do
      local a, b = p[1], p[2]
      local c, r = d.compare(a, b), d.compare(b, a)
      local sign = c < 0 and -1 or (c > 0 and 1 or 0)
      local rsign = r < 0 and -1 or (r > 0 and 1 or 0)
      if sign ~= -rsign then
        problem("collations/%s: compare(%q, %q) and compare(%q, %q) disagree", name, a, b, b, a)
        return
      elseif (c == 0) ~= (d.key(a) == d.key(b)) then
        problem(
          "collations/%s: compare(%q, %q) is %d but the keys are %s",
          name,
          a,
          b,
          c,
          c == 0 and "different" or "equal"
        )
        return
      end
    end
  end
end

---Check a package as its author would before publishing it (design 16.12, 16.13): its
---.control parses, provides matches its files, every object loads and has what its kind
---needs, a format reads its samples (samples/*.<ext>) and writes them back, a collation's
---key agrees with its compare. Returns whether it passed and the report's lines.
---@param dir string the package's directory (its name is the directory's)
---@param fs table? a file system backend (default: flatql.fs's)
---@return boolean ok, string[] report
function M.check(dir, fs)
  fs = fs or require("flatql.fs").open({})
  dir = dir:gsub("[/\\]+$", "")
  local parent, name = dir:match("^(.*)[/\\]([^/\\]+)$")
  if not parent then
    parent, name = ".", dir
  end
  local report, problems = {}, 0
  local function problem(fmt, ...)
    problems = problems + 1
    report[#report + 1] = "problem: " .. fmt:format(...)
  end
  local ok, pkg = E.pcall(M.find, fs, { parent }, name)
  if not ok then
    return false, { "problem: " .. (pkg.message or tostring(pkg)) }
  elseif not pkg then
    return false, { ("problem: no %s.control in %s"):format(name, dir) }
  end
  local found = M.scan(fs, pkg)
  local listed = {}
  for _, p in ipairs(pkg.provides) do
    listed[p.id] = true
    if found and not found[p.id] then
      problem("provides %s, which has no file (%s)", p.id, M.KINDS[p.kind]:format(p.name))
    end
  end
  for id in pairs(found or {}) do
    if not listed[id] then
      problem("has %s, which provides does not list", id)
    end
  end
  local env = M.environment(fs, { [name] = pkg })
  local samples = 0
  for _, p in ipairs(pkg.provides) do
    local lok, d = E.pcall(function()
      local o = M.load_object(fs, env, pkg, p.kind, p.name)
      M.check_object(pkg, p.kind, p.name, o)
      return o
    end)
    if not lok then
      problem("%s", d.message or tostring(d))
    elseif p.kind == "formats" then
      samples = samples + check_format(fs, pkg, p.name, d, problem)
    elseif p.kind == "collations" then
      check_collation(p.name, d, problem)
    end
  end
  table.insert(
    report,
    1,
    ("%s %s (flatql_api %d): %d objects, %d samples, %d problems"):format(
      name,
      pkg.version,
      pkg.flatql_api,
      #pkg.provides,
      samples,
      problems
    )
  )
  return problems == 0, report
end

return M
