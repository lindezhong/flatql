-- FINAL | NEW | OLD TABLE (a change) in FROM through the Lua API (delta.lua): prepared
-- statements, changes(), transactions, the files.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local function all(db, sql, params)
  local out = {}
  for row in db:rows(sql, params) do
    out[#out + 1] = tostring(row[1])
  end
  return table.concat(out, " ")
end

describe("a change in FROM", function()
  local db
  before_each(function()
    db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TABLE t (id INTEGER PRIMARY KEY, a INTEGER)"))
  end)
  after_each(function()
    db:close()
  end)

  it("runs once at each run of a prepared statement, with its parameters", function()
    local sql = "SELECT id * 100 + a + ? FROM FINAL TABLE (INSERT INTO t (a) VALUES (?)) AS n"
    for k = 1, 3 do
      assert.are.equal(tostring(k * 100 + k + 1000), all(db, sql, { 1000, k }))
    end
    assert.are.equal("1 2 3", all(db, "SELECT a FROM t"))
    local up = "SELECT sum(a) FROM OLD TABLE (UPDATE t SET a = a + 1) AS o"
    assert.are.equal("6", all(db, up))
    assert.are.equal("9", all(db, up))
    assert.are.equal(3, db:changes())
    assert.are.equal(9, db:total_changes())
  end)

  it("is undone with its savepoint, and by an error of the query", function()
    local new = "SELECT a FROM NEW TABLE (INSERT INTO t (a) VALUES (7)) AS n"
    assert(db:exec("BEGIN; SAVEPOINT s"))
    assert.are.equal("7", all(db, new))
    assert(db:exec("ROLLBACK TO s"))
    assert.are.equal("0", all(db, "SELECT count(*) FROM t"))
    assert(db:exec("COMMIT"))
    assert.is_false((pcall(all, db, new .. " WHERE a / 0 = 1")))
    assert.are.equal("0", all(db, "SELECT count(*) FROM t"))
    local bad = "SELECT * FROM NEW TABLE (INSERT OR FAIL INTO t VALUES (1, 1), (1, 2)) AS n"
    assert.is_false((pcall(all, db, bad)))
    assert.are.equal("0", all(db, "SELECT count(*) FROM t"))
  end)

  it("lets the table be written after a FINAL TABLE that failed", function()
    assert(db:exec([[
      CREATE TRIGGER g AFTER INSERT ON t WHEN new.a < 0
        BEGIN UPDATE t SET a = 0 WHERE id = new.id; END
    ]]))
    local ok, err = db:exec("SELECT a FROM FINAL TABLE (INSERT INTO t (a) VALUES (-1)) AS n")
    assert.is_nil(ok)
    assert.are.equal("27000", assert(err).sqlstate)
    assert(db:exec("INSERT INTO t (a) VALUES (-1)"))
    assert.are.equal("0", all(db, "SELECT a FROM t"))
  end)

  it("writes the files, and none of a read-only handle's", function()
    local dir = helpers.tmpdir()
    local d = assert(flatql.open(dir))
    assert(d:exec("CREATE TABLE t (id INTEGER PRIMARY KEY, a INTEGER)"))
    assert.are.equal("5", all(d, "SELECT a FROM FINAL TABLE (INSERT INTO t (a) VALUES (5)) AS n"))
    d:close()
    d = assert(flatql.open(dir, { readonly = true }))
    assert.are.equal("5", all(d, "SELECT a FROM t"))
    local ok, err = d:exec("SELECT a FROM OLD TABLE (DELETE FROM t) AS o")
    assert.is_nil(ok)
    assert.are.equal("READONLY", assert(err).code)
    d:close()
    helpers.rmdir(dir)
  end)
end)
