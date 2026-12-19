-- Foreign keys kept in a database's files, whether a session checks them (the open option,
-- flatql.settings, PRAGMA foreign_keys) and deferred keys at a db:transaction()'s end
-- (spec/sql/fkey.test has their SQL, beside SQLite's).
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

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

describe("foreign keys", function()
  it("are kept in flatql.constraints and checked after the database is opened again", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TABLE p (id INTEGER PRIMARY KEY);
      CREATE TABLE c (x INTEGER REFERENCES p ON DELETE CASCADE,
        y INTEGER, CONSTRAINT fy FOREIGN KEY (y) REFERENCES p DEFERRABLE INITIALLY DEFERRED);
      INSERT INTO p VALUES (1), (2);
      INSERT INTO c VALUES (1, 2);
    ]]))
    db:close()
    db = assert(flatql.open(dir))
    assert.are.equal(
      "f,x,p,cascade,0|f,y,p,NULL,1",
      all(
        db,
        "SELECT type, json_extract(columns, '$[0]'), ref_table, on_delete, deferred IS 1"
          .. " FROM flatql.constraints WHERE tbl_name = 'c'"
      )
    )
    local ok, err = db:exec("INSERT INTO c VALUES (3, NULL)")
    assert.is_nil(ok)
    assert.matches("FOREIGN KEY constraint failed", tostring(err), 1, true)
    assert(db:exec("DELETE FROM p WHERE id = 1"))
    assert.are.equal("0", all(db, "SELECT count(*) FROM c"))
    db:close()
    helpers.rmdir(dir)
  end)

  it("are checked by default, unless the open option or the setting says not", function()
    local db = assert(flatql.open(":memory:", { foreign_keys = false }))
    assert.are.equal("0", all(db, "PRAGMA foreign_keys"))
    assert(db:exec("CREATE TABLE c (x REFERENCES p); INSERT INTO c VALUES (1)"))
    db:close()
    local bad, err = flatql.open(":memory:", { foreign_keys = "maybe" })
    assert.is_nil(bad)
    assert.are.equal("MISUSE", assert(err).code)

    local dir = helpers.tmpdir()
    db = assert(flatql.open(dir))
    assert(db:exec("CREATE TABLE p (id INTEGER PRIMARY KEY); CREATE TABLE c (x REFERENCES p)"))
    assert.are.equal("1", all(db, "PRAGMA foreign_keys"))
    db:close()
    write(dir .. "/.flatql/settings.json", '[{"name": "foreign_keys", "setting": "off"}]\n')
    db = assert(flatql.open(dir))
    assert.are.equal("0", all(db, "PRAGMA foreign_keys"))
    assert(db:exec("INSERT INTO c VALUES (5)"))
    assert.are.equal("c,1,p,0", all(db, "PRAGMA foreign_key_check"))
    db:close()
    -- The open option over the setting, PRAGMA over both.
    db = assert(flatql.open(dir, { foreign_keys = true }))
    assert.are.equal("1", all(db, "PRAGMA foreign_keys"))
    assert(db:exec("PRAGMA foreign_keys = off"))
    assert(db:exec("INSERT INTO c VALUES (6)"))
    db:close()
    write(dir .. "/.flatql/settings.json", '[{"name": "foreign_keys", "setting": "sometimes"}]\n')
    bad, err = flatql.open(dir)
    assert.is_nil(bad)
    assert.are.equal("CORRUPT", assert(err).code)
    helpers.rmdir(dir)
  end)

  it("deferred fail a db:transaction() at its end, which undoes it", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec([[
      CREATE TABLE p (id INTEGER PRIMARY KEY);
      CREATE TABLE c (x REFERENCES p DEFERRABLE INITIALLY DEFERRED);
    ]]))
    local ok, err = pcall(db.transaction, db, function()
      assert(db:exec("INSERT INTO c VALUES (1)"))
    end)
    assert.is_false(ok)
    assert.matches("FOREIGN KEY constraint failed", tostring(err), 1, true)
    assert.are.equal("0", all(db, "SELECT count(*) FROM c"))
    db:transaction(function()
      assert(db:exec("INSERT INTO c VALUES (1)"))
      assert(db:exec("INSERT INTO p VALUES (1)"))
    end)
    assert.are.equal("1", all(db, "SELECT count(*) FROM c"))
    -- The next transaction starts with none counted.
    db:transaction(function()
      assert(db:exec("INSERT INTO p VALUES (2)"))
    end)
    db:close()
  end)

  it("cascade down a long chain of a table referencing itself", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec([[
      CREATE TABLE n (id INTEGER PRIMARY KEY, up INTEGER REFERENCES n ON DELETE CASCADE);
      INSERT INTO n VALUES (1, NULL);
      WITH RECURSIVE k(i) AS (SELECT 2 UNION ALL SELECT i + 1 FROM k WHERE i < 900)
      INSERT INTO n SELECT i, i - 1 FROM k;
    ]]))
    assert(db:exec("DELETE FROM n WHERE id = 1"))
    assert.are.equal("0", all(db, "SELECT count(*) FROM n"))
    db:close()
  end)
end)
