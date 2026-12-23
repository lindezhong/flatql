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
  it("keeps NOT ENFORCED, and writes it in a table's SQL", function()
    local sql = "CREATE TABLE c (a INTEGER CHECK (a > 0) NOT ENFORCED REFERENCES p DEFERRABLE"
      .. " NOT ENFORCED, b INTEGER, CHECK (b > 0) NOT ENFORCED, CHECK (a > b), FOREIGN KEY (b)"
      .. " REFERENCES p NOT ENFORCED)"
    local db = assert(flatql.open(":memory:"))
    assert(db:exec(sql))
    local _, def = db.dbs:find(nil, "c")
    local text = require("flatql.catalog").create_sql(def)
    assert.are.equal(4, select(2, text:gsub("NOT ENFORCED", "")))
    assert(db:exec("DROP TABLE c"))
    assert(db:exec(text))
    local _, again = db.dbs:find(nil, "c")
    assert.are.equal(text, require("flatql.catalog").create_sql(again))
    db:close()
  end)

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

  -- A child table no statement of the session has written is read for its values only until
  -- the action writes it (Dbs:materialize), its rows made anew.
  it("act on child tables not written since the database was opened", function()
    local function run(setup, stmt, queries)
      local dir = helpers.tmpdir()
      local db = assert(flatql.open(dir))
      assert(db:exec(setup))
      db:close()
      db = assert(flatql.open(dir))
      assert(db:exec(stmt))
      db:close()
      db = assert(flatql.open(dir)) -- what the files have
      local out = {}
      for i, q in ipairs(queries) do
        out[i] = all(db, q)
      end
      db:close()
      helpers.rmdir(dir)
      return table.concat(out, " / ")
    end
    for _, c in ipairs({
      { "CASCADE", "DELETE FROM p WHERE id = 1", "2,2 / 2,20" },
      { "CASCADE", "UPDATE p SET id = 5 WHERE id = 1", "2,2|5,1 / 5,10|2,20|5,11" },
      { "SET NULL", "DELETE FROM p WHERE id = 1", "2,2 / NULL,10|2,20|NULL,11" },
      { "SET DEFAULT", "UPDATE p SET id = 5 WHERE id = 1", "2,2|5,1 / 2,10|2,20|2,11" },
      { "CASCADE", "REPLACE INTO p VALUES (1, 9)", "1,9|2,2 / 2,20" },
      {
        "CASCADE",
        "DELETE FROM p WHERE EXISTS (SELECT 1 FROM c WHERE x = id AND n = 11)",
        "2,2 / 2,20",
      },
    }) do
      local setup = ([[
        CREATE TABLE p (id INTEGER PRIMARY KEY, v INT);
        CREATE TABLE c (x INT DEFAULT 2 REFERENCES p ON DELETE %s ON UPDATE %s, n INT);
        CREATE INDEX ci ON c (x);
        INSERT INTO p VALUES (1, 1), (2, 2);
        INSERT INTO c VALUES (1, 10), (2, 20), (1, 11)]]):format(c[1], c[1])
      assert.are.equal(
        c[3],
        run(setup, c[2], { "SELECT * FROM p ORDER BY id", "SELECT * FROM c" }),
        c[1] .. ": " .. c[2]
      )
    end
    -- Down two tables, triggers firing; a table whose key names itself, dropped.
    assert.are.equal(
      "12 / 120 / 100|110",
      run(
        [[
        CREATE TABLE a (id INTEGER PRIMARY KEY);
        CREATE TABLE b (id INTEGER PRIMARY KEY, a INT REFERENCES a ON DELETE CASCADE);
        CREATE TABLE c (b INT REFERENCES b ON DELETE CASCADE, n INT);
        CREATE TABLE log (n INT);
        CREATE TRIGGER t AFTER DELETE ON c BEGIN INSERT INTO log VALUES (old.n); END;
        INSERT INTO a VALUES (1), (2);
        INSERT INTO b VALUES (10, 1), (11, 1), (12, 2);
        INSERT INTO c VALUES (10, 100), (11, 110), (12, 120)]],
        "DELETE FROM a WHERE id = 1",
        { "SELECT id FROM b", "SELECT n FROM c", "SELECT n FROM log" }
      )
    )
    for _, action in ipairs({ "CASCADE", "SET NULL" }) do
      assert.are.equal(
        "0",
        run(
          ("CREATE TABLE t (id INTEGER PRIMARY KEY, up INT REFERENCES t ON DELETE %s);"):format(
            action
          ) .. "INSERT INTO t VALUES (1, NULL), (2, 1), (3, 2)",
          "DROP TABLE t",
          { "SELECT count(*) FROM flatql.tables" }
        )
      )
    end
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

  it("match in part after the database is opened again", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TABLE p (a INTEGER, b INTEGER, PRIMARY KEY (a, b));
      CREATE TABLE c (a INTEGER, b INTEGER,
        FOREIGN KEY (a, b) REFERENCES p MATCH PARTIAL ON DELETE CASCADE);
      INSERT INTO p VALUES (1, 1), (1, 2);
      INSERT INTO c VALUES (1, NULL), (NULL, 2);
    ]]))
    db:close()
    db = assert(flatql.open(dir))
    local sql = require("flatql.catalog").create_sql(select(2, db.dbs:find("main", "c")))
    assert.is_truthy(sql:find("MATCH PARTIAL", 1, true))
    assert(db:exec("DELETE FROM p WHERE b = 2"))
    assert.are.equal("1", all(db, "SELECT a FROM c"))
    assert.is_nil((db:exec("INSERT INTO c VALUES (2, NULL)")))
    db:close()
    helpers.rmdir(dir)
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
