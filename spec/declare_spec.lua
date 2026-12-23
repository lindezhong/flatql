-- CREATE / DROP EXTENSION and the declarations tables and views make (design 16.4, 2b X3):
-- recorded in .flatql/extensions.json, enabled whenever the database is opened; what needs
-- a missing extension fails when used, the rest of the database works.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local EXT = "spec/fixtures/extensions"

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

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

local function messages(db)
  local out = {}
  for i, ev in ipairs(db:events()) do
    out[i] = ev.kind .. ": " .. ev.message
  end
  return out
end

describe("CREATE EXTENSION", function()
  local dir
  before_each(function()
    dir = helpers.tmpdir()
  end)
  after_each(function()
    helpers.rmdir(dir)
  end)

  local function open(path)
    return assert(flatql.open(dir, { extension_path = path or { EXT } }))
  end

  it("declares an extension, enabled whenever the database is opened", function()
    write(dir .. "/conf.kv", "a=1\n")
    write(dir .. "/notes.json", '[{"t": "Hello World"}]\n')
    local db = open()
    assert.are.equal("no such table: conf", fails(db, "SELECT * FROM conf").message)
    assert.are.equal(
      'required extension "base" is not installed',
      fails(db, "CREATE EXTENSION strkit").message
    )
    assert(db:exec("CREATE EXTENSION strkit CASCADE; CREATE EXTENSION withfmt"))
    assert.are.same({ 'notice: installing required extension "base"' }, messages(db))
    assert.are.same({ "a|1" }, all(db, "SELECT * FROM conf"))
    assert.are.equal(
      '[\n  {"extname": "base", "extversion": "2.1"},\n'
        .. '  {"extname": "strkit", "extversion": "1.0"},\n'
        .. '  {"extname": "withfmt", "extversion": "1"}\n]\n',
      read(dir .. "/.flatql/extensions.json")
    )
    assert.are.equal(
      'extension "strkit" already exists',
      fails(db, "CREATE EXTENSION strkit").message
    )
    assert(db:exec("CREATE EXTENSION IF NOT EXISTS strkit"))
    assert.are.same({ 'notice: extension "strkit" already exists, skipping' }, messages(db))
    local again = open()
    assert.are.same({ "hello-world" }, all(again, "SELECT slugify(t) FROM notes"))
    assert.are.same({ "a|1" }, all(again, "SELECT * FROM conf"))
    assert.are.same(
      {
        "base|2.1|2.1|declared|enabled",
        "strkit|1.0|1.0|declared|enabled",
        "withfmt|1|1|declared|enabled",
      },
      all(
        again,
        "SELECT extname, extversion, code_version, scope, state FROM flatql.extension_status"
      )
    )
  end)

  it("checks VERSION against the code", function()
    local db = open()
    assert.are.equal(
      'extension "base" has no version "3" (its code in ' .. EXT .. "/base is version 2.1)",
      fails(db, "CREATE EXTENSION base VERSION '3'").message
    )
    assert(db:exec("CREATE EXTENSION base VERSION '2.1'"))
    assert.are.equal('extension "nope" does not exist', fails(db, "DROP EXTENSION nope").message)
  end)

  it("is undone by ROLLBACK, the realm with it", function()
    write(dir .. "/conf.kv", "a=1\n")
    local db = open()
    assert(db:exec("BEGIN; CREATE EXTENSION withfmt"))
    assert.are.same({ "a|1" }, all(db, "SELECT * FROM conf"))
    assert(db:exec("ROLLBACK"))
    assert.are.equal("no such table: conf", fails(db, "SELECT * FROM conf").message)
    assert.are.same({}, all(db, "SELECT * FROM flatql.extension_status"))
    assert.is_nil(read(dir .. "/.flatql/extensions.json"))
  end)

  it("leaves the database usable when an extension is missing", function()
    write(dir .. "/conf.kv", "a=1\n")
    local db = open()
    assert(db:exec("CREATE EXTENSION strkit CASCADE; CREATE EXTENSION withfmt"))
    assert(db:exec("CREATE TABLE words (w TEXT COLLATE natural CHECK (slugify(w) <> ''))"))
    assert(db:exec("CREATE TABLE plain (n INTEGER); INSERT INTO plain VALUES (1)"))
    assert(db:exec("INSERT INTO words VALUES ('a10'), ('a2')"))
    local bare = assert(flatql.open(dir))
    assert.are.same({ "1" }, all(bare, "SELECT * FROM plain"))
    local why = "extension strkit is not in the search path (none given)"
    assert.are.equal(
      "no such function: slugify (unavailable: extension base is not in the search path (none "
        .. "given); "
        .. why
        .. "; extension withfmt is not in the search path (none given))",
      fails(bare, "INSERT INTO words VALUES ('b')").message
    )
    assert.matches(
      "^no such table: conf %(unavailable: ",
      fails(bare, "SELECT * FROM conf").message
    )
    assert.are.same({
      "base|2.1|declared|unavailable",
      "strkit|1.0|declared|unavailable",
      "withfmt|1|declared|unavailable",
    }, all(bare, "SELECT extname, extversion, scope, state FROM flatql.extension_status"))
    -- Another version of an extension that only adds functions is used as it is.
    local ext = helpers.tmpdir()
    local control = assert(read(EXT .. "/base/base.control"))
    local function package(text)
      helpers.mkdir(ext .. "/base/lua/flatql/functions")
      write(ext .. "/base/base.control", text)
      write(
        ext .. "/base/lua/flatql/functions/twice.lua",
        assert(read(EXT .. "/base/lua/flatql/functions/twice.lua"))
      )
    end
    package((control:gsub("version = '2.1'", "version = '3.0'")))
    local newer = assert(flatql.open(dir, { extension_path = { ext, EXT } }))
    assert.are.same(
      { "base|2.1|3.0|enabled" },
      all(
        newer,
        "SELECT extname, extversion, code_version, state FROM flatql.extension_status WHERE extname = 'base'"
      )
    )
    assert.are.same({
      "notice: extension base: the data is of version 2.1, the code of version 3.0; it only "
        .. "adds what queries use, so it is used as it is",
    }, messages(newer))
    package((control:gsub("version = '2.1'", "version = '3.0'")) .. "compatible = '1.9, 2.1'\n")
    local compatible = assert(flatql.open(dir, { extension_path = { ext, EXT } }))
    assert.are.same({ "6" }, all(compatible, "SELECT twice(3)"))
    helpers.rmdir(ext)
  end)

  it("refuses DROP EXTENSION while a table, a view or an extension uses it", function()
    local db = open()
    assert(db:exec("CREATE EXTENSION strkit CASCADE"))
    assert(db:exec("CREATE TABLE words (w TEXT COLLATE natural)"))
    assert(db:exec("CREATE VIEW slugs AS SELECT slugify(w) FROM words"))
    assert.are.equal(
      "cannot drop extension base because extension strkit requires it",
      fails(db, "DROP EXTENSION base").message
    )
    assert.are.equal(
      "cannot drop extension strkit because table words, view slugs depend on it",
      fails(db, "DROP EXTENSION strkit").message
    )
    assert.matches("CASCADE is not supported", fails(db, "DROP EXTENSION strkit CASCADE").message)
    assert(db:exec("DROP VIEW slugs; DROP TABLE words; DROP EXTENSION strkit; DROP EXTENSION base"))
    assert.are.equal("[\n]\n", read(dir .. "/.flatql/extensions.json"))
    assert.are.equal("no such function: slugify", fails(db, "SELECT slugify('x')").message)
  end)

  it("declares the extension a CREATE COLLATION is made from, and keeps it", function()
    local db = open()
    assert(db:exec("LOAD strkit; CREATE COLLATION nat FROM natural PAD SPACE"))
    assert.are.same(
      { "strkit" },
      all(db, "SELECT extname FROM flatql.extensions WHERE extname = 'strkit'")
    )
    assert(
      db:exec("CREATE TABLE w (s TEXT COLLATE nat UNIQUE); INSERT INTO w VALUES ('a10'), ('a9')")
    )
    assert.are.same({ "a9", "a10" }, all(db, "SELECT s FROM w ORDER BY s"))
    assert.are.same({ "1" }, all(db, "SELECT count(*) FROM w WHERE s = 'a9 '"))
    assert(db:exec("DROP TABLE w"))
    assert.matches("collation nat", fails(db, "DROP EXTENSION strkit").message)
    assert(db:exec("DROP COLLATION nat; DROP EXTENSION strkit"))
    db:close()
  end)

  it("declares the LOADed extensions a table or a view uses, in the same transaction", function()
    local db = open()
    assert(db:exec("LOAD strkit"))
    assert.are.equal(
      "no such function: nope",
      fails(db, "CREATE TABLE bad (w TEXT CHECK (nope(w)))").message
    )
    assert.are.equal(
      "no such collation sequence: nope",
      fails(db, "CREATE TABLE bad (w TEXT COLLATE nope)").message
    )
    assert(db:exec("BEGIN; CREATE TABLE words (w TEXT COLLATE natural); ROLLBACK"))
    assert.are.same(
      { "base|NULL|session", "strkit|NULL|session" },
      all(db, "SELECT extname, extversion, scope FROM flatql.extension_status")
    )
    messages(db)
    assert(db:exec("CREATE TABLE words (w TEXT COLLATE natural)"))
    assert.are.same({
      'notice: installing required extension "base"',
      "notice: extension strkit is now declared in this database (by CREATE TABLE words): it "
        .. "loads whenever the database is opened",
    }, messages(db))
    assert(db:exec("CREATE VIEW n AS SELECT twice(2)"))
    assert.are.same({}, messages(db)) -- base is declared already
    assert.are.equal(
      '[\n  {"extname": "base", "extversion": "2.1"},\n'
        .. '  {"extname": "strkit", "extversion": "1.0"}\n]\n',
      read(dir .. "/.flatql/extensions.json")
    )
    -- A temporary table declares nothing.
    local other = helpers.tmpdir()
    local t = assert(flatql.open(other, { extension_path = { EXT } }))
    assert(t:exec("LOAD strkit; CREATE TEMP TABLE w (s TEXT COLLATE natural)"))
    assert.is_nil((read(other .. "/.flatql/extensions.json") or ""):find("strkit"))
    helpers.rmdir(other)
  end)

  it("keeps an attached database's declarations its own", function()
    local other = helpers.tmpdir()
    local db = open()
    assert(db:exec("ATTACH '" .. other:gsub("'", "''") .. "' AS o"))
    assert(db:exec("USE o; CREATE EXTENSION base; USE main"))
    assert.is_nil(read(dir .. "/.flatql/extensions.json"))
    assert.matches('"base"', assert(read(other .. "/.flatql/extensions.json")))
    assert.are.same({ "4" }, all(open(), "SELECT 4")) -- main: nothing declared
    local o = assert(flatql.open(other, { extension_path = { EXT } }))
    assert.are.same({ "8" }, all(o, "SELECT twice(4)"))
    helpers.rmdir(other)
  end)

  it("opens one file of an extension's format, declared beside it", function()
    write(dir .. "/conf.kv", "a=1\n")
    local db = open()
    assert(db:exec("CREATE EXTENSION withfmt"))
    local one = assert(flatql.open(dir .. "/conf.kv", { extension_path = { EXT } }))
    assert.are.same({ "a|1" }, all(one, "SELECT * FROM conf"))
    assert(one:exec("CREATE EXTENSION base")) -- .conf.kv.flatql/extensions.json
    local f = assert(flatql.open(dir .. "/conf.kv", { extension_path = { EXT } }))
    assert(f:exec("INSERT INTO conf VALUES ('b', '2')"))
    assert.are.equal("a=1\nb=2\n", read(dir .. "/conf.kv"))
  end)
end)
