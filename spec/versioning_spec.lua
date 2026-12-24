-- System-versioned tables where a script cannot show them: the times (a clock of the test's), the
-- rows in the three file formats, files edited by hand, ROLLBACK, two handles (spec/sql/
-- system_versioning.test has the statements).
local flatql = require("flatql")
local helpers = require("spec.helpers")

local function read(path)
  local f = assert(io.open(path, "rb"))
  local text = f:read("*a")
  f:close()
  return text
end

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local START = 1735689600000 -- 2025-01-01 00:00:00 UTC

local TABLE = "CREATE TABLE t (id INTEGER PRIMARY KEY, a INTEGER, "
  .. "s TIMESTAMP(6) WITH TIME ZONE GENERATED ALWAYS AS ROW START, "
  .. "e TIMESTAMP(6) WITH TIME ZONE GENERATED ALWAYS AS ROW END, "
  .. "PERIOD FOR SYSTEM_TIME (s, e))"
local VERSIONED = TABLE .. " %sWITH SYSTEM VERSIONING"
local FOREVER = "9999-12-31 23:59:59.999999+00"

describe("a system-versioned table", function()
  local dir, now
  local open = {}
  before_each(function()
    dir, now, open = helpers.tmpdir(), START, {}
  end)
  after_each(function()
    for _, db in ipairs(open) do
      db:close()
    end
    helpers.rmdir(dir)
  end)

  local function connect(path)
    local db = assert(flatql.open(path or dir, {
      clock = function()
        return now
      end,
    }))
    open[#open + 1] = db
    return db
  end
  local function exec(db, sql)
    assert(db:exec(sql))
  end
  local function fails(db, sql, text)
    local ok, err = db:exec(sql)
    assert.falsy(ok)
    assert.are.equal(text, assert(err).message)
    return err
  end

  -- The rows of the table as its store has them: current ones, then old versions.
  local function versions(db)
    local out = {}
    db:exec("SELECT count(*) FROM t")
    local _, def, st = db.dbs:find("main", "t")
    for _, list in ipairs({ st.rows, st.history or {} }) do
      for _, row in ipairs(list) do
        local v = {}
        for i in ipairs(def.columns) do
          v[i] = tostring(row[i])
        end
        out[#out + 1] = table.concat(v, " ")
      end
    end
    return out
  end

  it("keeps what an UPDATE and a DELETE take away, by the transaction's time", function()
    local db = connect(":memory:")
    exec(db, VERSIONED:format(""))
    exec(db, "INSERT INTO t (id, a) VALUES (1, 10), (2, 20)")
    now = now + 1000
    exec(db, "UPDATE t SET a = 11 WHERE id = 1")
    now = now + 1000
    exec(db, "BEGIN")
    exec(db, "UPDATE t SET a = 12 WHERE id = 1")
    now = now + 5000
    exec(db, "UPDATE t SET a = 13 WHERE id = 1")
    exec(db, "DELETE FROM t WHERE id = 2")
    exec(db, "INSERT INTO t (id, a) VALUES (3, 30)")
    exec(db, "DELETE FROM t WHERE id = 3")
    exec(db, "COMMIT")
    assert.are.same({
      "1 13 2025-01-01 00:00:02+00 " .. FOREVER .. " false",
      "1 10 2025-01-01 00:00:00+00 2025-01-01 00:00:01+00 true",
      "1 11 2025-01-01 00:00:01+00 2025-01-01 00:00:02+00 true",
      "2 20 2025-01-01 00:00:00+00 2025-01-01 00:00:02+00 true",
    }, versions(db))
  end)

  it("undoes them with ROLLBACK, ROLLBACK TO and a failed statement", function()
    local db = connect(":memory:")
    exec(db, VERSIONED:format(""))
    exec(db, "INSERT INTO t (id, a) VALUES (1, 10), (2, 20)")
    local before = versions(db)
    now = now + 1000
    exec(db, "BEGIN")
    exec(db, "UPDATE t SET a = 11")
    exec(db, "ROLLBACK")
    assert.are.same(before, versions(db))
    exec(db, "BEGIN")
    exec(db, "SAVEPOINT x")
    exec(db, "DELETE FROM t")
    exec(db, "ROLLBACK TO x")
    exec(db, "COMMIT")
    assert.are.same(before, versions(db))
    fails(db, "UPDATE t SET id = 5", "UNIQUE constraint failed: t.id")
    assert.are.same(before, versions(db))
  end)

  it("loses no version of two transactions in one tick, refuses a clock set back", function()
    local db = connect(":memory:")
    exec(db, VERSIONED:format(""))
    exec(db, "INSERT INTO t (id, a) VALUES (1, 10)")
    exec(db, "UPDATE t SET a = 11")
    exec(db, "UPDATE t SET a = 12")
    assert.are.same({
      "1 12 2025-01-01 00:00:00.000002+00 " .. FOREVER .. " false",
      "1 10 2025-01-01 00:00:00+00 2025-01-01 00:00:00.000001+00 true",
      "1 11 2025-01-01 00:00:00.000001+00 2025-01-01 00:00:00.000002+00 true",
    }, versions(db))
    now = now - 60000
    local err = fails(
      db,
      "UPDATE t SET a = 13",
      "invalid row version: a row of t starts at 2025-01-01 00:00:00.000002+00, "
        .. "after this transaction's time"
    )
    assert.are.equal("2201H", err.sqlstate)
    assert.are.equal(3, #versions(db))
  end)

  it("gives the rows of a time, a prepared statement's too", function()
    local db = connect(":memory:")
    exec(db, VERSIONED:format(""))
    exec(db, "INSERT INTO t (id, a) VALUES (1, 10), (2, 20)")
    now = now + 1000
    exec(db, "UPDATE t SET a = 11 WHERE id = 1")
    now = now + 1000
    exec(db, "DELETE FROM t WHERE id = 2")
    local function rows(clause, ...)
      local st = assert(db:prepare("SELECT a FROM t FOR SYSTEM_TIME " .. clause .. " ORDER BY a"))
      local out = {}
      for row in st:rows({ ... }) do
        out[#out + 1] = row[1]
      end
      return table.concat(out, " ")
    end
    local at = "2025-01-01 00:00:%s+00"
    local before, first, second, third =
      "2024-12-31 23:59:59.999999+00", at:format("00"), at:format("01"), at:format("02")
    assert.are.equal("", rows("AS OF ?", before))
    assert.are.equal("10 20", rows("AS OF ?", first))
    assert.are.equal("10 20", rows("AS OF ?", at:format("00.999999")))
    assert.are.equal("11 20", rows("AS OF ?", second))
    assert.are.equal("11", rows("AS OF ?", third))
    assert.are.equal("10 20", rows("FROM ? TO ?", before, second))
    assert.are.equal("10 11 20", rows("BETWEEN ? AND ?", before, second))
    assert.are.equal("10 11 20", rows("BETWEEN SYMMETRIC ? AND ?", second, before))
    assert.are.equal("", rows("FROM ? TO ?", second, second))
    assert.are.equal("11 20", rows("BETWEEN ? AND ?", second, second))
    assert.are.equal("", rows("BETWEEN ? AND ?", third, second))
    local one = assert(db:prepare("SELECT count(*) FROM t FOR SYSTEM_TIME AS OF ?"))
    for _, want in ipairs({ { before, 0 }, { first, 2 }, { third, 1 }, { before, 0 } }) do
      for row in one:rows({ want[1] }) do
        assert.are.equal(want[2], row[1])
      end
    end
  end)

  it("has the times without versioning too, and no old version", function()
    local db = connect(":memory:")
    exec(db, TABLE)
    exec(db, "INSERT INTO t (id, a) VALUES (1, 10)")
    now = now + 1000
    exec(db, "UPDATE t SET a = 11")
    assert.are.same({ "1 11 2025-01-01 00:00:01+00 " .. FOREVER }, versions(db))
  end)

  for _, format in ipairs({ "json", "csv", "yaml" }) do
    it("writes them in the " .. format .. " file and reads them again", function()
      local db = connect()
      exec(db, VERSIONED:format("USING " .. format .. " "))
      exec(db, "INSERT INTO t (id, a) VALUES (1, 10), (2, 20)")
      now = now + 1000
      exec(db, "UPDATE t SET a = 11 WHERE id = 1")
      now = now + 1000
      exec(db, "ALTER TABLE t ADD COLUMN b INTEGER DEFAULT 7")
      exec(db, "DELETE FROM t WHERE id = 2")
      local want = versions(db)
      assert.are.equal(3, #want)
      assert.are.same(want, versions(connect()))
      exec(db, "VACUUM")
      assert.are.same(want, versions(connect()))
      exec(db, "VACUUM INTO '" .. dir .. "/copy'")
      assert.are.same(want, versions(connect(dir .. "/copy")))
      exec(db, "INSERT INTO t (id, a) VALUES (3, 30)")
      assert.are.equal(4, #versions(connect()))
      for row in db:rows("PRAGMA integrity_check") do
        assert.are.equal("ok", row[1])
      end
    end)
  end

  for _, format in ipairs({ "json", "csv", "yaml" }) do
    it("starts and stops keeping versions in a " .. format .. " file", function()
      local db = connect()
      exec(db, "CREATE TABLE t (id INTEGER PRIMARY KEY, a INTEGER) USING " .. format)
      exec(db, "INSERT INTO t VALUES (1, 10), (2, 20)")
      local plain = read(dir .. "/t." .. format)
      now = now + 1000
      exec(
        db,
        "ALTER TABLE t ADD PERIOD FOR SYSTEM_TIME (s, e) "
          .. "ADD COLUMN s TIMESTAMP(6) GENERATED ALWAYS AS ROW START "
          .. "ADD COLUMN e TIMESTAMP(6) GENERATED ALWAYS AS ROW END"
      )
      exec(db, "ALTER TABLE t ADD SYSTEM VERSIONING")
      now = now + 1000
      exec(db, "UPDATE t SET a = 11 WHERE id = 1")
      local forever = "9999-12-31 23:59:59.999999"
      local want = {
        "1 11 2025-01-01 00:00:02 " .. forever .. " false",
        "2 20 2025-01-01 00:00:01 " .. forever .. " false",
        "1 10 2025-01-01 00:00:01 2025-01-01 00:00:02 true",
      }
      assert.are.same(want, versions(db))
      assert.are.same(want, versions(connect()))
      exec(db, "BEGIN")
      exec(db, "ALTER TABLE t DROP SYSTEM VERSIONING")
      exec(db, "ROLLBACK")
      assert.are.same(want, versions(db))
      exec(db, "ALTER TABLE t DROP SYSTEM VERSIONING")
      exec(db, "ALTER TABLE t DROP PERIOD FOR SYSTEM_TIME")
      assert.are.same({ "1 11", "2 20" }, versions(connect()))
      exec(db, "UPDATE t SET a = 10 WHERE id = 1")
      assert.are.equal(plain, read(dir .. "/t." .. format))
    end)
  end

  it("keeps each record's place in the file, a new version last", function()
    local db = connect()
    exec(db, VERSIONED:format(""))
    exec(db, "INSERT INTO t (id, a) VALUES (1, 10)")
    now = now + 1000
    exec(db, "UPDATE t SET a = 11")
    local text = read(dir .. "/t.json")
    local first = text:find('"a": 11', 1, true)
    local mark = text:find('"_flatql_history": false', 1, true)
    local old = text:find('"_flatql_history": true', 1, true)
    assert.truthy(first and mark and old and first < mark and mark < old)
  end)

  it("reads a file edited by hand: a mark left out, one that is wrong", function()
    local db = connect()
    exec(db, VERSIONED:format(""))
    exec(db, "INSERT INTO t (id, a) VALUES (1, 10)")
    now = now + 1000
    exec(db, "UPDATE t SET a = 11")
    local want = versions(db)
    local text = read(dir .. "/t.json")
    write(dir .. "/t.json", (text:gsub(',%s*"_flatql_history": %a+', "")))
    assert.are.same(want, versions(connect()))
    write(dir .. "/t.json", (text:gsub('"_flatql_history": true', '"_flatql_history": false')))
    local _, err = connect():exec("SELECT * FROM t")
    assert.are.equal("CORRUPT", assert(err).code)
    local says = "_flatql_history is false but column e says 2025-01-01 00:00:01+00"
    assert.truthy(assert(err).message:find(says, 1, true))
    write(dir .. "/t.json", text)
    local columns = read(dir .. "/.flatql/columns.json")
    write(dir .. "/.flatql/columns.json", (columns:gsub("_flatql_history", "_flatql_other")))
    local bad, open_error = flatql.open(dir)
    if bad then
      _, open_error = bad:exec("SELECT * FROM t")
      bad:close()
    end
    says = "the column name _flatql_other is reserved for internal use"
    assert.truthy(assert(open_error).message:find(says, 1, true))
  end)

  it("is shown as its CREATE TABLE, which makes it again", function()
    local db = connect(":memory:")
    exec(db, VERSIONED:format(""))
    local catalog = require("flatql.catalog")
    local _, def = db.dbs:find("main", "t")
    local sql = catalog.create_sql(def)
    assert.are.equal(
      "CREATE TABLE t (id INTEGER PRIMARY KEY, a INTEGER, "
        .. "s TIMESTAMP(6) WITH TIME ZONE GENERATED ALWAYS AS ROW START, "
        .. "e TIMESTAMP(6) WITH TIME ZONE GENERATED ALWAYS AS ROW END, "
        .. "PERIOD FOR SYSTEM_TIME (s, e)) WITH SYSTEM VERSIONING",
      sql
    )
    local other = connect(":memory:")
    exec(other, sql)
    _, def = other.dbs:find("main", "t")
    assert.are.equal(sql, catalog.create_sql(def))
  end)
end)
