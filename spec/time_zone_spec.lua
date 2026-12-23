-- SET TIME ZONE through the Lua API: the zone is the session's; what files hold, indexes and
-- generated columns do not depend on it (types.east, datetime.lua).
local flatql = require("flatql")
local helpers = require("spec.helpers")

local function all(rows)
  local out = {}
  for row in rows do
    local parts = {}
    for i = 1, #row do
      parts[i] = tostring(row[i])
    end
    out[#out + 1] = table.concat(parts, "|")
  end
  return out
end

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

describe("the session's time zone", function()
  local dir
  before_each(function()
    dir = helpers.tmpdir()
  end)
  after_each(function()
    helpers.rmdir(dir)
  end)

  it("makes a prepared statement anew", function()
    local db = assert(flatql.open(":memory:"))
    local st = assert(db:prepare([[
      SELECT TIMESTAMPTZ '2024-01-01 00:00' = ?, TIMESTAMPTZ '2024-01-01']]))
    assert.same({ "1|2024-01-01 00:00:00+00" }, all(st:rows({ "2024-01-01 00:00Z" })))
    assert(db:exec("SET TIME ZONE INTERVAL '+02:00' HOUR TO MINUTE"))
    assert.same({ "0|2024-01-01 00:00:00+02" }, all(st:rows({ "2024-01-01 00:00Z" })))
    assert.same({ "1|2024-01-01 00:00:00+02" }, all(st:rows({ "2024-01-01 00:00" })))
    st:close()
    db:close()
  end)

  it("gives rows the zone of their statement", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TABLE t (z TIMESTAMPTZ); INSERT INTO t VALUES ('2024-01-01 00:00Z')"))
    local utc = db:rows("SELECT z FROM t")
    assert(db:exec("SET TIME ZONE 2"))
    local two = db:rows("SELECT z FROM t")
    assert(db:exec("SET TIME ZONE 3"))
    assert.same({ "2024-01-01 00:00:00+00" }, all(utc))
    assert.same({ "2024-01-01 02:00:00+02" }, all(two))
    assert.same({ "2024-01-01 03:00:00+03" }, all(db:rows("SELECT z FROM t")))
    db:close()
  end)

  it("is the session's, in a transaction too", function()
    local a, b = assert(flatql.open(dir)), assert(flatql.open(dir))
    assert(a:exec("CREATE TABLE t (z TIMESTAMPTZ)"))
    assert(a:exec("SET TIME ZONE INTERVAL '-08:00' HOUR TO MINUTE"))
    assert(a:exec("INSERT INTO t VALUES ('2024-01-01 00:00')"))
    assert.same({ "2024-01-01 08:00:00+00" }, all(b:rows("SELECT z FROM t")))
    assert(b:exec("BEGIN; SET TIME ZONE 1; ROLLBACK"))
    assert.same({ "2024-01-01 09:00:00+01" }, all(b:rows("SELECT z FROM t")))
    assert.same({ "2024-01-01 00:00:00-08" }, all(a:rows("SELECT z FROM t")))
    a:close()
    b:close()
    a = assert(flatql.open(dir))
    assert.same({ "2024-01-01 08:00:00+00" }, all(a:rows("SELECT z FROM t")))
    a:close()
  end)

  -- One session's clock runs statements of another session.
  it("is not mixed up by statements within statements", function()
    local b = assert(flatql.open(":memory:"))
    local seen
    local a = assert(flatql.open(":memory:", {
      clock = function()
        pcall(function()
          return b:rows("SELECT nothing")()
        end)
        seen = b:rows("SELECT TIMESTAMPTZ '2024-01-01 00:00Z' AS z")().z
        return 0
      end,
    }))
    assert(a:exec("SET TIME ZONE 5"))
    assert(b:exec("SET TIME ZONE -5"))
    assert.same(
      { "2024-01-01 05:00:00+05|1970-01-01|2024-01-01 05:00:00+05" },
      all(a:rows([[SELECT CAST(z AS TEXT), CURRENT_DATE, CAST(z AS TEXT)
        FROM (SELECT TIMESTAMPTZ '2024-01-01 00:00Z' AS z)]]))
    )
    assert.are.equal("2023-12-31 19:00:00-05", seen)
    a:close()
    b:close()
  end)

  it("changes no file, index or generated column", function()
    local texts = {}
    for i, zone in ipairs({ "LOCAL", "INTERVAL '+09:30' HOUR TO MINUTE", "-8" }) do
      local d = dir .. "/" .. i
      helpers.mkdir(d)
      local db = assert(flatql.open(d))
      assert(db:exec("SET TIME ZONE " .. zone))
      assert(db:exec([[
        CREATE TABLE t (id INT PRIMARY KEY, z TIMESTAMPTZ, day DATE AS (CAST(z AS DATE)) STORED);
        CREATE INDEX i ON t (CAST(z AS DATE));
        CREATE INDEX p ON t (id) WHERE CAST(z AS TIME) > TIME '12:00'
      ]]))
      for k = 1, 6 do
        local sql = "INSERT INTO t (id, z) VALUES (%d, TIMESTAMPTZ '2024-01-%02d %02d:30Z')"
        assert(db:exec(sql:format(k, k, k * 4 - 1)))
      end
      assert(db:exec("UPDATE t SET z = z + INTERVAL '1' HOUR WHERE id > 3"))
      texts[i] = read(d .. "/t.json")
      for _, where in ipairs({
        "CAST(z AS DATE) = DATE '2024-01-05'",
        "CAST(z AS TIME) > TIME '12:00'",
        "CAST(z AS TIME) > TIME '12:00' AND id > 1",
      }) do
        local sql = "SELECT id FROM t %s WHERE %s ORDER BY id"
        assert.same(
          all(db:rows(sql:format("NOT INDEXED", where))),
          all(db:rows(sql:format("", where))),
          zone .. " " .. where
        )
      end
      db:close()
      db = assert(flatql.open(d))
      assert(db:exec("SET TIME ZONE " .. zone))
      assert.same({ "ok" }, all(db:rows("PRAGMA integrity_check")))
      db:close()
    end
    assert.are.equal(texts[1], texts[2])
    assert.are.equal(texts[1], texts[3])
  end)

  it("is no part of a TIME WITH TIME ZONE in a file", function()
    local db = assert(flatql.open(dir))
    assert(db:exec([[
      SET TIME ZONE 3;
      CREATE TABLE t (id INT PRIMARY KEY, t TIME WITH TIME ZONE);
      INSERT INTO t VALUES (1, '10:00:00.5+05:30'), (2, '10:00'), (3, NULL)
    ]]))
    db:close()
    local text = read(dir .. "/t.json")
    assert.is_truthy(text:find('"10:00:00.5+05:30"', 1, true))
    assert.is_truthy(text:find('"10:00:00+03:00"', 1, true))
    db = assert(flatql.open(dir))
    assert.same(
      { "10:00:00.5+05:30|timetz", "10:00:00+03|timetz", "NULL|null" },
      all(db:rows("SELECT t, typeof(t) FROM t ORDER BY id"))
    )
    -- a time without an offset in a file is in UTC, whoever reads it
    db:close()
    local f = assert(io.open(dir .. "/t.json", "wb"))
    f:write('[{"id": 1, "t": "10:00"}]')
    f:close()
    db = assert(flatql.open(dir))
    assert(db:exec("SET TIME ZONE 3"))
    assert.same({ "10:00:00+00" }, all(db:rows("SELECT t FROM t")))
    db:close()
  end)

  -- 0.12.0 took TIMETZ for a type it did not know, NUMERIC.
  it("says what an old TIMETZ column holds", function()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TABLE t (id INT, t TIMETZ); INSERT INTO t VALUES (1, NULL)"))
    db:close()
    local f = assert(io.open(dir .. "/t.json", "wb"))
    f:write('[{"id": 1, "t": 5}]')
    f:close()
    db = assert(flatql.open(dir))
    local ok, err = db:exec("SELECT * FROM t")
    assert.is_falsy(ok)
    assert.is_truthy(tostring(err):find("INTEGER value 5 does not fit its type", 1, true))
    db:close()
  end)
end)
