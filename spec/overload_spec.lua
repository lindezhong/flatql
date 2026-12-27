-- Overloaded routines (overload.lua) where a script of statements cannot see them: closed and
-- opened again, a catalog written by hand or by an earlier version, prepared statements.
local flatql = require("flatql")
local helpers = require("spec.helpers")

describe("overloaded routines", function()
  local dir, db

  local function row(sql)
    return getmetatable(assert(db:rows(sql)())).values
  end

  local function catalog(change)
    local path = dir .. "/.flatql/routines.json"
    local f = assert(io.open(path, "rb"))
    local text = f:read("*a")
    f:close()
    f = assert(io.open(path, "wb"))
    f:write((change(text)))
    f:close()
  end

  -- The error of a database that does not open, or whose first statement fails.
  local function refused()
    local opened, e = flatql.open(dir)
    local ok
    if opened then
      ok, e = opened:exec("SELECT f(1)")
    end
    assert.is_nil(ok)
    return tostring(e)
  end

  before_each(function()
    dir = helpers.tmpdir()
    db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TABLE t (a integer);
      INSERT INTO t VALUES (1);
      CREATE FUNCTION f (n integer) RETURNS integer RETURN 1;
      CREATE FUNCTION f (d date) RETURNS integer SPECIFIC f_day RETURN 2;
      CREATE FUNCTION f (n integer, m integer) RETURNS integer RETURN 3;
      CREATE VIEW v AS SELECT f(a) AS x, f(DATE '2026-01-01') AS y, f(a, a) AS z FROM t;
    ]]))
  end)

  after_each(function()
    db:close()
  end)

  it("are told apart when the database is opened again", function()
    db:close()
    db = assert(flatql.open(dir))
    assert.are.same({ 1, 2, 3 }, row("SELECT * FROM v"))
    assert.are.same(
      { "f,f_day,f_2" },
      row("SELECT group_concat(specific, ',') FROM flatql.routines")
    )
    local ok, e = db:exec("DROP SPECIFIC FUNCTION f_day")
    assert.is_nil(ok)
    ---@cast e flatql.Error
    assert.are.equal("2BP01", e.sqlstate)
    assert(db:exec("DROP VIEW v; DROP SPECIFIC FUNCTION f_day; DROP FUNCTION f (integer)"))
    assert.are.same({ 3 }, row("SELECT f(1, 2)"))
  end)

  it("have their names' types, and their specific names, once in a catalog", function()
    db:close()
    catalog(function(text)
      return text:gsub("date", "integer"):gsub("DATE", "INTEGER")
    end)
    assert.truthy(refused():find("routine f is there twice"))
    catalog(function(text)
      return text:gsub('"f_day"', '"F"')
    end)
    assert.truthy(refused():find("routine f is there twice"))
    db = assert(flatql.open(":memory:"))
  end)

  it("have specific names in a catalog without them", function()
    db:close()
    catalog(function(text)
      return text:gsub(', "specific": "[^"]*"', "")
    end)
    db = assert(flatql.open(dir))
    assert(db:exec("CREATE FUNCTION g () RETURNS integer RETURN 4"))
    assert.are.same(
      { "f,f_day" },
      row([[SELECT group_concat(DISTINCT specific_name) FROM information_schema.routines
        WHERE routine_name = 'f']])
    )
    assert.are.same({ 1, 2, 3 }, row("SELECT * FROM v"))
  end)

  it("are chosen again when a statement prepared before runs", function()
    local st = assert(db:prepare("SELECT f(DATE '2026-01-01'), f(1.5)"))
    local ok, e = pcall(function()
      return st:rows()()
    end)
    assert.is_false(ok)
    assert.are.equal("42883", e.sqlstate)
    assert(db:exec("CREATE FUNCTION f (n numeric) RETURNS integer RETURN 5"))
    assert.are.same({ 2, 5 }, getmetatable(st:rows()()).values)
  end)
end)
