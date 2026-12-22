-- Triggers kept in a database's files, the state a statement failing in one leaves, and
-- the depth they nest to on each interpreter (spec/sql/trigger.test has their SQL, beside
-- SQLite's).
local flatql = require("flatql")
local helpers = require("spec.helpers")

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

describe("triggers", function()
  it("are kept in flatql.tables and fire after the database is opened again", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TABLE t (a INTEGER); CREATE TABLE log (x INTEGER)"))
    assert(
      db:exec("CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO log VALUES (new.a * 2); END")
    )
    db:close()
    db = assert(flatql.open(dir))
    assert(db:exec("INSERT INTO t VALUES (4)"))
    assert.are.equal("8", all(db, "SELECT x FROM log"))
    assert.are.equal(
      "tr,trigger",
      all(db, "SELECT name, type FROM flatql.tables WHERE name = 'tr'")
    )
    assert(db:exec("DROP TRIGGER tr"))
    db:close()
    db = assert(flatql.open(dir))
    assert(db:exec("INSERT INTO t VALUES (5)"))
    assert.are.equal("8", all(db, "SELECT x FROM log"))
    db:close()
    helpers.rmdir(dir)
  end)

  it("of the standard's form keep their order after the database is opened again", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec([[CREATE TABLE t (a INTEGER); CREATE TABLE log (x TEXT);
      CREATE TRIGGER z AFTER INSERT ON t REFERENCING NEW AS n FOR EACH ROW
        INSERT INTO log VALUES ('z' || n.a);
      CREATE TRIGGER a AFTER INSERT ON t FOR EACH ROW BEGIN ATOMIC
        INSERT INTO log VALUES ('a' || new.a); END;
      CREATE TRIGGER m AFTER INSERT ON t FOR EACH ROW INSERT INTO log VALUES ('m' || new.a)]]))
    db:close()
    db = assert(flatql.open(dir))
    assert(db:exec("INSERT INTO t VALUES (1), (2)"))
    assert.are.equal("z1|z2|a1|a2|m1|m2", all(db, "SELECT x FROM log"))
    db:close()
    helpers.rmdir(dir)
  end)

  it("of the standard's form fire for a table dropped while it is there", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec([[CREATE TABLE log (x INTEGER);
      CREATE TABLE t (id INTEGER PRIMARY KEY, up INT REFERENCES t ON DELETE CASCADE);
      CREATE TRIGGER tr AFTER DELETE ON t FOR EACH ROW
        INSERT INTO log SELECT old.id * 10 + count(*) FROM t;
      INSERT INTO t VALUES (1, NULL), (2, 1), (3, 2); DROP TABLE t]]))
    assert.are.equal("30|20", all(db, "SELECT x FROM log"))
    db:close()
  end)

  it("leave nothing of a statement that failed in one", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TABLE t (a); CREATE TABLE log (x)"))
    assert(db:exec([[CREATE TRIGGER tr AFTER INSERT ON t BEGIN
      INSERT INTO log VALUES (new.a);
      SELECT CASE WHEN new.a > 1 THEN raise(abort, 'too big') END;
    END]]))
    local ok, err = db:exec("INSERT INTO t VALUES (1), (2)")
    assert.is_nil(ok)
    assert.matches("too big", tostring(err), 1, true)
    assert.are.equal("", all(db, "SELECT x FROM log"))
    -- The next statement fires it as the first did, and a subquery sees its own rows.
    assert(db:exec("INSERT INTO t VALUES (1)"))
    assert.are.equal("1", all(db, "SELECT x FROM log"))
    assert.are.equal("1", all(db, "SELECT (SELECT count(*) FROM log)"))
    db:close()
  end)

  it("nest 1000 deep, as SQLite's", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec("PRAGMA recursive_triggers = 1; CREATE TABLE r (x INTEGER)"))
    assert(db:exec([[CREATE TRIGGER deep AFTER INSERT ON r WHEN new.x < 1000 BEGIN
      INSERT INTO r VALUES (new.x + 1);
    END]]))
    assert(db:exec("INSERT INTO r VALUES (1)"))
    assert.are.equal("1000", all(db, "SELECT count(*) FROM r"))
    assert(db:exec("DELETE FROM r"))
    assert(db:exec("DROP TRIGGER deep"))
    assert(db:exec([[CREATE TRIGGER deeper AFTER INSERT ON r WHEN new.x < 1001 BEGIN
      INSERT INTO r VALUES (new.x + 1);
    END]]))
    local ok, err = db:exec("INSERT INTO r VALUES (1)")
    assert.is_nil(ok)
    assert.matches("triggers nested too deep", tostring(err), 1, true)
    assert.are.equal("0", all(db, "SELECT count(*) FROM r"))
    db:close()
  end)
end)
