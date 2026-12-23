-- User-defined casts (usercast.lua) where a script of statements cannot see them: closed and opened
-- again in each file format, an attached database, a copy, a catalog written by hand or by an
-- earlier version, prepared statements, transactions.
local flatql = require("flatql")
local helpers = require("spec.helpers")

describe("user-defined casts", function()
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
        v[i] = type(x) == "number" and ("%.14g"):format(x) or tostring(x) -- (5.4: 150.0)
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
    local f = assert(io.open(dir .. "/.flatql/casts.json", "wb"))
    f:write(text)
    f:close()
  end

  before_each(function()
    dir = helpers.tmpdir()
    open(dir)
    assert(db:exec([[
      CREATE TYPE usd AS decimal(10, 2);
      CREATE FUNCTION cents (x usd) RETURNS integer DETERMINISTIC RETURN decimal(x) * 100;
      CREATE CAST (usd AS integer) WITH FUNCTION cents (usd);
    ]]))
  end)

  after_each(close)

  for _, format in ipairs({ "csv", "json", "jsonc", "yaml" }) do
    it("are there when the database is opened again (" .. format .. ")", function()
      assert(db:exec(([[
        CREATE TABLE t (id integer, a usd) USING %s;
        CREATE INDEX i ON t (CAST(a AS integer));
        CREATE VIEW v AS SELECT CAST(a AS integer) FROM t;
        INSERT INTO t VALUES (1, 1.5), (2, NULL);
        DROP CAST (decimal AS usd);
      ]]):format(format)))
      open(dir)
      assert.are.same({ "150", "NULL" }, rows("SELECT CAST(a AS integer) FROM t"))
      assert.are.same({ "1.50" }, rows("SELECT a FROM t WHERE CAST(a AS integer) = 150"))
      refused("SELECT CAST(5 AS usd)", "42846")
      open(":memory:")
      assert(db:exec("ATTACH '" .. dir .. "' AS far"))
      assert.are.same({ "150", "NULL" }, rows("SELECT * FROM far.v"))
      assert.are.same({ "700" }, rows("SELECT CAST(far.usd(7) AS integer)"))
      refused("DROP CAST (far.usd AS integer)", "2BP01")
      assert(db:exec("DROP CAST (far.usd AS integer) CASCADE"))
      open(dir)
      refused("SELECT CAST(a AS integer) FROM t", "42846")
      refused("SELECT * FROM v", "42P01")
    end)
  end

  it("are of the types' and the function's one database", function()
    open(":memory:")
    assert(db:exec("ATTACH '" .. dir .. "' AS far"))
    assert(db:exec([[
      CREATE TYPE len AS integer;
      CREATE FUNCTION f (x len) RETURNS bigint DETERMINISTIC RETURN 1;
      CREATE FUNCTION g (x far.usd) RETURNS bigint DETERMINISTIC RETURN 1;
    ]]))
    refused("CREATE CAST (len AS far.usd) WITH FUNCTION f", "42P17")
    refused("CREATE CAST (far.usd AS bigint) WITH FUNCTION main.g", "42P17")
    assert(db:exec("CREATE CAST (len AS bigint) WITH FUNCTION f"))
    assert.are.same({ "len" }, rows("SELECT source FROM flatql.casts"))
  end)

  it("go with VACUUM INTO", function()
    local copy = helpers.tmpdir()
    assert(db:exec("VACUUM INTO '" .. copy .. "/m'"))
    open(copy .. "/m")
    assert.are.same({ "500" }, rows("SELECT CAST(usd(5) AS integer)"))
  end)

  it("change what a prepared statement means", function()
    local st = assert(db:prepare("SELECT CAST(usd(5) AS integer)"))
    local function value()
      local row, e = st:rows()()
      return row and getmetatable(row).values[1], e
    end
    assert.are.equal(500, value())
    assert(db:exec("DROP CAST (usd AS integer)"))
    assert.is_false(pcall(value) and value() ~= nil)
    assert(db:exec([[
      CREATE FUNCTION whole (x usd) RETURNS integer DETERMINISTIC RETURN decimal(x);
      CREATE CAST (usd AS integer) WITH FUNCTION whole;
    ]]))
    assert.are.equal(5, value())
  end)

  it("are undone with their transaction", function()
    assert(db:exec([[
      BEGIN;
      DROP CAST (usd AS integer);
      SAVEPOINT s;
      DROP CAST (usd AS decimal);
      ROLLBACK TO s;
    ]]))
    assert.are.same({ "1.00" }, rows("SELECT CAST(usd(1) AS decimal(10, 2))"))
    refused("SELECT CAST(usd(5) AS integer)", "42846")
    db:exec("ROLLBACK")
    assert.are.same({ "500" }, rows("SELECT CAST(usd(5) AS integer)"))
  end)

  it("read the values of an array given by the function's caller, in a recursion too", function()
    assert(db:exec([[
      CREATE TYPE n AS integer;
      CREATE FUNCTION fact (x n) RETURNS bigint DETERMINISTIC
        RETURN CASE WHEN integer(x) < 2 THEN 1 ELSE integer(x) * fact(n(integer(x) - 1)) END;
      CREATE CAST (n AS bigint) WITH FUNCTION fact;
    ]]))
    assert.are.same(
      { "120|[1,2,6]" },
      rows([[
      SELECT CAST(n(5) AS bigint), CAST(ARRAY[n(1), n(2), n(3)] AS bigint ARRAY)
    ]])
    )
  end)

  it("are none in a database of an earlier version", function()
    close()
    os.remove(dir .. "/.flatql/casts.json")
    open(dir)
    assert.are.same({ "0" }, rows("SELECT count(*) FROM flatql.casts"))
    assert(db:exec("CREATE CAST (usd AS integer) WITH FUNCTION cents"))
  end)

  it("written by hand are checked", function()
    local one = '{"schema": "main", "source": "usd", "target": "integer", "routine": "cents"'
    for _, c in ipairs({
      { '[{"schema": "main", "source": "usd"}]', "a cast needs its schema, source and target" },
      { "[" .. one .. "}, " .. one .. "}]", "the cast from usd to integer is there twice" },
    }) do
      close()
      write(c[1])
      local ok, e = pcall(function()
        open(dir)
        rows("SELECT * FROM flatql.casts")
      end)
      assert.is_false(ok)
      assert.matches(c[2], tostring(type(e) == "table" and e.message or e), 1, true)
      write("[]")
      open(dir)
    end
    close()
    write("[" .. one:gsub("cents", "gone") .. "}]")
    open(dir)
    refused("SELECT CAST(usd(5) AS integer)", "42883")
  end)
end)
