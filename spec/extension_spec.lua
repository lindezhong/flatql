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
      "x.control: types/money is not supported yet (phase 3)",
      err("version = '1'\nflatql_api = 1\nprovides = 'types/money'\n")
    )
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
      "liar|1|NULL|1",
      "strkit|1.0|base|1",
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
