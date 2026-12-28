-- Generated columns in files: a VIRTUAL one is not in the file, a STORED one is, computed
-- again when read (the expression wins over what the file has, written back with the
-- table's next commit). CREATE TABLE ... AS SELECT in files: its declaration and rows kept.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

local function all(db, sql)
  local out = {}
  for row in db:rows(sql) do
    local r = {}
    for i = 1, #row do
      r[i] = tostring(row[i])
    end
    out[#out + 1] = table.concat(r, ",")
  end
  return table.concat(out, "|")
end

describe("generated columns in files", function()
  for _, fmt in ipairs({ "json", "csv", "yaml" }) do
    it("keeps a VIRTUAL one out of the " .. fmt .. " file, a STORED one in", function()
      local dir = helpers.tmpdir()
      local db = assert(flatql.open(dir))
      assert(
        db:exec(
          ("CREATE TABLE t (a INTEGER, s INTEGER AS (a * 2) STORED, v AS (a + 1))" .. " USING %s"):format(
            fmt
          )
        )
      )
      assert(db:exec("INSERT INTO t (a) VALUES (1), (2)"))
      local text = read(dir .. "/t." .. fmt)
      -- (the records alone: the file's schema has them all)
      text = text:match('.*\n%s*"?rows"?:(.*)$') or text
      assert.is_truthy(text:find('s"?: 2') or text:find("^a,s"))
      assert.is_falsy(text:find("v", 1, true))
      db:close()
      db = assert(flatql.open(dir))
      assert.are.equal("1,2,2|2,4,3", all(db, "SELECT * FROM t ORDER BY a"))
      assert.are.equal("2", all(db, "SELECT a FROM t WHERE v = 3"))
      db:close()
      helpers.rmdir(dir)
    end)
  end

  it("computes a STORED one again from the file's other columns", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TABLE t (a INTEGER, s INTEGER AS (a * 2) STORED) USING yaml"))
    assert(db:exec("INSERT INTO t (a) VALUES (1), (2)"))
    db:close()
    local path = dir .. "/t.yaml"
    write(path, "# edited by hand\n- a: 1\n  s: 99\n- a: 2\n  s: 4\n")
    db = assert(flatql.open(dir))
    assert.are.equal("1,2|2,4", all(db, "SELECT * FROM t ORDER BY a"))
    assert.are.equal("# edited by hand\n- a: 1\n  s: 99\n- a: 2\n  s: 4\n", read(path))
    assert(db:exec("UPDATE t SET a = 3 WHERE a = 2"))
    assert.are.equal("# edited by hand\n- a: 1\n  s: 2\n- a: 3\n  s: 6\n", read(path))
    db:close()
    helpers.rmdir(dir)
  end)

  it("refuses a file that has a VIRTUAL one", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TABLE t (a INTEGER, v AS (a + 1))"))
    assert(db:exec("INSERT INTO t (a) VALUES (1)"))
    db:close()
    write(dir .. "/t.json", '[{"a": 1, "v": 2}]\n')
    db = assert(flatql.open(dir))
    local ok, err = pcall(all, db, "SELECT * FROM t")
    assert.is_false(ok)
    assert.matches("VIRTUAL generated column", tostring(err), 1, true)
    db:close()
    helpers.rmdir(dir)
  end)

  it("gives a VIRTUAL one added by ALTER TABLE to the rows, not to the file", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TABLE t (a INTEGER) USING csv"))
    assert(db:exec("INSERT INTO t VALUES (1), (2)"))
    local before = read(dir .. "/t.csv")
    assert(db:exec("ALTER TABLE t ADD COLUMN v AS (a * 10)"))
    assert.are.equal("1,10|2,20", all(db, "SELECT * FROM t ORDER BY a"))
    assert.are.equal(before, read(dir .. "/t.csv"))
    db:close()
    helpers.rmdir(dir)
  end)
end)

describe("CREATE TABLE ... AS SELECT in files", function()
  for _, fmt in ipairs({ "json", "csv", "yaml" }) do
    it("keeps the " .. fmt .. " table it makes, declared, after the handle is closed", function()
      local dir = helpers.tmpdir()
      local db = assert(flatql.open(dir, { format = fmt }))
      assert(
        db:exec(
          "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT); INSERT INTO t VALUES (1, 'a'), (2, 'b')"
        )
      )
      assert(db:exec("CREATE TABLE u AS SELECT id, v, id * 2 AS w FROM t"))
      assert(db:exec("CREATE TABLE e AS SELECT * FROM t WHERE 0"))
      db:close()
      db = assert(flatql.open(dir))
      assert.are.equal("1,a,2|2,b,4", all(db, "SELECT * FROM u ORDER BY id"))
      assert.are.equal(
        "id,INTEGER|v,TEXT|w,NULL",
        all(db, "SELECT name, type FROM flatql.columns WHERE tbl_name = 'u' ORDER BY cid")
      )
      assert.are.equal("0", all(db, "SELECT count(*) FROM e"))
      db:close()
      helpers.rmdir(dir)
    end)
  end
end)

describe("a table whose expressions call SQL functions", function()
  it("is read again after the handle is closed, whichever database is current", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE DATABASE b;
      CREATE FUNCTION b.f (x integer) RETURNS integer DETERMINISTIC RETURN x + 1;
      CREATE FUNCTION f (x integer) RETURNS integer DETERMINISTIC RETURN x + 100;
      CREATE TABLE b.t (a integer CHECK (f(a) < 50), d integer DEFAULT (f(5)),
        g integer GENERATED ALWAYS AS (f(a)) VIRTUAL);
      CREATE INDEX b.i ON t (f(a));
      INSERT INTO b.t (a) VALUES (1);
    ]]))
    db:close()
    db = assert(flatql.open(dir))
    assert.are.equal("1,6,2", all(db, "SELECT * FROM b.t"))
    assert(db:exec("USE b"))
    assert.are.equal("1", all(db, "SELECT a FROM t WHERE f(a) = 2"))
    assert(db:exec("USE main; INSERT INTO b.t (a) VALUES (2)"))
    local ok, err = db:exec("INSERT INTO b.t (a) VALUES (60)")
    assert.is_nil(ok)
    assert.are.equal("CHECK constraint failed: f(a) < 50", err and err.message)
    assert.are.equal("1,6,2|2,6,3", all(db, "SELECT * FROM b.t"))
    db:close()
    helpers.rmdir(dir)
  end)
end)
