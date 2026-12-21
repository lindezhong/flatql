-- Materialized views on disk (matview.lua): their rows a data file of the database, read
-- again by another handle, WITH NO DATA too; a copy by VACUUM INTO; ATTACH; a file of their
-- name is a table's; the rows of .flatql/ checked when the database is opened; flatql.tables
-- written by hand.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function all(db, sql)
  local out = {}
  for row in db:rows(sql) do
    local parts = {}
    for i = 1, #row do
      parts[i] = tostring(row[i])
    end
    out[#out + 1] = table.concat(parts, "|")
  end
  return out
end

local function fails(db, sql)
  local ok, err = db:exec(sql)
  assert(not ok, "expected an error: " .. sql)
  return assert(err)
end

describe("materialized views on disk", function()
  local dir
  before_each(function()
    dir = helpers.tmpdir()
  end)
  after_each(function()
    helpers.rmdir(dir)
  end)
  local function p(name)
    return dir .. "/" .. name
  end

  it("keep their rows in a file of the database, read again by another handle", function()
    local db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TABLE t (a integer, b text);
      INSERT INTO t VALUES (1, 'x'), (2, 'y');
      CREATE MATERIALIZED VIEW m USING csv AS SELECT a * 10 AS n, b FROM t;
      CREATE MATERIALIZED VIEW e AS SELECT a FROM t WITH NO DATA;
      CREATE UNIQUE INDEX m_n ON m (n);
      COMMENT ON MATERIALIZED VIEW m IS 'tens';
    ]]))
    db:close()
    assert.are.equal("n,b\n10,x\n20,y\n", (read(p("m.csv")):gsub("\r", "")))
    db = assert(flatql.open(dir))
    assert.are.same({ "10|x", "20|y" }, all(db, "SELECT * FROM m ORDER BY n"))
    assert.are.equal(
      'materialized view "e" has not been populated',
      fails(db, "SELECT * FROM e").message
    )
    assert.are.same({ "tens" }, all(db, "SELECT obj_description('m', 'pg_class')"))
    assert(db:exec("INSERT INTO t VALUES (3, 'z'); REFRESH MATERIALIZED VIEW m"))
    assert.are.equal("n,b\n10,x\n20,y\n30,z\n", (read(p("m.csv")):gsub("\r", "")))
    assert(db:exec("VACUUM INTO '" .. p("copy") .. "'"))
    db:close()
    local copy = assert(flatql.open(p("copy")))
    assert.are.same({ "3" }, all(copy, "SELECT count(*) FROM m"))
    assert.are.same({ "false" }, all(copy, "SELECT populated FROM flatql.tables WHERE name = 'e'"))
    assert.are.equal('cannot change materialized view "m"', fails(copy, "DELETE FROM m").message)
    copy:close()
  end)

  it("are made from their own database's tables in an attached one", function()
    local db = assert(flatql.open(dir))
    local aux = helpers.tmpdir()
    assert(db:exec("ATTACH '" .. aux .. "' AS aux"))
    assert(db:exec([[
      CREATE TABLE aux.t (a integer);
      INSERT INTO aux.t VALUES (1), (2);
      CREATE MATERIALIZED VIEW aux.m AS SELECT a FROM t;
    ]]))
    assert.are.same({ "2" }, all(db, "SELECT count(*) FROM aux.m"))
    assert(db:exec("INSERT INTO aux.t VALUES (3); REFRESH MATERIALIZED VIEW aux.m"))
    assert.are.same({ "3" }, all(db, "SELECT count(*) FROM aux.m"))
    assert.are.equal(
      "materialized view m2 cannot reference objects in database aux",
      fails(db, "CREATE MATERIALIZED VIEW m2 AS SELECT a FROM aux.t").message
    )
    db:close()
    assert.truthy(read(aux .. "/m.json"):find('"a": 3', 1, true))
    helpers.rmdir(aux)
  end)

  it("are not made over a file of their name (a table's)", function()
    local db = assert(flatql.open(dir))
    write(p("m.json"), '[{"a": 1}]\n')
    assert.are.equal(
      'relation "m" already exists',
      fails(db, "CREATE MATERIALIZED VIEW m AS SELECT 2 AS a WITH NO DATA").message
    )
    db:close()
  end)

  it("are checked in .flatql/ when the database is opened", function()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE MATERIALIZED VIEW m AS SELECT 1 AS a"))
    db:close()
    local path = p(".flatql/tables.json")
    local text = read(path)
    write(path, (text:gsub('"populated": ?true', '"populated": null')))
    local ok, e = flatql.open(dir)
    assert.is_nil(ok)
    local err = assert(e)
    assert.are.equal("CORRUPT", err.code)
    assert.truthy(
      err.message:find("the materialized view m needs populated: true or false", 1, true)
    )
  end)

  it("are made and refreshed by their statements, not by flatql.tables", function()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE MATERIALIZED VIEW m AS SELECT 1 AS a"))
    assert.truthy(
      fails(
        db,
        "INSERT INTO flatql.tables (schema, name, type, sql, populated) VALUES "
          .. "('main', 'n', 'matview', 'CREATE MATERIALIZED VIEW n (a) AS SELECT 1', true)"
      ).message:find("use CREATE MATERIALIZED VIEW to create materialized view n", 1, true)
    )
    assert.truthy(
      fails(db, "UPDATE flatql.tables SET populated = false WHERE name = 'm'").message:find(
        "are changed by CREATE and REFRESH",
        1,
        true
      )
    )
    assert(db:exec("UPDATE flatql.tables SET name = 'm2' WHERE name = 'm'"))
    assert.are.same(
      { "CREATE MATERIALIZED VIEW m2 (a) AS SELECT 1 AS a" },
      all(db, "SELECT sql FROM flatql.tables WHERE name = 'm2'")
    )
    assert(db:exec("DELETE FROM flatql.tables WHERE name = 'm2'"))
    assert.are.same({ "0" }, all(db, "SELECT count(*) FROM flatql.tables"))
    db:close()
  end)
end)
