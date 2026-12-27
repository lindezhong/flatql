-- The Lua API (design 6, 13.7): open, exec, rows, typeof, transaction, use, close.
local flatql = require("flatql")

local function all(db, sql, params)
  local out = {}
  for row in db:rows(sql, params) do
    out[#out + 1] = row
  end
  return out
end

describe("the Lua API", function()
  local db
  before_each(function()
    db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, x ANY)"))
  end)

  it("refuses what it cannot open", function()
    local d, err = flatql.open("/nowhere/notes.json", { readonly = true })
    assert.is_nil(d)
    assert.are.equal("CANTOPEN", assert(err).code)
    d, err = flatql.open("/nowhere/notes.txt")
    assert.is_nil(d)
    assert.are.equal("CANTOPEN", assert(err).code)
  end)

  it("returns nil and an error from exec, and keeps nothing of the failed statement", function()
    assert.is_true(db:exec("INSERT INTO t (name) VALUES ('a')"))
    local ok, err = db:exec("INSERT INTO t (id, name) VALUES (5, 'b'), (1, 'dup')")
    assert.is_nil(ok)
    assert.are.equal("CONSTRAINT", err.code)
    assert.are.equal("UNIQUE constraint failed: t.id", err.message)
    assert.are.equal(1, #all(db, "SELECT * FROM t"))
    ok, err = db:exec("SELEC 1")
    assert.is_nil(ok)
    assert.are.equal("SYNTAX", err.code)
  end)

  it("gives rows by name and number, with Lua values", function()
    assert(db:exec("INSERT INTO t VALUES (1, 'a', 1e0), (2, 'b', x'00'), (3, NULL, TRUE)"))
    local rows = all(db, "SELECT id, name AS n, x, id FROM t ORDER BY id")
    assert.are.equal(3, #rows)
    assert.are.equal("a", rows[1].n)
    assert.are.equal("a", rows[1][2])
    assert.are.equal(1, rows[1].x)
    assert.are.equal("real", flatql.typeof(rows[1], "x"))
    assert.are.equal("integer", flatql.typeof(rows[1], 1))
    assert.are.equal("\0", rows[2].x)
    assert.are.equal("blob", flatql.typeof(rows[2], "x"))
    assert.are.equal(flatql.NULL, rows[3].n)
    assert.are.equal(true, rows[3].x)
    assert.are.equal(4, #rows[1])
  end)

  it("gives a decimal as its text, and takes flatql.decimal", function()
    assert(db:exec("CREATE TABLE d (n DECIMAL(20, 2), m NUMERIC)"))
    assert(db:exec("INSERT INTO d VALUES (?, ?)", { flatql.decimal("1.5"), flatql.decimal(0.1) }))
    assert(db:exec("INSERT INTO d VALUES (0.25, ?)", { flatql.decimal("9007199254740993") }))
    local rows = all(db, "SELECT n, m FROM d WHERE n = ?", { flatql.decimal("1.500") })
    assert.are.same({ "1.50", "0.1" }, { rows[1].n, rows[1].m })
    assert.are.equal("decimal", flatql.typeof(rows[1], "n"))
    assert.are.equal("9007199254740993", all(db, "SELECT max(m) AS m FROM d")[1].m)
    for _, bad in ipairs({ "x", "", 1 / 0, true }) do
      local ok, err = pcall(flatql.decimal, bad)
      assert.is_false(ok)
      assert.are.equal("MISUSE", (err --[[@as table]]).code)
    end
  end)

  it("binds parameters by number and by name (design 13.7)", function()
    assert(db:exec("INSERT INTO t VALUES (?, :name, @x)", { 7, name = "n", x = flatql.real(2) }))
    assert(db:exec("INSERT INTO t VALUES (?1, ?2, $x)", { 8, "m", x = flatql.blob("b") }))
    assert(db:exec("INSERT INTO t (id) VALUES (?)", { 9 }))
    local rows = all(db, "SELECT name, typeof(x) AS tx FROM t WHERE id >= ? ORDER BY id", { 7 })
    assert.are.same({ "n", "m", flatql.NULL }, { rows[1].name, rows[2].name, rows[3].name })
    assert.are.same({ "real", "blob", "null" }, { rows[1].tx, rows[2].tx, rows[3].tx })
    local ok, err = db:exec("SELECT ?", { "\255" })
    assert.is_nil(ok)
    assert.are.equal("MISUSE", err.code)
  end)

  it("takes one statement in rows()", function()
    local ok, err = pcall(db.rows, db, "SELECT 1; SELECT 2")
    assert.is_false(ok)
    assert.are.equal("MISUSE", err.code)
    assert.are.equal(0, #all(db, "INSERT INTO t (name) VALUES ('x')"))
  end)

  it("undoes a transaction that raises, keeps one that returns", function()
    local ok = pcall(db.transaction, db, function()
      assert(db:exec("INSERT INTO t (name) VALUES ('a')"))
      assert(db:exec("CREATE TABLE u (a)"))
      assert(db:exec("DROP TABLE t"))
      error("stop")
    end)
    assert.is_false(ok)
    assert.are.equal(1, #all(db, "SELECT count(*) FROM t"))
    assert.are.equal(0, all(db, "SELECT count(*) AS n FROM t")[1].n)
    assert.is_nil(db:exec("SELECT * FROM u"))
    local a, b = db:transaction(function()
      assert(db:exec("INSERT INTO t (name) VALUES ('kept')"))
      pcall(db.transaction, db, function() -- a savepoint
        assert(db:exec("INSERT INTO t (name) VALUES ('undone')"))
        error("inner")
      end)
      return 1, 2
    end)
    assert.are.same({ 1, 2 }, { a, b })
    local rows = all(db, "SELECT name FROM t")
    assert.are.equal(1, #rows)
    assert.are.equal("kept", rows[1].name)
  end)

  it("runs BEGIN, SAVEPOINT and db:transaction() together", function()
    assert(db:exec("BEGIN"))
    assert(db:exec("INSERT INTO t (name) VALUES ('a')"))
    -- Inside BEGIN db:transaction() is a savepoint: undone alone when fn raises.
    assert.is_false(pcall(db.transaction, db, function()
      assert(db:exec("INSERT INTO t (name) VALUES ('b')"))
      error("stop")
    end))
    db:transaction(function()
      assert(db:exec("SAVEPOINT s; INSERT INTO t (name) VALUES ('c')"))
      -- fn cannot end what it is part of, nor reach a savepoint made before it.
      local _, err = db:exec("COMMIT")
      assert.are.equal("cannot commit inside db:transaction()", err.message)
      _, err = db:exec("ROLLBACK")
      assert.are.equal("cannot rollback inside db:transaction()", err.message)
      assert(db:exec("ROLLBACK TO s"))
    end)
    assert(db:exec("COMMIT"))
    local names = {}
    for row in db:rows("SELECT name FROM t ORDER BY id") do
      names[#names + 1] = row.name
    end
    assert.are.same({ "a" }, names)
    local _, err = db:exec("SAVEPOINT x; COMMIT; RELEASE x")
    assert.are.equal("no such savepoint: x", err.message)
  end)

  it("prepares a statement once and runs it with each set of parameters", function()
    local ins = assert(db:prepare("INSERT INTO t (name, x) VALUES (:name, ?2)"))
    for i = 1, 5 do
      assert(ins:exec({ name = "n" .. i, [2] = i * 10 }))
    end
    local sel = assert(db:prepare("SELECT name FROM t WHERE x > ? ORDER BY id LIMIT ?"))
    local function names(...)
      local out = {}
      for row in sel:rows({ ... }) do
        out[#out + 1] = row.name
      end
      return table.concat(out, ",")
    end
    assert.are.equal("n3,n4", names(20, 2))
    assert.are.equal("n5", names(40, 9))
    assert(db:exec("UPDATE t SET x = 0 WHERE name = 'n5'"))
    assert.are.equal("", names(40, 9))
    -- The table made again: the statement is planned again.
    assert(db:exec("DROP TABLE t; CREATE TABLE t (id INTEGER PRIMARY KEY, x, name)"))
    assert(db:exec("INSERT INTO t (x, name) VALUES (50, 'new')"))
    assert.are.equal("new", names(40, 9))
    local _, err = db:prepare("SELECT 1; SELECT 2")
    assert.are.equal("MISUSE", assert(err).code)
    assert.is_true(ins:exec({ name = "again", [2] = 1 }))
    sel:close()
    assert.has_error(function()
      sel:rows({ 1, 1 })
    end)
    local ok, perr = sel:exec({ 1, 1 })
    assert.is_nil(ok)
    assert.are.equal("MISUSE", assert(perr).code)
  end)

  it("numbers each ? once, where the parser reads its tokens again", function()
    assert(
      db:exec("CREATE TABLE p (i integer, v text, w text); INSERT INTO p VALUES (1, 'a', 'b')")
    )
    local function row(sql, params)
      local out, r = {}, db:rows(sql, params)()
      for k = 1, #getmetatable(r).names do
        out[k] = tostring(r[k])
      end
      return table.concat(out, "|")
    end
    for _, c in ipairs({
      { "UPDATE p SET (i, v) = (?, ?)", { 2, "x" }, "2|x|b" },
      { "UPDATE p SET w = ?, (i, v) = (?, ?) WHERE i = ?", { "c", 3, "y", 2 }, "3|y|c" },
      { "UPDATE p SET (i) = (?), v = ?", { 4, "z" }, "4|z|c" },
      { "UPDATE p SET (i, v) = (?, DEFAULT), w = ?", { 5, "d" }, "5|NULL|d" },
      {
        [[MERGE INTO p USING (VALUES (?)) s (k) ON i = k
          WHEN MATCHED THEN UPDATE SET (i, v) = (?, ?)]],
        { 5, 6, "m" },
        "6|m|d",
      },
      { "UPDATE p SET (i, v) = (:i, :v), w = :i", { i = 7, v = "n" }, "7|n|7" },
    }) do
      assert(db:exec(c[1], c[2]))
      assert.are.equal(c[3], row("SELECT * FROM p"))
    end
    -- What starts as a query in parentheses and is an expression, or a join.
    assert.are.equal("11|2", row("SELECT ((SELECT ?) + 1), ?", { 10, 2 }))
    assert.are.equal("1", row("SELECT 2 IN ((SELECT ?) + 1, ?)", { 10, 2 }))
    assert.are.equal(
      "1|2|3",
      row("SELECT *, ? FROM ((SELECT ? AS a) x CROSS JOIN (SELECT ? AS b) y)", { 3, 1, 2 })
    )
  end)

  it("gives RETURNING rows from rows(), exec() and prepared statements", function()
    local rows =
      all(db, "INSERT INTO t (name) VALUES ('a'), ('b') RETURNING id, upper(name), name AS n")
    assert.are.equal(2, #rows)
    assert.are.equal(1, rows[1].id)
    assert.are.equal("A", rows[1]["upper(name)"])
    assert.are.equal("b", rows[2].n)
    -- exec() runs it, the rows dropped
    assert.is_true(db:exec("UPDATE t SET x = 1 RETURNING *"))
    local del = assert(db:prepare("DELETE FROM t WHERE id = ? RETURNING name, x"))
    local got = {}
    for row in del:rows({ 2 }) do
      got[#got + 1] = row.name .. row.x
    end
    assert.are.same({ "b1" }, got)
    -- in a transaction, the rows of a statement undone with it
    assert.has_error(function()
      db:transaction(function()
        all(db, "DELETE FROM t RETURNING id")
        error("undo")
      end)
    end)
    assert.are.equal(1, #all(db, "SELECT * FROM t"))
  end)

  it("keeps the rows before a FAIL, and ends a transaction at a ROLLBACK", function()
    local dir = require("spec.helpers").tmpdir()
    local d = assert(flatql.open(dir))
    assert(d:exec("CREATE TABLE u (a UNIQUE); INSERT INTO u VALUES (1)"))
    local ok, err = d:exec("INSERT OR FAIL INTO u VALUES (2), (1), (3)")
    assert.is_nil(ok)
    assert.are.equal("CONSTRAINT", assert(err).code)
    d:close()
    -- committed: another handle sees row 2
    d = assert(flatql.open(dir))
    assert.are.equal(2, #all(d, "SELECT * FROM u"))
    assert(d:exec("BEGIN; INSERT INTO u VALUES (5)"))
    assert.is_nil((d:exec("INSERT OR ROLLBACK INTO u VALUES (1)")))
    assert.is_nil((d:exec("COMMIT"))) -- no transaction any more
    assert.are.equal(2, #all(d, "SELECT * FROM u"))
    -- in db:transaction(): as ABORT, the error ends it
    assert.has_error(function()
      d:transaction(function()
        assert(d:exec("INSERT INTO u VALUES (6)"))
        assert(d:exec("INSERT OR ROLLBACK INTO u VALUES (1)"))
      end)
    end)
    assert.are.equal(2, #all(d, "SELECT * FROM u"))
    d:close()
    require("spec.helpers").rmdir(dir)
  end)

  it("counts changes and gives the last rowid, as changes() and last_insert_rowid()", function()
    assert.are.same({ 0, 0, 0 }, { db:changes(), db:total_changes(), db:last_insert_rowid() })
    assert(db:exec("INSERT INTO t (name) VALUES ('a'), ('b'), ('c')"))
    assert.are.same({ 3, 3, 3 }, { db:changes(), db:total_changes(), db:last_insert_rowid() })
    local stmt = assert(db:prepare("UPDATE t SET x = ? WHERE id > 1"))
    stmt:rows({ 1 })()
    assert.are.same({ 2, 5, 3 }, { db:changes(), db:total_changes(), db:last_insert_rowid() })
    stmt:close()
    assert(db:exec("SELECT * FROM t"))
    assert.are.equal(2, db:changes())
    assert.is_nil((db:exec("INSERT INTO t (id) VALUES (1)")))
    assert.are.same({ 0, 5, 3 }, { db:changes(), db:total_changes(), db:last_insert_rowid() })
    assert.are.same({ 0, 5, 3 }, {
      all(db, "SELECT changes(), total_changes(), last_insert_rowid()")[1][1],
      all(db, "SELECT total_changes()")[1][1],
      all(db, "SELECT last_insert_rowid()")[1][1],
    })
    db:close()
    assert.has_error(function()
      db:changes()
    end)
  end)

  it("switches the current database", function()
    assert.are.equal("main", db:current())
    assert.is_true(db:use("temp"))
    assert.are.equal("temp", db:current())
    local ok, err = db:use("nope")
    assert.is_nil(ok)
    assert.are.equal("no such database: nope", err.message)
  end)

  it("keeps SET SCHEMA's name while no database has it", function()
    assert(db:exec("SET SCHEMA 'Later'"))
    assert.are.equal("later", db:current())
    local ok, err = db:exec("CREATE TABLE lt (a INTEGER)")
    assert.is_nil(ok)
    assert.are.equal("3F000", err.sqlstate)
    -- read again from its files after an error, a rollback: still the current one
    db:exec("BEGIN; CREATE TABLE main.lt (a INTEGER); ROLLBACK")
    db.dbs:invalidate()
    assert.are.equal("later", db:current())
    assert(db:exec("SET SCHEMA 'main'; CREATE TABLE lt (a INTEGER)"))
    assert.are.equal("main", db:current())
  end)

  it("refuses a closed database", function()
    db:close()
    local ok, err = db:exec("SELECT 1")
    assert.is_nil(ok)
    assert.are.equal("MISUSE", err.code)
  end)

  it("keeps a cursor of a db:transaction() that ended for what is around it", function()
    local d = assert(flatql.open(":memory:"))
    assert(d:exec("CREATE TABLE t (a int); INSERT INTO t VALUES (1), (2); BEGIN"))
    d:transaction(function()
      assert(d:exec("DECLARE c CURSOR FOR SELECT a FROM t"))
    end)
    pcall(d.transaction, d, function()
      error("undone")
    end)
    assert.are.equal(1, all(d, "FETCH NEXT FROM c")[1][1])
    d:close()
  end)

  it("writes the row a cursor is on, of a table not written before in its file", function()
    local dir = require("spec.helpers").tmpdir()
    local d = assert(flatql.open(dir))
    assert(d:exec("CREATE TABLE t (a int, b text)"))
    assert(d:exec("INSERT INTO t VALUES (1, 'x'), (2, 'y'), (3, 'z')"))
    d:close()
    d = assert(flatql.open(dir))
    assert(d:exec("BEGIN; DECLARE c CURSOR FOR SELECT a, b FROM t FOR UPDATE; MOVE 2 FROM c"))
    assert(d:exec("UPDATE t SET b = 'here' WHERE CURRENT OF c; FETCH NEXT FROM c"))
    assert(d:exec("DELETE FROM t WHERE CURRENT OF c; COMMIT"))
    local rows = all(d, "SELECT a, b FROM t")
    assert.are.equal(2, #rows)
    assert.are.equal("here", rows[2].b)
    -- a cursor of a join: rows of the table it is one-to-one with
    assert(d:exec("CREATE TABLE p (id int PRIMARY KEY, a int); INSERT INTO p VALUES (7, 1)"))
    assert(d:exec("INSERT INTO p VALUES (8, 2)"))
    assert(d:exec("CREATE TABLE k (a int PRIMARY KEY, w text); INSERT INTO k VALUES (1, 'v')"))
    assert(d:exec("INSERT INTO k VALUES (2, 'w')"))
    d:close()
    d = assert(flatql.open(dir))
    assert(d:exec([[
      BEGIN;
      DECLARE c CURSOR FOR SELECT p.id, p.a, w FROM p JOIN k ON k.a = p.a FOR UPDATE;
      MOVE 2 FROM c;
      UPDATE p SET a = 1 WHERE CURRENT OF c;
      COMMIT;
    ]]))
    assert.are.equal(1, all(d, "SELECT a FROM p WHERE id = 8")[1].a)
    d:close()
  end)
end)
