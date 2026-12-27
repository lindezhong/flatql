-- Conditions over other tables (assertion.lua) where a script of statements cannot see them:
-- files, databases attached, another handle, cursors, prepared statements, the error's fields.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

describe("a CHECK with a subquery", function()
  local dir, db

  local function run(sql)
    assert(db:exec(sql))
  end

  local function fails(sql)
    local ok, e = db:exec(sql)
    assert.is_nil(ok)
    return e.message
  end

  before_each(function()
    dir = helpers.tmpdir()
    db = assert(flatql.open(dir))
    run([[
      CREATE TABLE p (id INTEGER PRIMARY KEY);
      CREATE TABLE c (x INTEGER CONSTRAINT known CHECK (x IN (SELECT id FROM p)));
      INSERT INTO p VALUES (1), (2);
      INSERT INTO c VALUES (1);
    ]])
  end)

  after_each(function()
    db:close()
    helpers.rmdir(dir)
  end)

  it("holds after the database is opened again, tables not read yet among them", function()
    db:close()
    db = assert(flatql.open(dir))
    assert.are.equal("CHECK constraint failed: known", fails("DELETE FROM p WHERE id = 1"))
    assert.are.equal("CHECK constraint failed: known", fails("INSERT INTO c VALUES (3)"))
    run("DELETE FROM p WHERE id = 2")
  end)

  it("says which constraint and table", function()
    local _, e = db:exec("DELETE FROM p WHERE id = 1")
    ---@cast e flatql.Error
    assert.are.equal("23514", e.sqlstate)
    assert.are.equal("known", e.constraint_name)
    assert.are.equal("c", e.table_name)
    assert.are.equal("main", e.schema_name)
  end)

  it("is checked over a file CREATE TABLE adopts", function()
    write(dir .. "/a.csv", "x\n1\n7\n")
    local sql = "CREATE TABLE a (x INTEGER CHECK (x IN (SELECT id FROM p)))"
    assert.are.equal("CHECK constraint failed: x IN (SELECT id FROM p)", fails(sql))
    run("INSERT INTO p VALUES (7)")
    run(sql)
  end)

  it("reads its own database, whatever name that has in the session", function()
    local other = assert(flatql.open(":memory:"))
    assert(other:exec("ATTACH '" .. dir .. "' AS o; CREATE TABLE p (id INTEGER)"))
    assert(other:exec("INSERT INTO o.c VALUES (2)"))
    local ok, e = other:exec("INSERT INTO o.c VALUES (3)")
    assert.is_nil(ok)
    ---@cast e flatql.Error
    assert.are.equal("CHECK constraint failed: known", e.message)
    assert.is_nil(other:exec("DELETE FROM o.p WHERE id = 1"))
    assert(other:exec("DELETE FROM p; ALTER TABLE o.p RENAME TO q; USE o"))
    assert.is_nil(other:exec("DELETE FROM q WHERE id = 1"))
    assert(other:exec("CREATE TABLE o.d (x INTEGER CHECK (x > ALL (SELECT x FROM c)))"))
    assert.is_nil(other:exec("INSERT INTO o.d VALUES (2)"))
    other:close()
  end)

  it("holds for prepared statements, run again and again", function()
    local st = assert(db:prepare("INSERT INTO c VALUES (?)"))
    for i = 1, 2 do
      assert(st:exec({ i }))
    end
    assert.is_nil(st:exec({ 3 }))
    run("INSERT INTO p VALUES (3)")
    assert(st:exec({ 3 }))
    assert.is_nil(db:exec("DELETE FROM p WHERE id = 3"))
  end)

  it("fails db:transaction's statement, not the transaction", function()
    db:transaction(function()
      run("INSERT INTO p VALUES (5); INSERT INTO c VALUES (5)")
      fails("DELETE FROM p WHERE id = 5")
      run("DELETE FROM c WHERE x = 5; DELETE FROM p WHERE id = 5")
    end)
  end)

  it("is what PRAGMA integrity_check reports", function()
    db:close()
    write(dir .. "/c.json", '[{"x": 1}, {"x": 9}]')
    db = assert(flatql.open(dir))
    local row = db:rows("PRAGMA integrity_check")()
    assert.are.equal("CHECK constraint failed in c", getmetatable(row).values[1])
  end)

  it("goes with VACUUM INTO", function()
    local copy = helpers.tmpdir()
    run("VACUUM INTO '" .. copy .. "/v'")
    local v = assert(flatql.open(copy .. "/v"))
    assert.is_nil(v:exec("DELETE FROM p WHERE id = 1"))
    v:close()
    helpers.rmdir(copy)
  end)
end)

describe("a domain's CHECK with a subquery", function()
  it("reads its own database, attached and opened again", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TABLE p (id INTEGER);
      CREATE DOMAIN pid AS INTEGER CHECK (VALUE IN (SELECT id FROM p));
      CREATE TABLE c (x pid);
      INSERT INTO p VALUES (1), (2);
      INSERT INTO c VALUES (1);
    ]]))
    db:close()
    db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TABLE p (id INTEGER); INSERT INTO p VALUES (9)"))
    assert(db:exec("ATTACH '" .. dir .. "' AS o; INSERT INTO o.c VALUES (2)"))
    for _, sql in ipairs({ "INSERT INTO o.c VALUES (9)", "DELETE FROM o.p WHERE id = 1" }) do
      local ok, e = db:exec(sql)
      assert.is_nil(ok)
      ---@cast e flatql.Error
      assert.are.equal('value for domain pid violates check constraint "pid_check"', e.message)
      assert.are.equal("23514", e.sqlstate)
      assert.are.equal("pid", e.datatype_name)
    end
    assert(db:exec("DELETE FROM p; INSERT INTO o.p VALUES (3); INSERT INTO o.c VALUES (3)"))
    db:close()
    helpers.rmdir(dir)
  end)
end)

describe("an assertion", function()
  local dir, db

  before_each(function()
    dir = helpers.tmpdir()
    db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TABLE t (n INTEGER);
      INSERT INTO t VALUES (1);
      CREATE ASSERTION Few CHECK ((SELECT count(*) FROM t) < 3) INITIALLY DEFERRED;
    ]]))
  end)

  after_each(function()
    db:close()
    helpers.rmdir(dir)
  end)

  it("holds after the database is opened again, attached and copied", function()
    assert(db:exec("VACUUM INTO '" .. dir .. "/copy'"))
    db:close()
    for _, at in ipairs({ dir, dir .. "/copy" }) do
      db = assert(flatql.open(":memory:"))
      assert(db:exec("ATTACH '" .. at .. "' AS o; CREATE TABLE t (n INTEGER)"))
      assert(db:exec("INSERT INTO t VALUES (1), (2), (3)"))
      local ok, e = db:exec("INSERT INTO o.t VALUES (2), (3)")
      assert.is_nil(ok)
      ---@cast e flatql.Error
      assert.are.equal('assertion "Few" violated', e.message)
      assert.are.equal("23514", e.sqlstate)
      assert.are.equal("Few", e.constraint_name)
      assert.are.equal("o", e.schema_name)
      assert.is_nil(e.table_name)
      assert(db:exec("DROP ASSERTION o.few; INSERT INTO o.t VALUES (2), (3)"))
      db:close()
      db = assert(flatql.open(at))
      assert(db:exec("INSERT INTO t VALUES (4)"))
      db:close()
    end
  end)

  it("deferred, fails db:transaction and undoes it", function()
    local ok, e = pcall(db.transaction, db, function()
      assert(db:exec("INSERT INTO t VALUES (2), (3)"))
      assert.is_nil(db:exec("SET CONSTRAINTS few IMMEDIATE"))
    end)
    assert.is_false(ok)
    ---@cast e flatql.Error
    assert.are.equal("Few", e.constraint_name)
    assert.are.equal(1, getmetatable(db:rows("SELECT count(*) FROM t")()).values[1])
    db:transaction(function()
      assert(db:exec("INSERT INTO t VALUES (2), (3); DELETE FROM t WHERE n = 2"))
    end)
  end)

  it("is what PRAGMA integrity_check reports", function()
    db:close()
    write(dir .. "/t.json", '[{"n": 1}, {"n": 2}, {"n": 3}]')
    db = assert(flatql.open(dir))
    local row = db:rows("PRAGMA integrity_check")()
    assert.are.equal('assertion "Few" violated', getmetatable(row).values[1])
  end)

  it("goes with its database, and refuses a catalog with it twice", function()
    assert(db:exec("CREATE DATABASE x; CREATE ASSERTION x.a CHECK (1 = 1); DROP DATABASE x"))
    assert(db:exec("CREATE DATABASE x; CREATE ASSERTION x.a CHECK (1 = 1)"))
    db:close()
    local path = dir .. "/.flatql/assertions.json"
    local f = assert(io.open(path, "rb"))
    local text = f:read("*a")
    f:close()
    write(path, (text:gsub('"x"', '"main"'):gsub('"a"', '"few"')))
    local opened, e = flatql.open(dir)
    local ok
    if opened then
      ok, e = opened:exec("SELECT * FROM t")
    end
    assert.is_nil(ok)
    assert.truthy(tostring(e):find("assertion .- is there twice"))
    write(path, text)
    db = assert(flatql.open(dir))
  end)
end)
