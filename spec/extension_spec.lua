-- Extensions (design 16, phase 2b X2): packages in a search path, LOAD, the objects they
-- provide, conflicts, isolation; the fixtures are in spec/fixtures/extensions/.
local flatql = require("flatql")
local extension = require("flatql.extension")

local EXT = "spec/fixtures/extensions"

local function fails(db, sql)
  local ok, err = db:exec(sql)
  assert(not ok, "no error: " .. sql)
  ---@cast err flatql.Error
  return err
end

local function all(db, sql)
  local out = {}
  for row in db:rows(sql) do
    local t = {}
    for i = 1, #row do
      t[i] = tostring(row[i])
    end
    out[#out + 1] = table.concat(t, "|")
  end
  return out
end

local function open()
  return assert(flatql.open(":memory:", { extension_path = { EXT } }))
end

describe("the .control file", function()
  it("is parsed, not run", function()
    local c = extension.parse_control(
      "# a comment\ncomment = 'it''s here'  # trailing\nversion = 1.2\nflatql_api = 1\n"
        .. "requires = 'a, b'\nprovides = 'functions/f, cli/modes/m'\n",
      "x.control"
    )
    assert.are.equal("it's here", c.comment)
    assert.are.equal("1.2", c.version)
    assert.are.same({ "a", "b" }, c.requires)
    assert.are.same({ "functions/f", "cli/modes/m" }, { c.provides[1].id, c.provides[2].id })
  end)

  it("is checked", function()
    local function err(text)
      local ok, e = pcall(extension.parse_control, text, "x.control")
      assert(not ok)
      return e.message
    end
    assert.are.equal("x.control: no version", err("flatql_api = 1\n"))
    assert.are.equal(
      "x.control: flatql_api 2 is not supported (this flatql has 1)",
      err("version = '1'\nflatql_api = 2\n")
    )
    assert.are.equal("x.control:1: expected key = 'value'", err("what\n"))
    assert.are.equal(
      "x.control: provides tables/t: not kind/name (functions, aggregates, ...)",
      err("version = '1'\nflatql_api = 1\nprovides = 'tables/t'\n")
    )
  end)
end)

describe("LOAD", function()
  it("makes a package's objects usable in this session", function()
    local db = open()
    local err = fails(db, "SELECT slugify('Hello, World!')")
    assert.are.equal("no such function: slugify", err.message)
    assert(db:exec("LOAD strkit"))
    assert(db:exec("LOAD strkit")) -- again: nothing
    assert.are.same({ "hello-world" }, all(db, "SELECT slugify('Hello, World!')"))
    -- Its requires is enabled first.
    assert.are.same({ "42" }, all(db, "SELECT twice(21)"))
    assert(db:exec("CREATE TABLE w (s TEXT)"))
    assert(db:exec("INSERT INTO w VALUES ('a10'), ('a2'), ('A1'), ('banana')"))
    assert.are.same({ "banana" }, all(db, "SELECT longest(s) FROM w"))
    assert.are.same(
      { "A1", "a2", "a10", "banana" },
      all(db, "SELECT s FROM w ORDER BY s COLLATE natural")
    )
    assert.are.same(
      { "base|2.1|session|enabled", "strkit|1.0|session|enabled" },
      all(db, "SELECT extname, code_version, scope, state FROM flatql.extension_status")
    )
  end)

  it("slides a window's frame with an aggregate's inverse and value", function()
    local db = open()
    assert(db:exec("LOAD strkit; CREATE TABLE w (id INTEGER PRIMARY KEY, s TEXT)"))
    local words = { "ab", "c", "toolong", "de", "f", "ghi", "" }
    for i, w in ipairs(words) do
      assert(db:exec("INSERT INTO w VALUES (?, ?)", { i, i == 4 and flatql.NULL or w }))
    end
    local got =
      all(db, "SELECT lensum(s) OVER (ORDER BY id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) FROM w")
    -- Each frame's lengths summed directly.
    local want = {}
    for i = 1, #words do
      local n = 0
      for p = math.max(1, i - 1), math.min(#words, i + 1) do
        n = n + (p == 4 and 0 or #words[p])
      end
      want[i] = tostring(n)
    end
    assert.are.same(want, got)
    assert.is_true(db.realm.aggregates.lensum.inverses > 0) -- the module, loaded for the query
  end)

  it("refuses an aggregate with inverse but no value", function()
    local pkg = { name = "x" }
    local d = { nargs = 1, step = function() end, final = function() end }
    d.inverse = function() end
    local ok, err = pcall(extension.check_object, pkg, "aggregates", "a", d)
    assert.is_false(ok)
    assert.matches("inverse and value are functions, both or neither", tostring(err), 1, true)
  end)

  it("prefixes an extension function's errors with its name", function()
    local db = open()
    assert(db:exec("LOAD strkit"))
    local err = fails(db, "SELECT boom('why')")
    assert.are.equal("boom: went off: why", err.message)
  end)

  it("builds a constant argument's auxiliary data once per statement", function()
    local db = open()
    assert(db:exec("LOAD strkit; CREATE TABLE w (s TEXT)"))
    assert(db:exec("INSERT INTO w VALUES ('aXbX'), ('X'), ('none')"))
    assert.are.same({ "2", "1", "0" }, all(db, "SELECT regex_count(s, 'X') FROM w"))
    local d = db.realm.functions.regex_count
    assert.are.equal(1, d.builds())
    assert.are.same({ "1", "1", "1" }, all(db, "SELECT regex_count(s, s) FROM w"))
    assert.are.equal(4, d.builds())
  end)

  it("refuses a package that is missing, clashes, or provides a format", function()
    local db = open()
    assert.are.equal(
      "extension nope is not in the search path (" .. EXT .. ")",
      fails(db, "LOAD nope").message
    )
    assert.are.equal(
      "extension builtin: functions/upper is flatql's own",
      fails(db, "LOAD builtin").message
    )
    assert.are.equal(
      "extension liar provides functions/said, which it has no file for",
      fails(db, "LOAD liar").message
    )
    assert.matches("flatql_api 2 is not supported", fails(db, "LOAD badapi").message)
    assert.are.equal(
      "extension withfmt provides the file format kv, which changes what data means: "
        .. "CREATE EXTENSION withfmt",
      fails(db, "LOAD withfmt").message
    )
    assert(db:exec("LOAD strkit"))
    assert.are.equal(
      "extension clash: functions/slugify is also provided by extension strkit",
      fails(db, "LOAD clash").message
    )
    local none = assert(flatql.open(":memory:"))
    assert.matches("not in the search path %(", fails(none, "LOAD strkit").message)
  end)

  it("lists the packages in the search path", function()
    local db = open()
    assert(db:exec("LOAD strkit"))
    local rows =
      all(db, "SELECT name, default_version, requires, flatql_api FROM flatql.available_extensions")
    assert.are.same({
      "badapi|NULL|NULL|NULL",
      "base|2.1|NULL|1",
      "builtin|1|NULL|1",
      "clash|1|NULL|1",
      "fdwkit|1.0|NULL|1",
      "liar|1|NULL|1",
      "ptfkit|1.0|NULL|1",
      "strkit|1.0|base|1",
      "trigram|1.0|NULL|1",
      "typekit|1.0|NULL|1",
      "withfmt|1|NULL|1",
    }, rows)
  end)

  it("is one handle's: another does not see it, nor do flatql's globals change", function()
    local path = package.path
    local a, b = open(), open()
    assert(a:exec("LOAD strkit"))
    assert.are.same({ "x" }, all(a, "SELECT slugify('X')"))
    assert.are.equal("no such function: slugify", fails(b, "SELECT slugify('X')").message)
    assert.are.equal(path, package.path)
    assert.is_nil(rawget(_G, "counter"))
    assert.is_nil(rawget(_G, "builds"))
    assert.is_nil(package.loaded["strkit.util"])
  end)
end)

describe("extension.check", function()
  local helpers = require("spec.helpers")

  local function write(path, text)
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  it("passes the example package", function()
    local ok, report = extension.check("example/extensions/textkit")
    assert(ok, table.concat(report, "\n"))
    assert.are.same({ "textkit 1.0 (flatql_api 1): 10 objects, 3 samples, 0 problems" }, report)
  end)

  it("reports provides that do not match the files, and objects that do not load", function()
    local ok, report = extension.check(EXT .. "/liar")
    assert.is_false(ok)
    assert.are.equal("liar 1 (flatql_api 1): 1 objects, 0 samples, 3 problems", report[1])
    assert.are.equal(
      "problem: provides functions/said, which has no file (lua/flatql/functions/said.lua)",
      report[2]
    )
    assert.are.equal("problem: has functions/unsaid, which provides does not list", report[3])
    local _, bad = extension.check(EXT .. "/badapi")
    assert.matches("flatql_api 2 is not supported", bad[1])
  end)

  it("checks a format against its samples and a collation's key against compare", function()
    local dir = helpers.tmpdir()
    local pkg = dir .. "/sloppy"
    helpers.mkdir(pkg .. "/lua/flatql/formats/ln")
    helpers.mkdir(pkg .. "/lua/flatql/collations")
    helpers.mkdir(pkg .. "/samples")
    write(
      pkg .. "/sloppy.control",
      "version = '0.1'\nflatql_api = 1\nprovides = 'formats/ln, collations/loose'\n"
    )
    -- A cst format that loses the final line break.
    write(
      pkg .. "/lua/flatql/formats/ln/init.lua",
      [[
local function parse(text)
  local recs = {}
  for l in text:gmatch("[^\n]+") do
    local v = { text = l, kind = "plain", data = l }
    recs[#recs + 1] = { lead = "", parts = { { key = "l", parts = { v }, value = v } }, sep = "\n", trail = "" }
  end
  if recs[#recs] then recs[#recs].sep = "" end
  return { head = "", records = recs, tail = "", columns = { "l" } }
end
local function f() end
return {
  level = "cst",
  decode = function(text)
    local rows = {}
    for l in text:gmatch("[^\n]+") do rows[#rows + 1] = { l = l } end
    return { columns = { "l" }, rows = rows }
  end,
  parse = parse,
  serialize = function(doc)
    local t = {}
    for _, r in ipairs(doc.records) do t[#t + 1] = r.parts[1].value.text .. r.sep end
    return table.concat(t)
  end,
  encode_value = f, new_record = f, new_field = f, prepare_append = f, new_document = f,
}
]]
    )
    -- Case-insensitive compare, case-sensitive key.
    write(
      pkg .. "/lua/flatql/collations/loose.lua",
      [[
return {
  compare = function(a, b)
    a, b = a:lower(), b:lower()
    return a < b and -1 or (a > b and 1 or 0)
  end,
  key = function(s) return s end,
}
]]
    )
    write(pkg .. "/samples/two.ln", "a\nb\n")
    local ok, report = extension.check(pkg)
    helpers.rmdir(dir)
    assert.is_false(ok)
    assert.are.same({
      "sloppy 0.1 (flatql_api 1): 2 objects, 1 samples, 2 problems",
      "problem: formats/ln: two.ln: serialize(parse(text)) is not the text",
      'problem: collations/loose: compare("é00b10", "é00B10") is 0 but the keys are different',
    }, report)
  end)
end)

describe("an extension's format", function()
  it("raises its hooks' errors as flatql errors, named", function()
    local helpers = require("spec.helpers")
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir, { extension_path = { "example/extensions" } }))
    assert(db:exec("CREATE EXTENSION textkit; CREATE TABLE todo (line TEXT) USING txt"))
    local err = fails(db, "INSERT INTO todo VALUES ('a\nb')")
    assert.are.equal("MISMATCH", err.code)
    assert.are.equal("format txt: a line cannot hold a line break", err.message)
    assert(db:exec("INSERT INTO todo VALUES ('one'), ('two')"))
    local f = assert(io.open(dir .. "/todo.txt", "rb"))
    assert.are.equal("one\ntwo\n", f:read("*a"))
    f:close()
    -- Opened alone, declared by its directory.
    local one =
      assert(flatql.open(dir .. "/todo.txt", { extension_path = { "example/extensions" } }))
    assert.are.same({ "one", "two" }, all(one, "SELECT line FROM todo"))
    helpers.rmdir(dir)
  end)
end)

describe("a data type from an extension (design 16.10)", function()
  local helpers = require("spec.helpers")

  local function read(path)
    local f = assert(io.open(path, "rb"))
    local s = f:read("*a")
    f:close()
    return s
  end

  local function typed()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir, { extension_path = { EXT } }))
    assert(db:exec("CREATE EXTENSION typekit"))
    assert(db:exec("CREATE TABLE r (id INTEGER PRIMARY KEY, v semver, price decimal(5, 2))"))
    assert(db:exec("INSERT INTO r (v, price) VALUES ('v1.2.10', 3), ('1.2.9', '12.5')"))
    assert(db:exec("INSERT INTO r (v, price) VALUES ('01.10.0', '-0.0')"))
    return db, dir
  end

  it("is enabled by CREATE EXTENSION only: it changes what data means", function()
    local db = open()
    assert.matches("provides the data type semver", fails(db, "LOAD typekit").message)
  end)

  it("stores its input's canonical values and orders them by its compare", function()
    local db, dir = typed()
    assert.are.same(
      { "1.2.9|12.50|text", "1.2.10|3.00|text", "1.10.0|0.00|text" },
      all(db, "SELECT v, price, typeof(v) FROM r ORDER BY v")
    )
    assert.matches('"v": "1.2.10", "price": "3.00"', read(dir .. "/r.json"), 1, true)
    assert.are.same({ "1.10.0|1.2.9" }, all(db, "SELECT max(v), min(v) FROM r"))
    assert.are.same({ "0.00|12.50" }, all(db, "SELECT min(price), max(price) FROM r"))
    assert.are.same({ "1.2.10", "1.10.0" }, all(db, "SELECT v FROM r WHERE v > '1.2.9' ORDER BY v"))
    -- Constants and parameters compared with it are its values: through its input.
    assert.are.same({ "1" }, all(db, "SELECT id FROM r WHERE v = 'v1.2.10'"))
    assert.are.same(
      { "1.2.9", "1.10.0" },
      all(db, "SELECT v FROM r WHERE v IN ('v1.2.9', '1.10.0') ORDER BY v")
    )
    assert.are.same(
      { "1.2.9", "1.2.10" },
      all(db, "SELECT v FROM r WHERE v BETWEEN 'v1.2.0' AND '1.2.10' ORDER BY v")
    )
    local st = assert(db:prepare("SELECT id FROM r WHERE v = ?"))
    local got = {}
    for row in st:rows({ "v1.2.9" }) do
      got[#got + 1] = row[1]
    end
    assert.are.same({ 2 }, got)
    db:close()
    helpers.rmdir(dir)
  end)

  it("refuses what its input refuses, on writes and on reads", function()
    local db, dir = typed()
    local e = fails(db, "INSERT INTO r (v) VALUES ('nope')")
    assert.are.equal("MISMATCH", e.code)
    assert.are.equal(
      "cannot store nope in semver column r.v: semver: not a version: nope",
      e.message
    )
    assert.matches("more than 2 decimals", fails(db, "UPDATE r SET price = '1.234'").message)
    assert.are.equal(
      "decimal: decimal(p, s) needs 0 <= s <= p, 1 <= p",
      fails(db, "CREATE TABLE bad (d decimal(1, 3))").message
    )
    assert.are.equal(
      "type semver takes no parameters: semver(1)",
      fails(db, "CREATE TABLE bad (v semver(1))").message
    )
    db:close()
    -- A file's value is read through input: canonical, or an error at its record.
    local f = assert(io.open(dir .. "/r.json", "wb"))
    f:write('[{"id": 1, "v": "v2.0.0", "price": 1}, {"id": 2, "v": "x", "price": 1}]')
    f:close()
    db = assert(flatql.open(dir, { extension_path = { EXT } }))
    assert.matches("column v: semver: not a version: x", fails(db, "SELECT * FROM r").message)
    f = assert(io.open(dir .. "/r.json", "wb"))
    f:write('[{"id": 1, "v": "v2.0.0", "price": 1}]')
    f:close()
    assert.are.same({ "2.0.0|1.00" }, all(db, "SELECT v, price FROM r"))
    db:close()
    helpers.rmdir(dir)
  end)

  it("groups, joins and indexes by its order, CAST makes its values", function()
    local db, dir = typed()
    assert(db:exec("CREATE TABLE s (w semver); INSERT INTO s VALUES ('v1.2.9'), ('1.2.9')"))
    assert.are.same({ "1.2.9|2" }, all(db, "SELECT w, count(*) FROM s GROUP BY w"))
    assert.are.same({ "2" }, all(db, "SELECT count(*) FROM r JOIN s ON r.v = s.w"))
    assert(db:exec("CREATE INDEX rv ON r (v)"))
    assert.are.same(
      { "type:semver" },
      all(db, "SELECT coll FROM flatql.index_columns WHERE index_name = 'rv'")
    )
    assert.are.same(
      { "1.2.10", "1.10.0" },
      all(db, "SELECT v FROM r WHERE v >= '1.2.10' ORDER BY v")
    )
    assert.are.same(
      { "2.0.0|text" },
      all(db, "SELECT CAST('v2.0.0' AS semver), typeof(CAST('2.0.0' AS semver))")
    )
    assert.are.same({ "v1.10.0" }, all(db, "SELECT CAST(max(v) AS TEXT) FROM r"))
    assert.are.same({ "v1.2.9" }, all(db, "SELECT CAST(v AS TEXT) FROM r WHERE id = 2"))
    -- A function that returns the type's values: through its input, ordered by it.
    assert.are.same(
      { "1.10.0|2.0.0", "1.2.10|2.0.0" },
      all(
        db,
        "SELECT v, next_major(v) FROM r WHERE next_major(v) > '1.9.9' ORDER BY v DESC LIMIT 2"
      )
    )
    db:close()
    helpers.rmdir(dir)
  end)

  it("ties the table to its extension: DROP EXTENSION, a missing one, a late one", function()
    local db, dir = typed()
    assert.are.same(
      { "v|semver|typekit", "price|decimal(5,2)|typekit" },
      all(
        db,
        "SELECT name, type, type_extension FROM flatql.columns WHERE tbl_name = 'r' AND cid > 0"
      )
    )
    assert.matches(
      "the type_extension of column v follows its type",
      fails(db, "UPDATE flatql.columns SET type_extension = NULL WHERE name = 'v'").message
    )
    assert.are.equal(
      "cannot drop extension typekit because table r depends on it",
      fails(db, "DROP EXTENSION typekit").message
    )
    db:close()
    db = assert(flatql.open(dir))
    assert.matches(
      "^column r.v is of the type semver, which extension typekit provides: it is not enabled",
      fails(db, "SELECT * FROM r").message
    )
    db:close()
    local other = helpers.tmpdir()
    db = assert(flatql.open(other, { extension_path = { EXT } }))
    assert(db:exec("CREATE TABLE a (v semver)"))
    assert.are.equal(
      "cannot create extension typekit: column a.v is of the type semver, declared before it "
        .. "(drop or change the column first)",
      fails(db, "CREATE EXTENSION typekit").message
    )
    db:close()
    helpers.rmdir(dir)
    helpers.rmdir(other)
  end)
end)

describe("an index type from an extension (design 16.13)", function()
  local helpers = require("spec.helpers")

  it("serves LIKE through its lookup, the core checking its candidates", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir, { extension_path = { EXT } }))
    assert.matches("provides the index type trigram", fails(db, "LOAD trigram").message)
    assert(db:exec("CREATE TABLE n (id INTEGER PRIMARY KEY, title TEXT)"))
    assert(db:exec("INSERT INTO n (title) VALUES ('Flat files'), ('SQL on JSON'), ('flatql')"))
    assert(db:exec("INSERT INTO n (title) VALUES ('a tale'), (NULL), ('plain')"))
    assert.matches(
      "unknown index type trigram",
      fails(db, "CREATE INDEX nt ON n USING trigram (title)").message
    )
    assert(db:exec("CREATE EXTENSION trigram"))
    assert.are.equal(
      "index type trigram cannot be UNIQUE",
      fails(db, "CREATE UNIQUE INDEX nt ON n USING trigram (title)").message
    )
    assert(db:exec("CREATE INDEX nt ON n USING trigram (title)"))
    local t = db.realm.index_types.trigram
    local function both(where)
      local through = all(db, "SELECT id FROM n WHERE " .. where)
      local scan = all(db, "SELECT id FROM n NOT INDEXED WHERE " .. where)
      assert.are.same(scan, through)
      return through
    end
    local before = t.lookups
    -- 'fla' and 'lat' (folded) are in "Flat files" and "flatql": the LIKE keeps the one of
    -- its case; "plain" has 'la' only.
    assert.are.same({ "3" }, both("title LIKE '%flat%'"))
    assert.are.same({ "3" }, both("title LIKE '%atq%'"))
    assert.are.same({}, both("title LIKE '%zzz%'"))
    assert.are.same({ "1", "4" }, both("title LIKE '%tale%' OR title LIKE 'Flat%'"))
    assert.are.equal(before + 3, t.lookups) -- the OR is not an index's term
    assert.are.same({ "1", "3", "6" }, both("title LIKE '%la%'")) -- cost: a scan
    assert.are.equal(before + 3, t.lookups)
    -- Writes keep it.
    assert(db:exec("UPDATE n SET title = 'flat out' WHERE id = 6"))
    assert(db:exec("DELETE FROM n WHERE id = 1"))
    assert.are.same({ "3", "6" }, both("title LIKE '%flat%'"))
    assert.are.same({ "trigram" }, all(db, "SELECT type FROM flatql.indexes WHERE name = 'nt'"))
    local def = db.dbs.catalog:def("main", "n")
    assert.are.same(
      { "CREATE INDEX nt ON n USING trigram (title)" },
      require("flatql.catalog").index_sqls(def)
    )
    assert.are.equal(
      "cannot drop extension trigram because table n depends on it",
      fails(db, "DROP EXTENSION trigram").message
    )
    db:close()
    db = assert(flatql.open(dir))
    assert.matches(
      "^index nt is of the type trigram, which no enabled extension provides",
      fails(db, "SELECT * FROM n").message
    )
    db:close()
    helpers.rmdir(dir)
  end)
end)

describe("an extension's table-valued function", function()
  local helpers = require("spec.helpers")

  -- A package providing table_functions/<name> with the given source; a handle with it.
  local function with(name, src)
    local dir = helpers.tmpdir()
    local pkg = dir .. "/tf"
    helpers.mkdir(pkg .. "/lua/flatql/table_functions")
    local function put(path, text)
      local f = assert(io.open(path, "wb"))
      f:write(text)
      f:close()
    end
    put(
      pkg .. "/tf.control",
      "version = '1'\nflatql_api = 1\nprovides = 'table_functions/" .. name .. "'\n"
    )
    put(pkg .. "/lua/flatql/table_functions/" .. name .. ".lua", src)
    local db = assert(flatql.open(":memory:", { extension_path = { dir } }))
    assert(db:exec("CREATE EXTENSION tf"))
    return db, dir
  end

  it("gives Lua values as SQL values, its hidden columns its arguments", function()
    local db, dir = with(
      "pairs_of",
      [[
return {
  columns = { "k", "v" },
  params = { "n" },
  rows = function(ctx, args)
    local n, i = ctx.types.intvalue(args[1]), 0
    return function()
      i = i + 1
      if i <= n then
        return { "k" .. i, i % 2 == 0 }
      end
    end
  end,
}
]]
    )
    assert.are.same(
      { "k1|false|3", "k2|true|3", "k3|false|3" },
      all(db, "SELECT k, v, n FROM pairs_of(3)")
    )
    assert.are.same({ "k1|1" }, all(db, "SELECT k, value FROM pairs_of(1), generate_series(1, 1)"))
    db:close()
    helpers.rmdir(dir)
  end)

  it("names itself in its errors", function()
    local db, dir = with(
      "broken",
      [[
return {
  columns = { "x" },
  rows = function()
    error("no rows today")
  end,
}
]]
    )
    local err = fails(db, "SELECT * FROM broken()")
    assert.are.equal("broken: no rows today", err.message)
    err = fails(db, "SELECT * FROM broken(1)")
    assert.are.equal("too many arguments on broken() - max 0", err.message)
    db:close()
    helpers.rmdir(dir)
  end)

  it("must list its columns", function()
    local db, dir = with("nocols", "return { rows = function() return {} end }\n")
    local err = fails(db, "SELECT * FROM nocols()")
    assert.are.equal("extension tf: table function nocols: columns lists names", err.message)
    db:close()
    helpers.rmdir(dir)
  end)
end)
