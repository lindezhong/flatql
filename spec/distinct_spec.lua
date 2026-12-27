-- Distinct types (distinct.lua) where a script of statements cannot see them: closed and
-- opened again, a catalog written by hand or by an earlier version, parameters, an attached
-- database.
local flatql = require("flatql")
local helpers = require("spec.helpers")

describe("distinct types", function()
  local dir, db

  local function row(sql, params)
    return getmetatable(assert(db:rows(sql, params)())).values
  end

  local function refused(sql, sqlstate)
    local ok, e = db:exec(sql)
    assert.is_nil(ok)
    ---@cast e flatql.Error
    assert.are.equal(sqlstate, e.sqlstate, e.message)
    return e.message
  end

  local function write(text)
    local f = assert(io.open(dir .. "/.flatql/types.json", "wb"))
    f:write(text)
    f:close()
  end

  before_each(function()
    dir = helpers.tmpdir()
    db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TYPE usd AS decimal(10, 2) CAST (DISTINCT AS SOURCE) WITH amount;
      CREATE TABLE t (id integer PRIMARY KEY, price usd);
      INSERT INTO t VALUES (1, 5), (2, usd(7.5));
      CREATE VIEW v AS SELECT price, amount(price) * 2 AS twice FROM t;
      CREATE FUNCTION f (x usd) RETURNS usd RETURN usd(amount(x) + 1);
      CREATE FUNCTION f (x integer) RETURNS integer RETURN x;
    ]]))
  end)

  after_each(function()
    db:close()
  end)

  it("are there when the database is opened again", function()
    db:close()
    db = assert(flatql.open(dir))
    assert.are.same(
      { "5.00", "10.00" },
      row("SELECT CAST(amount(price) AS text), CAST(twice AS text) FROM v")
    )
    assert.are.same({ "6.00", 1 }, row("SELECT CAST(amount(f(price)) AS text), f(1) FROM t"))
    refused("SELECT price + 1 FROM v", "42883")
    refused("CREATE TYPE usd AS integer", "42710")
    refused("DROP TYPE usd", "2BP01")
    assert(db:exec("DROP TYPE usd CASCADE"))
    assert.are.same({ 0 }, row("SELECT count(*) FROM flatql.types"))
    db:close()
    db = assert(flatql.open(dir))
    assert.are.same({ 1 }, row("SELECT * FROM t"))
  end)

  it("take the values of parameters, which have no type", function()
    assert.are.same({ 2 }, row("SELECT id FROM t WHERE price = ?", { 7.5 }))
    assert.are.same({ 2 }, row("SELECT id FROM t WHERE price = usd(?)", { 7.5 }))
    assert(db:exec("INSERT INTO t VALUES (3, ?)", { 1 }))
    assert.are.same({ 3 }, row("SELECT count(*) FROM t"))
  end)

  it("are checked in prepared statements planned before them", function()
    assert(db:exec("CREATE TABLE u (x integer)"))
    local st = assert(db:prepare("SELECT x + 1 FROM u"))
    assert(st:rows())
    assert(db:exec("CREATE TYPE len AS integer; ALTER TABLE u ALTER COLUMN x TYPE len"))
    local ok, e = pcall(function()
      return st:rows()()
    end)
    assert.is_false(ok)
    assert.truthy(tostring(e):find("operator does not exist: len + integer", 1, true))
  end)

  it("go back with a transaction", function()
    assert(db:exec("BEGIN; CREATE TYPE len AS integer; CREATE TABLE u (x len); ROLLBACK"))
    refused("DROP TYPE len", "42704")
    assert(db:exec("BEGIN; DROP TYPE usd CASCADE; ROLLBACK"))
    refused("SELECT price + 1 FROM t", "42883")
  end)

  it("are of an attached database, which has its own", function()
    local other = helpers.tmpdir()
    local o = assert(flatql.open(other))
    assert(o:exec([[
      CREATE TYPE usd AS integer;
      CREATE TABLE p (x usd);
      INSERT INTO p VALUES (1);
      CREATE VIEW pv AS SELECT x, usd(1) = x AS same FROM p;
      CREATE DOMAIN short AS varchar(3) CHECK (VALUE <> 'x');
      CREATE CHARACTER SET own AS GET latin1;
      CREATE TABLE q (a short, b varchar(5) CHARACTER SET own);
    ]]))
    o:close()
    assert(db:exec("ATTACH '" .. other .. "' AS o"))
    assert.are.same({ 1, 1 }, row("SELECT * FROM o.pv"))
    refused("SELECT x + 1 FROM o.p", "42883")
    refused("SELECT x = usd(1) FROM o.p", "42883") -- (main's type of the name)
    assert.are.same({ 1 }, row("SELECT x = o.usd(1) FROM o.p"))
    refused("CREATE TABLE bad (x o.usd)", "42P17")
    refused("CREATE TABLE bad (LIKE o.p)", "42P17")
    -- LIKE: what cannot be named from here gives way to what it is made from.
    assert(db:exec("CREATE TABLE q (LIKE o.q)"))
    local typed = "SELECT group_concat(type, ', ') FROM flatql.columns WHERE tbl_name = 'q'"
    assert.are.same({ "varchar(3), varchar(5) CHARACTER SET LATIN1" }, row(typed))
    db:close()
    db = assert(flatql.open(dir))
  end)

  it("are none in a database of a version without them", function()
    assert(db:exec("DROP TYPE usd CASCADE"))
    db:close()
    os.remove(dir .. "/.flatql/types.json")
    db = assert(flatql.open(dir))
    assert.are.same({ 0 }, row("SELECT count(*) FROM flatql.types"))
    assert(db:exec("CREATE TYPE usd AS integer"))
    assert.are.same({ 1 }, row("SELECT usd(1)"))
  end)

  it("are refused when written wrong by hand", function()
    db:close()
    local good = '{"schema": "main", "name": "usd", "source": "integer"}'
    for text, said in pairs({
      ['[{"schema": "main", "name": "usd"}]'] = "type usd needs its source, or its attributes",
      ["[" .. good .. ", " .. good .. "]"] = "type usd is there twice",
    }) do
      write(text)
      local opened, e = flatql.open(dir)
      local d
      if opened then
        d, e = opened:exec("SELECT usd(1)")
      end
      assert.is_nil(d)
      assert.truthy(tostring(e):find(said, 1, true))
    end
    write("[" .. good .. "]")
    db = assert(flatql.open(dir))
  end)
end)
