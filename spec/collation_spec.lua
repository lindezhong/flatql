-- Collations of CREATE COLLATION (collation.lua) where a script of statements cannot see them:
-- closed and opened again in each file format, an attached database, a copy, a catalog written by
-- hand or by an earlier version, prepared statements.
local flatql = require("flatql")
local helpers = require("spec.helpers")

describe("collations", function()
  local dir, db
  local opened = false

  local function close()
    if opened then
      db:close()
    end
    opened = false
  end

  local function open(path)
    close()
    db = assert(flatql.open(path))
    opened = true
  end

  local function rows(sql)
    local out = {}
    for row in assert(db:rows(sql)) do
      local v = {}
      for i, x in ipairs(getmetatable(row).values) do
        v[i] = tostring(x)
      end
      out[#out + 1] = table.concat(v, "|")
    end
    return out
  end

  local function refused(sql, sqlstate)
    local ok, e = db:exec(sql)
    assert.is_nil(ok)
    ---@cast e flatql.Error
    assert.are.equal(sqlstate, e.sqlstate, e.message)
    return e.message
  end

  local function write(text)
    local f = assert(io.open(dir .. "/.flatql/collations.json", "wb"))
    f:write(text)
    f:close()
  end

  local ASK = "SELECT COLLATION FOR (a), COLLATION FOR (b), a = 'ANN', b = 'x' FROM "

  before_each(function()
    dir = helpers.tmpdir()
    open(dir)
    assert(db:exec([[
      CREATE COLLATION ci FROM nocase;
      CREATE COLLATION cip FROM ci PAD SPACE;
    ]]))
  end)

  after_each(close)

  for _, format in ipairs({ "csv", "json", "jsonc", "yaml" }) do
    it("are there when the database is opened again (" .. format .. ")", function()
      assert(db:exec(([[
        CREATE TABLE t (a text COLLATE ci UNIQUE, b text COLLATE cip) USING %s;
        CREATE VIEW v AS SELECT a FROM t WHERE b = 'X' COLLATE cip;
        INSERT INTO t VALUES ('Ann', 'x  ');
      ]]):format(format)))
      open(dir)
      assert.are.same({ "main.ci|main.cip|1|1" }, rows(ASK .. "t"))
      assert.are.same({ "Ann" }, rows("SELECT * FROM v"))
      refused("INSERT INTO t VALUES ('ANN', 'y')", "23505")
      open(":memory:")
      assert(db:exec("ATTACH '" .. dir .. "' AS far"))
      assert.are.same({ "far.ci|far.cip|1|1" }, rows(ASK .. "far.t"))
      assert.are.same({ "Ann" }, rows("SELECT * FROM far.v"))
      -- Dropped from there before its tables are read
      open(":memory:")
      assert(db:exec("ATTACH '" .. dir .. "' AS far; DROP VIEW far.v; DROP COLLATION far.ci"))
      assert.are.same({ "binary|far.cip|0|1" }, rows(ASK .. "far.t"))
      assert(db:exec("INSERT INTO far.t VALUES ('ANN', 'y')"))
      open(dir)
      assert.are.same({ "2" }, rows("SELECT count(*) FROM t"))
    end)
  end

  it("of an attached database are only its columns'", function()
    open(":memory:")
    assert(db:exec("ATTACH '" .. dir .. "' AS far"))
    assert.are.same({ "1" }, rows("SELECT 'a' COLLATE far.ci = 'A'"))
    refused("CREATE TABLE m (a text COLLATE far.ci)", "42000")
    assert(db:exec("CREATE TABLE far.n (a text COLLATE far.ci, b text COLLATE cip)"))
    assert(db:exec("INSERT INTO far.n VALUES ('ann', 'x')"))
    assert.are.same({ "far.ci|far.cip|1|1" }, rows(ASK .. "far.n"))
    -- A column made of one takes what it was made from.
    assert(db:exec("CREATE TABLE m AS SELECT a FROM far.n"))
    assert.are.same({ "nocase" }, rows("SELECT COLLATION FOR (a) FROM m"))
    refused("CREATE TABLE m2 (LIKE far.n)", "42000")
    open(dir)
    assert.are.same({ "main.ci|main.cip|1|1" }, rows(ASK .. "n"))
  end)

  it("go with VACUUM INTO, those of other databases that its columns have too", function()
    assert(db:exec([[
      CREATE SCHEMA s;
      CREATE COLLATION s.own FROM rtrim;
      CREATE TABLE s.t (a text COLLATE main.ci UNIQUE, b text COLLATE s.own);
      INSERT INTO s.t VALUES ('Ann', 'x ');
    ]]))
    local copy = helpers.tmpdir()
    assert(db:exec("VACUUM INTO '" .. copy .. "/m'; VACUUM s INTO '" .. copy .. "/s'"))
    open(copy .. "/m")
    assert.are.same({ "ci", "cip" }, rows("SELECT name FROM flatql.collations ORDER BY 1"))
    open(copy .. "/s")
    assert.are.same({ "main.ci|main.own|1|1" }, rows(ASK .. "t"))
    refused("INSERT INTO t VALUES ('ANN', 'y')", "23505")
  end)

  it("change what a prepared statement means", function()
    assert(db:exec("CREATE TABLE t (a text COLLATE ci); INSERT INTO t VALUES ('a')"))
    local st = assert(db:prepare("SELECT count(*) FROM t WHERE a = 'A'"))
    local function count()
      return getmetatable(assert(st:rows()())).values[1]
    end
    assert.are.equal(1, count())
    assert(db:exec("DROP COLLATION ci"))
    assert.are.equal(0, count())
  end)

  it("are none in a database of an earlier version", function()
    close()
    os.remove(dir .. "/.flatql/collations.json")
    open(dir)
    assert.are.same({ "0" }, rows("SELECT count(*) FROM flatql.collations"))
    assert(db:exec("CREATE COLLATION ci FROM nocase"))
  end)

  it("written by hand are checked", function()
    for _, c in ipairs({
      { '[{"schema": "main", "name": "ci"}]', "a collation needs its schema, name and source" },
      {
        '[{"schema": "main", "name": "c1", "source": "nocase"},'
          .. ' {"schema": "main", "name": "C1", "source": "rtrim"}]',
        "collation C1 is there twice",
      },
    }) do
      close()
      write(c[1])
      local ok, e = pcall(function()
        open(dir)
        rows("SELECT * FROM flatql.collations")
      end)
      assert.is_false(ok)
      assert.matches(c[2], tostring(type(e) == "table" and e.message or e), 1, true)
      write("[]")
      open(dir)
    end
  end)
end)
