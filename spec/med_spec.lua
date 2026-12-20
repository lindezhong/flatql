-- SQL/MED's wrappers, servers and user mappings (med.lua) beyond spec/sql/foreign.test:
-- their notices and warnings, their rows kept in .flatql/ and read again, and wrapper
-- modules (the kind fdw) an extension provides.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local EXT = "spec/fixtures/extensions"

local function messages(db)
  local out = {}
  for i, ev in ipairs(db:events()) do
    out[i] = ev.kind .. ": " .. ev.message
  end
  return out
end

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

local function fails(db, sql)
  local ok, err = db:exec(sql)
  assert(not ok, "no error: " .. sql)
  ---@cast err flatql.Error
  return err.message
end

local function all(db, sql, params)
  local out = {}
  for row in db:rows(sql, params) do
    local cells = {}
    for i = 1, #row do
      cells[i] = tostring(row[i])
    end
    out[#out + 1] = table.concat(cells, "|")
  end
  return out
end

describe("SQL/MED", function()
  local dir
  before_each(function()
    dir = helpers.tmpdir()
  end)
  after_each(function()
    helpers.rmdir(dir)
  end)

  local function open()
    return assert(flatql.open(dir, { extension_path = { EXT } }))
  end

  it("gives PostgreSQL's notices and warnings", function()
    local db = open()
    assert(db:exec([[
      CREATE FOREIGN DATA WRAPPER w;
      CREATE SERVER s FOREIGN DATA WRAPPER w;
      CREATE SERVER IF NOT EXISTS s FOREIGN DATA WRAPPER w;
      CREATE USER MAPPING FOR PUBLIC SERVER s;
      CREATE USER MAPPING IF NOT EXISTS FOR PUBLIC SERVER s;
      DROP USER MAPPING IF EXISTS FOR USER SERVER s;
      DROP USER MAPPING IF EXISTS FOR USER SERVER nosuch;
      DROP SERVER IF EXISTS nosuch;
      ALTER FOREIGN DATA WRAPPER w VALIDATOR flatql_fdw_validator;
      ALTER FOREIGN DATA WRAPPER w NO VALIDATOR;
      ALTER FOREIGN DATA WRAPPER w NO HANDLER;
      DROP FOREIGN DATA WRAPPER IF EXISTS nosuch;
    ]]))
    assert.are.same({
      'notice: server "s" already exists, skipping',
      'notice: user mapping for "public" already exists for server "s", skipping',
      'notice: user mapping for "current_user" does not exist for server "s", skipping',
      'notice: server "nosuch" does not exist, skipping',
      'notice: server "nosuch" does not exist, skipping',
      "warning: changing the foreign-data wrapper validator can cause the options for "
        .. "dependent objects to become invalid",
      "warning: changing the foreign-data wrapper handler can change behavior of existing "
        .. "foreign tables",
      'notice: foreign-data wrapper "nosuch" does not exist, skipping',
    }, messages(db))
    assert(db:exec("CREATE SERVER t FOREIGN DATA WRAPPER w; DROP FOREIGN DATA WRAPPER w CASCADE"))
    assert.are.same({ "notice: drop cascades to 3 other objects" }, messages(db))
    assert(db:exec([[
      CREATE FOREIGN DATA WRAPPER w;
      CREATE SERVER s FOREIGN DATA WRAPPER w;
      DROP FOREIGN DATA WRAPPER w CASCADE;
    ]]))
    assert.are.same({ "notice: drop cascades to server s" }, messages(db))
    db:close()
  end)

  it("keeps them in .flatql/, in order, read again when opened", function()
    local db = open()
    assert(db:exec([[
      CREATE FOREIGN DATA WRAPPER flatql_fdw VALIDATOR flatql_fdw_validator;
      CREATE SERVER other FOREIGN DATA WRAPPER flatql_fdw OPTIONS (updatable 'no', path 'b');
      CREATE USER MAPPING FOR PUBLIC SERVER other;
    ]]))
    db:close()
    assert.are.equal(
      "[\n"
        .. '  {"srvname": "other", "srvfdw": "flatql_fdw", "srvtype": null, "srvversion": null, '
        .. '"srvoptions": "{\\"updatable\\": \\"no\\", \\"path\\": \\"b\\"}"}\n]\n',
      read(dir .. "/.flatql/foreign_servers.json")
    )
    db = open()
    assert.are.same(
      { 'other|flatql_fdw|{"updatable": "no", "path": "b"}' },
      all(db, "SELECT srvname, srvfdw, srvoptions FROM flatql.foreign_servers")
    )
    assert.are.equal(
      'invalid option "pth"; perhaps you meant the option "path"',
      fails(db, "ALTER SERVER other OPTIONS (ADD pth 'y')")
    )
    assert(db:exec("DROP SERVER other CASCADE; DROP FOREIGN DATA WRAPPER flatql_fdw"))
    db:close()
  end)

  it("checks hand-edited rows when the database is opened", function()
    local db = open()
    assert(db:exec("CREATE FOREIGN DATA WRAPPER w; CREATE SERVER s FOREIGN DATA WRAPPER w"))
    db:close()
    local function corrupt(file, text)
      local f = assert(io.open(dir .. "/.flatql/" .. file, "wb"))
      f:write(text)
      f:close()
      local d, err = flatql.open(dir)
      assert(not d, "opened")
      ---@cast err flatql.Error
      assert.are.equal("CORRUPT", err.code)
      return err.message
    end
    assert.are.equal(
      "the user of a user mapping is public or current_user",
      corrupt("user_mappings.json", '[{"umuser": "bob", "srvname": "s"}]')
    )
    assert.are.equal(
      "a user mapping needs a server foreign_servers.json records",
      corrupt("user_mappings.json", '[{"umuser": "public", "srvname": "t"}]')
    )
    assert.are.equal(
      "the options of a user mapping are not a JSON object of strings",
      corrupt("user_mappings.json", '[{"umuser": "public", "srvname": "s", "umoptions": "[1]"}]')
    )
    assert.are.equal(
      "server s needs a wrapper foreign_data_wrappers.json records",
      corrupt("foreign_data_wrappers.json", "[]")
    )
  end)

  it("refuses them in a readonly database", function()
    local db = open()
    db:close()
    db = assert(flatql.open(dir, { readonly = true }))
    assert.are.equal(
      "attempt to write a readonly database",
      fails(db, "CREATE FOREIGN DATA WRAPPER w")
    )
    db:close()
  end)

  it("reads a file through file_fdw, a name relative to the database's directory", function()
    local function write(path, text)
      local f = assert(io.open(path, "wb"))
      f:write(text)
      f:close()
    end
    -- Not a table of the database: its extension is no format's.
    write(dir .. "/readings.log", "at,value\n1,2.5\n2,3\n")
    helpers.mkdir(dir .. "/../ffw-" .. dir:match("([^/]+)$"))
    local outside = dir .. "/../ffw-" .. dir:match("([^/]+)$")
    write(outside .. "/more.csv", "at,value\n3,4\n")
    finally(function()
      helpers.rmdir(outside)
    end)
    local db = open()
    assert(db:exec([[
      CREATE FOREIGN DATA WRAPPER file_fdw HANDLER file_fdw_handler VALIDATOR file_fdw_validator;
      CREATE SERVER files FOREIGN DATA WRAPPER file_fdw;
      CREATE FOREIGN TABLE r (at INTEGER, value REAL) SERVER files
        OPTIONS (filename 'readings.log', format 'csv');
    ]]))
    assert(
      db:exec(
        "CREATE FOREIGN TABLE m (at INTEGER, value REAL) SERVER files OPTIONS (filename '"
          .. "../ffw-"
          .. dir:match("([^/]+)$")
          .. "/more.csv')"
      )
    )
    assert.are.same(
      { "m", "r" },
      all(db, "SELECT name FROM flatql.table_list WHERE schema = 'main' ORDER BY 1")
    )
    assert.are.same(
      { "1|2.5", "2|3.0", "3|4.0" },
      all(db, "SELECT at, CAST(value AS TEXT) FROM r UNION ALL SELECT at, value || '' FROM m")
    )
    -- A subdirectory database's: its own directory's; temp's: main's.
    helpers.mkdir(dir .. "/sub")
    write(dir .. "/sub/readings.log", "at,value\n7,0.5\n")
    assert(db:exec([[
      CREATE DATABASE sub;
      CREATE FOREIGN TABLE sub.r (at INTEGER) SERVER files
        OPTIONS (filename 'readings.log', format 'csv');
      CREATE FOREIGN TABLE temp.t (at INTEGER) SERVER files
        OPTIONS (filename 'readings.log', format 'csv');
    ]]))
    assert.are.same({ "7" }, all(db, "SELECT at FROM sub.r"))
    assert.are.same({ "1", "2" }, all(db, "SELECT at FROM temp.t"))
    -- Read at each statement: the file as it is now.
    write(dir .. "/readings.log", "at,value\n9,1\n")
    assert.are.same({ "9|1.0" }, all(db, "SELECT at, CAST(value AS TEXT) FROM r"))
    db:close()
    db = open()
    assert.are.same({ "1" }, all(db, "SELECT count(*) FROM r"))
    db:close()
  end)

  it("reaches another database through flatql_fdw, committed with this one", function()
    local remote = helpers.tmpdir()
    finally(function()
      helpers.rmdir(remote)
    end)
    do
      local r = assert(flatql.open(remote))
      assert(r:exec([[
        CREATE TABLE stock (sku TEXT PRIMARY KEY, qty INTEGER NOT NULL CHECK (qty >= 0));
        INSERT INTO stock VALUES ('a', 5), ('b', 0);
      ]]))
      r:close()
    end
    local db = open()
    assert(
      db:exec(
        "CREATE FOREIGN DATA WRAPPER flatql_fdw HANDLER flatql_fdw_handler"
          .. " VALIDATOR flatql_fdw_validator;"
          .. "CREATE SERVER wh FOREIGN DATA WRAPPER flatql_fdw OPTIONS (path '"
          .. remote
          .. "');"
          .. "CREATE FOREIGN TABLE stock (sku TEXT, qty INTEGER) SERVER wh;"
          .. "CREATE TABLE orders (sku TEXT, n INTEGER);"
      )
    )
    -- One transaction over both: the order and the stock it takes.
    assert(db:exec([[
      BEGIN;
      INSERT INTO orders VALUES ('a', 2);
      UPDATE stock SET qty = qty - 2 WHERE sku = 'a';
      COMMIT;
    ]]))
    assert.are.same({ "a|3", "b|0" }, all(db, "SELECT * FROM stock ORDER BY sku"))
    -- The remote CHECK refuses; the order goes with it.
    assert.are.equal(
      "CHECK constraint failed: qty >= 0",
      fails(
        db,
        "BEGIN; INSERT INTO orders VALUES ('b', 1); UPDATE stock SET qty = qty - 1 WHERE sku = 'b'"
      )
    )
    assert(db:exec("ROLLBACK"))
    assert.are.same({ "a|2" }, all(db, "SELECT * FROM orders"))
    -- Not a database of the session's lists, nor one to attach again.
    assert.are.same(
      { "main", "temp", "flatql" },
      all(db, "SELECT name FROM flatql.database_list ORDER BY seq")
    )
    assert.matches(
      "is already open in this session: a foreign server's",
      fails(db, "ATTACH '" .. remote .. "' AS r")
    )
    db:close()
    local r = assert(flatql.open(remote))
    assert.are.same({ "a|3", "b|0" }, all(r, "SELECT * FROM stock ORDER BY sku"))
    r:close()
    -- Again, from a handle in memory; and through a database ATTACHed already: that one.
    local m = assert(flatql.open(":memory:"))
    assert(
      m:exec(
        "CREATE FOREIGN DATA WRAPPER f HANDLER flatql_fdw_handler;"
          .. "CREATE SERVER wh FOREIGN DATA WRAPPER f OPTIONS (path '"
          .. remote
          .. "');"
          .. "CREATE FOREIGN TABLE stock (sku TEXT, qty INTEGER) SERVER wh;"
          .. "ATTACH '"
          .. dir
          .. "' AS d;"
          .. "CREATE SERVER here FOREIGN DATA WRAPPER f OPTIONS (path '"
          .. dir
          .. "');"
          .. "CREATE FOREIGN TABLE o (sku TEXT, n INTEGER) SERVER here"
          .. " OPTIONS (table_name 'orders');"
      )
    )
    assert.are.same({ "3" }, all(m, "SELECT sum(qty) FROM stock"))
    assert(m:exec("UPDATE o SET n = 7"))
    assert.are.same({ "a|7" }, all(m, "SELECT * FROM d.orders"))
    -- A server without a path in an attached database: that database, whose name for
    -- itself is main.
    assert(
      m:exec(
        "USE d; CREATE FOREIGN DATA WRAPPER f HANDLER flatql_fdw_handler;"
          .. "CREATE SERVER own FOREIGN DATA WRAPPER f;"
          .. "CREATE FOREIGN TABLE o2 (sku TEXT, n INTEGER) SERVER own"
          .. " OPTIONS (table_name 'orders'); USE main"
      )
    )
    assert(m:exec("DELETE FROM d.o2"))
    assert.are.same({}, all(m, "SELECT * FROM d.orders"))
    m:close()
  end)

  describe("foreign tables", function()
    local db
    local function log()
      local l = _G.FDWKIT and _G.FDWKIT.log or {}
      if _G.FDWKIT then
        _G.FDWKIT.log = {}
      end
      return l
    end
    before_each(function()
      _G.FDWKIT = nil
      db = open()
      assert(db:exec([[
        CREATE EXTENSION fdwkit;
        CREATE FOREIGN DATA WRAPPER mem HANDLER memory_fdw_handler;
        CREATE SERVER m FOREIGN DATA WRAPPER mem;
        CREATE FOREIGN TABLE t (id INTEGER NOT NULL, v TEXT DEFAULT 'd', w AS (id * 10))
          SERVER m OPTIONS (stamp 'v');
        CREATE TABLE local (a);
      ]]))
      log()
    end)
    after_each(function()
      db:close()
      _G.FDWKIT = nil
    end)

    it("reads and writes through the wrapper, each statement scanning again", function()
      assert.are.same(
        { "1|remote|10", "2|remote|20" },
        all(db, "INSERT INTO t (id) VALUES (1), (2) RETURNING *")
      )
      -- What the wrapper gave back is the row (stamp), generated columns computed here;
      -- NOT NULL is the source's to keep (not checked).
      assert(db:exec("INSERT INTO t VALUES (NULL, 'x')"))
      assert.are.same({ "2|u|20" }, all(db, "UPDATE t SET v = 'u' WHERE id = 2 RETURNING *"))
      assert(db:exec("DELETE FROM t WHERE id = 1"))
      assert.are.same({ "2|u|20", "NULL|remote|NULL" }, all(db, "SELECT * FROM t"))
      _G.FDWKIT.tables["m.t"][1].v = "changed there"
      assert.are.same({ "changed there" }, all(db, "SELECT v FROM t WHERE id = 2"))
    end)

    it("gives WHERE's comparisons with values to the scan, and checks them again", function()
      assert(db:exec("INSERT INTO t (id) VALUES (1), (2), (3)"))
      log()
      assert.are.same(
        { "2" },
        all(db, "SELECT id FROM t WHERE id >= ? AND 3 > id AND v = 'remote' AND id = id", { 2 })
      )
      assert.are.same({
        "begin m",
        "scan t [id>=2 AND id<3 AND v='remote']",
        "pre_commit m",
        "commit m",
      }, log())
      -- With the comparison's affinity; not of another collation than BINARY.
      assert(db:exec([[
        CREATE FOREIGN TABLE n (i INTEGER, s TEXT, c TEXT COLLATE NOCASE) SERVER m;
      ]]))
      all(db, "SELECT * FROM n WHERE i = '15' AND s = 15 AND c = 'A' AND s = 'b' COLLATE NOCASE")
      all(db, "SELECT * FROM n WHERE i > 1.5 AND c = 'x' COLLATE BINARY")
      assert.are.same({
        "begin m",
        "scan n [i=15 AND s='15']",
        "pre_commit m",
        "commit m",
        "begin m",
        "scan n [i>1.5 AND c='x']",
        "pre_commit m",
        "commit m",
      }, log())
      -- Not one of an outer join's table, nor one that reads another table.
      all(db, "SELECT * FROM local LEFT JOIN t ON 1 WHERE t.id = 1")
      all(db, "SELECT * FROM local, t WHERE t.id = local.a")
      assert.are.same({
        "begin m",
        "scan t []",
        "pre_commit m",
        "commit m",
        "begin m",
        "scan t []",
        "pre_commit m",
        "commit m",
      }, log())
    end)

    it("writes from a trigger, reading the rows unless an outer statement writes them", function()
      assert(db:exec([[
        INSERT INTO t (id) VALUES (1), (2), (3);
        CREATE TRIGGER tl AFTER INSERT ON local BEGIN
          UPDATE t SET v = 'z' WHERE id = NEW.a;
        END;
        CREATE TRIGGER tu AFTER UPDATE ON t WHEN NEW.id = 1 BEGIN
          UPDATE t SET v = v || '!' WHERE id = 2;
          DELETE FROM t WHERE id = 3;
        END;
      ]]))
      -- Changed there since: a trigger's statement on a table no outer one writes reads it.
      _G.FDWKIT.tables["m.t"][2].v = "there"
      log()
      assert(db:exec("INSERT INTO local VALUES (2)"))
      assert.are.same({ "begin m", "scan t []", "update t 2", "pre_commit m", "commit m" }, log())
      assert.are.same({ "1|remote", "2|z", "3|remote" }, all(db, "SELECT id, v FROM t"))
      -- On the table the outer statement writes, the rows it read: as a table's (SQLite's).
      log()
      assert(db:exec("UPDATE t SET v = v || '+'"))
      assert.are.same({
        "begin m",
        "scan t []",
        "update t 1",
        "update t 2",
        "delete t",
        "update t 2",
        "pre_commit m",
        "commit m",
      }, log())
      assert.are.same({ "1|remote+", "2|z!+" }, all(db, "SELECT id, v FROM t"))
    end)

    it("puts the wrapper in the transaction: commit, abort, savepoints", function()
      assert(db:exec([[
        BEGIN;
        INSERT INTO t (id) VALUES (1);
        SAVEPOINT s;
        INSERT INTO t (id) VALUES (2);
        ROLLBACK TO s;
        RELEASE s;
        COMMIT;
      ]]))
      assert.are.same({
        "begin m",
        "insert t 1",
        "savepoint m s",
        "insert t 2",
        "rollback_to m s",
        "release m s",
        "pre_commit m",
        "commit m",
      }, log())
      -- Joining within savepoints: those open first (postgres_fdw's); names in lower case.
      -- (The fixture keeps row 3: it undoes nothing at rollback_to.)
      assert(db:exec([[
        BEGIN;
        SAVEPOINT A;
        SAVEPOINT b;
        INSERT INTO t (id) VALUES (3);
        ROLLBACK TO a;
        COMMIT;
      ]]))
      assert.are.same({
        "begin m",
        "savepoint m a",
        "savepoint m b",
        "insert t 3",
        "rollback_to m a",
        "pre_commit m",
        "commit m",
      }, log())
      assert(db:exec("BEGIN; DELETE FROM t; ROLLBACK"))
      assert.are.same(
        { "begin m", "scan t []", "delete t", "delete t", "delete t", "abort m" },
        log()
      )
      -- A statement that fails after writing through it: the wrapper's transaction is
      -- aborted (its writes are its own); flatql's goes on.
      assert(db:exec("BEGIN; INSERT INTO local VALUES (1)"))
      assert.is_nil(db:exec("INSERT INTO t (id) VALUES (5), ('x')"))
      assert(db:exec("INSERT INTO t (id) VALUES (6)"))
      assert(db:exec("COMMIT"))
      assert.are.same(
        { "begin m", "insert t 5", "abort m", "begin m", "insert t 6", "pre_commit m", "commit m" },
        log()
      )
      assert.are.same({ "1" }, all(db, "SELECT a FROM local"))
    end)

    it("fails the commit when pre_commit fails, flatql's changes undone with it", function()
      assert(db:exec([[
        CREATE SERVER bad FOREIGN DATA WRAPPER mem OPTIONS (fail_commit 'true');
        CREATE FOREIGN TABLE b (id INTEGER) SERVER bad;
      ]]))
      log()
      assert.are.equal(
        "mem: the remote refused to commit",
        fails(db, "BEGIN; INSERT INTO local VALUES (1); INSERT INTO b VALUES (1); COMMIT")
      )
      assert.are.same({ "begin bad", "insert b 1", "pre_commit bad", "abort bad" }, log())
      assert.are.same({ "0" }, all(db, "SELECT count(*) FROM local"))
      assert.are.same({}, all(db, "SELECT * FROM t"))
    end)

    it("refuses what PostgreSQL refuses", function()
      assert(db:exec([[
        CREATE FOREIGN DATA WRAPPER ro HANDLER readonly_fdw_handler;
        CREATE SERVER r FOREIGN DATA WRAPPER ro;
        CREATE FOREIGN TABLE n (x INTEGER) SERVER r;
        CREATE FOREIGN DATA WRAPPER none;
        CREATE SERVER s0 FOREIGN DATA WRAPPER none;
        CREATE FOREIGN TABLE z (a) SERVER s0;
      ]]))
      assert.are.same({ "6" }, all(db, "SELECT sum(x) FROM n"))
      assert.are.equal(
        'cannot insert into foreign table "n"',
        fails(db, "INSERT INTO n VALUES (1)")
      )
      assert.are.equal('cannot update foreign table "n"', fails(db, "UPDATE n SET x = 1"))
      assert.are.equal('cannot delete from foreign table "n"', fails(db, "DELETE FROM n"))
      assert.are.equal('foreign-data wrapper "none" has no handler', fails(db, "SELECT * FROM z"))
      assert.are.equal(
        '"n" is not a table; use DROP FOREIGN TABLE to remove a foreign table',
        fails(db, "DROP TABLE n")
      )
      assert.are.equal(
        'cannot create index on relation "n"; this operation is not supported for foreign tables',
        fails(db, "CREATE INDEX i ON n (x)")
      )
      assert.are.equal(
        '"local" is not a foreign table; use DROP TABLE to remove a table',
        fails(db, "DROP FOREIGN TABLE local")
      )
      assert.are.equal(
        '"local" is not a foreign table',
        fails(db, "ALTER FOREIGN TABLE local RENAME TO l")
      )
      assert.are.equal(
        '"local" is not a foreign table',
        fails(db, "ALTER TABLE local OPTIONS (a 'b')")
      )
      assert.are.equal(
        'server "nosuch" does not exist',
        fails(db, "CREATE FOREIGN TABLE q (a) SERVER nosuch")
      )
      assert.are.equal(
        "cannot store TEXT value in INTEGER column t.id",
        fails(db, "INSERT INTO t VALUES ('x', 1)")
      )
      assert.are.equal('foreign table "q" does not exist', fails(db, "DROP FOREIGN TABLE q"))
      assert(db:exec("DROP FOREIGN TABLE IF EXISTS q; ALTER FOREIGN TABLE IF EXISTS q RENAME TO r"))
      assert.are.same({
        'notice: foreign table "q" does not exist, skipping',
        'notice: relation "q" does not exist, skipping',
      }, messages(db))
    end)

    it("is altered, described and dropped as a table of its server", function()
      -- Its constraints are not checked on the rows: none are kept between statements.
      assert(db:exec("INSERT INTO t VALUES (-1, NULL)"))
      assert(db:exec("ALTER FOREIGN TABLE t ADD CONSTRAINT c CHECK (id > 0)"))
      assert(db:exec("ALTER FOREIGN TABLE t DROP CONSTRAINT c"))
      assert(db:exec([[
        ALTER FOREIGN TABLE t OPTIONS (ADD name 'other', DROP stamp);
        ALTER FOREIGN TABLE t ADD COLUMN x TEXT OPTIONS (note 'n');
        ALTER FOREIGN TABLE t ALTER COLUMN id OPTIONS (ADD "Key" 'yes');
        ALTER FOREIGN TABLE t RENAME COLUMN v TO val;
        ALTER FOREIGN TABLE t RENAME TO u;
      ]]))
      assert.are.same({ "foreign" }, all(db, "SELECT type FROM flatql.table_list WHERE name = 'u'"))
      assert.are.same(
        { "1|0|0|SCAN u FOREIGN TABLE (Memory Table: other)" },
        all(db, "EXPLAIN QUERY PLAN SELECT * FROM u WHERE id = 1")
      )
      db:close()
      db = open() -- as .flatql/ keeps it
      local _, def = db.dbs:find(nil, "u")
      assert.are.equal(
        "CREATE FOREIGN TABLE u (id INTEGER OPTIONS (\"Key\" 'yes') NOT NULL, val TEXT DEFAULT 'd', "
          .. "w AS (id * 10), x TEXT OPTIONS (note 'n')) SERVER m OPTIONS (name 'other')",
        require("flatql.catalog").create_sql(def)
      )
      assert(
        db:exec("CREATE TRIGGER tr AFTER INSERT ON u BEGIN INSERT INTO local VALUES (NEW.id); END")
      )
      assert(db:exec("INSERT INTO u (id) VALUES (7)"))
      assert.are.same({ "7" }, all(db, "SELECT a FROM local"))
      assert(db:exec("DROP SERVER m CASCADE"))
      assert.are.same({ "notice: drop cascades to foreign table u" }, messages(db))
      assert.are.same(
        {},
        all(db, "SELECT name FROM flatql.tables WHERE schema = 'main' AND type <> 'table'")
      )
    end)
  end)

  it("takes an extension's wrapper modules", function()
    local db = open()
    assert.are.equal(
      "function kv_validator() does not exist",
      fails(db, "CREATE FOREIGN DATA WRAPPER kv VALIDATOR kv_validator")
    )
    assert(db:exec([[
      CREATE EXTENSION fdwkit;
      CREATE FOREIGN DATA WRAPPER kv VALIDATOR kv_validator;
      CREATE SERVER s FOREIGN DATA WRAPPER kv OPTIONS (dir 'x');
    ]]))
    assert.are.equal(
      'invalid option "dirs"; perhaps you meant the option "dir"',
      fails(db, "CREATE SERVER t FOREIGN DATA WRAPPER kv OPTIONS (dirs 'x')")
    )
    assert.are.equal(
      'invalid option "a"; there are no valid options in this context',
      fails(db, "CREATE USER MAPPING FOR PUBLIC SERVER s OPTIONS (a 'b')")
    )
    assert.are.equal(
      "extension fdwkit: fdw broken has neither scan (a handler) nor validate (a validator)",
      fails(db, "CREATE FOREIGN DATA WRAPPER b VALIDATOR broken")
    )
    db:close()
  end)
end)
