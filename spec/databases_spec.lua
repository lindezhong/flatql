-- Databases on disk (design 7.1-7.9): directories and their subdirectories, one file,
-- discovery and its errors, write-back on commit, adoption by CREATE TABLE, hand-edited
-- metadata, read-only handles; on every fs backend available (stdlib: no listing, so
-- tables are found by name).
local flatql = require("flatql")
local F = require("flatql.fs")
local helpers = require("spec.helpers")

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

-- The error of a statement that must fail.
local function fails(db, sql)
  local ok, err = db:exec(sql)
  assert(not ok, "no error: " .. sql)
  return assert(err)
end

-- The error of an open that must fail.
local function open_fails(path, o)
  local d, err = flatql.open(path, o)
  assert(d == nil, "opened: " .. path)
  return assert(err)
end

local function mkdir(path)
  assert(os.execute((helpers.windows and 'mkdir "%s"' or "mkdir -p '%s'"):format(path)))
end

local function all(db, sql)
  local out = {}
  for row in db:rows(sql) do
    local t = {}
    for i = 1, #row do
      t[i] = tostring(row[i])
    end
    out[#out + 1] = table.concat(t, "|")
  end
  return out
end

local backends = {}
for _, name in ipairs(F.ORDER) do
  local forced = helpers.fs_backend()
  if (not forced or forced == name) and F.available(name) then
    backends[#backends + 1] = name
  end
end

for _, backend in ipairs(backends) do
  describe("databases on disk (" .. backend .. ")", function()
    local dir
    local opts
    before_each(function()
      dir = helpers.tmpdir()
      opts = { fs = backend }
      if backend == "stdlib" then
        opts.mkdir = function(p)
          mkdir(p)
          return true
        end
      end
    end)
    after_each(function()
      helpers.rmdir(dir)
    end)
    local function p(...)
      return table.concat({ dir, ... }, "/")
    end

    it("keeps BEGIN's changes off disk until COMMIT, and drops them at ROLLBACK", function()
      write(p("notes.json"), '[\n  {"id": 1, "t": "a"}\n]\n')
      local before = read(p("notes.json"))
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("BEGIN; INSERT INTO notes VALUES (2, 'b'); CREATE TABLE u (x)"))
      assert(db:exec("SAVEPOINT s; DELETE FROM notes; ROLLBACK TO s"))
      assert.are.same({ "2" }, all(db, "SELECT count(*) FROM notes"))
      assert.are.equal(before, read(p("notes.json")))
      assert(db:exec("ROLLBACK"))
      assert.are.equal(before, read(p("notes.json")))
      assert.is_nil(io.open(p("u.json")))
      -- A table dropped and made again in one transaction: the new one is empty.
      assert(db:exec("BEGIN; DROP TABLE notes; CREATE TABLE notes (k, v)"))
      assert.are.same({ "0" }, all(db, "SELECT count(*) FROM notes"))
      assert(db:exec("INSERT INTO notes VALUES ('n', 1); COMMIT"))
      assert.are.equal('[\n  {"k": "n", "v": 1}\n]\n', read(p("notes.json")))
      -- close() rolls back what is still open.
      assert(db:exec("BEGIN; DELETE FROM notes"))
      db:close()
      local db2 = assert(flatql.open(dir, opts))
      assert.are.same({ "n|1" }, all(db2, "SELECT * FROM notes"))
    end)

    it("plans a prepared SELECT again when its table's file changed", function()
      write(p("notes.json"), '[\n  {"id": 1, "t": "a"}\n]\n')
      local db = assert(flatql.open(dir, opts))
      local st = assert(db:prepare("SELECT t FROM notes WHERE id = ?"))
      assert.are.equal("a", st:rows({ 1 })().t)
      write(p("notes.json"), '[\n  {"id": 1, "t": "edited"},\n  {"id": 2, "t": "b"}\n]\n')
      assert.are.equal("edited", st:rows({ 1 })().t)
      assert.are.equal("b", st:rows({ 2 })().t)
    end)

    it("reads a directory's tables and writes back only what changed", function()
      write(
        p("notes.json"),
        '// mine\n[\n  {"id": 1, "t": "a"},  // first\n  {"id": 2, "t": "b"}\n]\n'
      )
      mkdir(p("sales"))
      write(p("sales", "orders.csv"), "id,amount\r\n1,10\r\n2,2.5\r\n")
      write(p(".hidden.json"), "not json at all")
      write(p("notes.json.flatql-tmp"), "left over")
      local db = assert(flatql.open(dir, opts))
      assert.are.same({ "1|a", "2|b" }, all(db, "SELECT * FROM notes"))
      assert.are.same(
        { "real|12.5" },
        all(db, "SELECT typeof(amount), sum(amount) FROM sales.orders")
      )
      assert(db:exec("UPDATE notes SET t = 'A' WHERE id = 1"))
      assert(db:exec("INSERT INTO notes VALUES (3, 'c')"))
      assert.are.equal(
        '// mine\n[\n  {"id": 1, "t": "A"},  // first\n  {"id": 2, "t": "b"},\n  {"id": 3, "t": "c"}\n]\n',
        read(p("notes.json"))
      )
      assert(db:exec("USE sales"))
      assert(db:exec("UPDATE orders SET amount = 3 WHERE id = 2"))
      assert.are.equal("id,amount\r\n1,10\r\n2,3.0\r\n", read(p("sales", "orders.csv")))
      db:close()
      local db2 = assert(flatql.open(dir, opts))
      assert.are.same({ "1|A", "2|b", "3|c" }, all(db2, "SELECT * FROM notes"))
    end)

    it("creates a table's file at its first write and removes it when dropped", function()
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE tasks (id INTEGER PRIMARY KEY, name TEXT) USING yaml"))
      assert.is_nil(read(p("tasks.yaml")))
      assert.is_truthy(read(p(".flatql", "tables.json")):find('"tasks"'))
      assert(db:exec("INSERT INTO tasks (name) VALUES ('a')"))
      assert.are.equal("- id: 1\n  name: a\n", read(p("tasks.yaml")))
      assert(not pcall(db.transaction, db, function()
        assert(db:exec("DROP TABLE tasks"))
        error("undo")
      end))
      assert.is_truthy(read(p("tasks.yaml")))
      assert(db:exec("DROP TABLE tasks"))
      assert.is_nil(read(p("tasks.yaml")))
      assert.is_falsy(read(p(".flatql", "tables.json")):find('"tasks"'))
    end)

    it("writes nothing before a transaction ends, nothing when it fails", function()
      write(p("t.json"), '[{"a": 1}]')
      local db = assert(flatql.open(dir, opts))
      db:transaction(function()
        assert(db:exec("INSERT INTO t VALUES (2)"))
        assert.are.equal('[{"a": 1}]', read(p("t.json")))
      end)
      assert.are.equal('[{"a": 1},\n  {"a": 2}]', read(p("t.json")))
      assert(not pcall(db.transaction, db, function()
        assert(db:exec("INSERT INTO t VALUES (3)"))
        error("stop")
      end))
      assert.are.equal('[{"a": 1},\n  {"a": 2}]', read(p("t.json")))
      assert.are.same({ "1", "2" }, all(db, "SELECT a FROM t"))
    end)

    it("adopts an existing file with CREATE TABLE, checking its data", function()
      write(p("people.csv"), "id,age\r\n1,30\r\n2,x\r\n")
      local db = assert(flatql.open(dir, opts))
      local err = fails(db, "CREATE TABLE people (id INTEGER PRIMARY KEY, age INTEGER)")
      assert.are.equal("CORRUPT", err.code)
      assert.are.equal("column age: TEXT value x does not fit its type INTEGER", err.message)
      assert.are.same({ "text" }, all(db, "SELECT typeof(age) FROM people WHERE id = 1"))
      write(p("people.csv"), "id,age\r\n1,30\r\n2,40\r\n")
      db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE people (id INTEGER PRIMARY KEY, age INTEGER)"))
      assert.are.same({ "integer" }, all(db, "SELECT typeof(age) FROM people WHERE id = 1"))
      err = fails(db, "INSERT INTO people VALUES (1, 5)")
      assert.are.equal("UNIQUE constraint failed: people.id", err.message)
      assert(db:exec("CREATE TABLE other (x) USING csv"))
      write(p("x.json"), "[]")
      err = fails(db, "CREATE TABLE x (a) USING csv")
      assert.are.equal("the file x.json is json, not csv", err.message)
    end)

    it("widens an inferred type on a write", function()
      write(p("n.csv"), "v\r\n1\r\n2\r\n")
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("INSERT INTO n VALUES ('three')"))
      assert.are.equal("v\r\n1\r\n2\r\nthree\r\n", read(p("n.csv")))
    end)

    it("refuses ambiguous names and reserved databases", function()
      if backend == "stdlib" then
        return -- no listing: nothing to compare
      end
      write(p("Notes.json"), "[]")
      write(p("notes.csv"), "a\r\n")
      assert.are.equal("CORRUPT", open_fails(dir, opts).code)
      os.remove(p("Notes.json"))
      mkdir(p("main"))
      assert.are.equal(
        "a subdirectory may not be named main (a reserved database name)",
        open_fails(dir, opts).message
      )
    end)

    it("checks hand-edited metadata, saying where", function()
      mkdir(p(".flatql"))
      write(
        p(".flatql", "tables.json"),
        '[\n  {"schema": "main", "name": "t", "type": "table"}\n]\n'
      )
      write(
        p(".flatql", "columns.json"),
        '[\n  {"schema": "main", "tbl_name": "t", "cid": 0, "name": "a", "pk": 0},\n'
          .. '  {"schema": "main", "tbl_name": "u", "cid": 0, "name": "b", "pk": 0}\n]\n'
      )
      local err = open_fails(dir, opts)
      assert.are.equal("CORRUPT", err.code)
      assert.are.equal(3, err.line)
      assert.are.equal("a column of a table tables.json does not record: u", err.message)
      write(p(".flatql", "columns.json"), "[]\n")
      write(
        p(".flatql", "constraints.json"),
        '[\n  {"schema": "main", "tbl_name": "t", "type": "c", "sql": "a >"}\n]\n'
      )
      err = open_fails(dir, opts)
      assert.are.equal(2, err.line)
      assert.are.equal("the CHECK a > of t does not parse", err.message)
      write(p(".flatql", "constraints.json"), "[]\n")
      write(
        p(".flatql", "tables.json"),
        '[\n  {"schema": "main", "name": "t", "type": "table"},\n'
          .. '  {"schema": "main", "name": "v", "type": "view", "sql": "SELECT 1"}\n]\n'
      )
      err = open_fails(dir, opts)
      assert.are.equal(3, err.line)
      assert.are.equal("the view v is not CREATE VIEW ... AS SELECT ...", err.message)
    end)

    it("keeps views and CHECK constraints in .flatql/, and checks an adopted file", function()
      write(p("orders.csv"), "id,amount\r\n1,10\r\n2,-5\r\n")
      local db = assert(flatql.open(dir, opts))
      local err = fails(db, "CREATE TABLE orders (id INTEGER, amount INTEGER CHECK (amount > 0))")
      assert.are.equal("CHECK constraint failed: amount > 0", err.message)
      assert.is_nil(read(p(".flatql", "tables.json")))
      assert(db:exec("CREATE TABLE orders (id INTEGER, amount INTEGER CHECK (amount > -10))"))
      assert(db:exec("CREATE VIEW pos AS SELECT id FROM orders WHERE amount > 0"))
      db:close()
      db = assert(flatql.open(dir, opts))
      assert.are.same({ "1" }, all(db, "SELECT * FROM pos"))
      assert.are.equal(
        "CHECK constraint failed: amount > -10",
        fails(db, "INSERT INTO orders VALUES (3, -20)").message
      )
      assert.are.equal("id,amount\r\n1,10\r\n2,-5\r\n", read(p("orders.csv")))
    end)

    it("opens one file as a database of one table", function()
      write(p("notes.csv"), "id,t\r\n1,a\r\n")
      local db = assert(flatql.open(p("notes.csv"), opts))
      assert.are.same({ "1|a" }, all(db, "SELECT * FROM notes"))
      assert.are.equal(
        "a database of one file has one table: notes",
        fails(db, "CREATE TABLE other (a)").message
      )
      assert(db:exec("CREATE TABLE notes (id INTEGER PRIMARY KEY, t TEXT)"))
      assert.is_truthy(read(p(".notes.csv.flatql", "tables.json")))
      assert.are.equal(
        "the one table of a database of one file cannot be dropped",
        fails(db, "DROP TABLE notes").message
      )
    end)

    it("writes nothing and makes nothing on a read-only handle", function()
      write(p("t.json"), '[{"a": 1}]')
      local db = assert(flatql.open(dir, { fs = backend, readonly = true }))
      assert.are.equal("READONLY", fails(db, "INSERT INTO t VALUES (2)").code)
      assert.are.equal("READONLY", fails(db, "CREATE TABLE u (a)").code)
      assert(db:exec("CREATE TEMP TABLE scratch (a)"))
      assert(db:exec("INSERT INTO scratch VALUES (1)"))
      assert.is_nil(read(p(".flatql", "tables.json")))
      assert.are.equal('[{"a": 1}]', read(p("t.json")))
    end)

    it("reads the tables back the files it made, every format", function()
      local db = assert(flatql.open(dir, opts))
      for _, fmt in ipairs({ "json", "csv", "yaml" }) do
        assert(
          db:exec(
            ("CREATE TABLE t_%s (id INTEGER PRIMARY KEY, x REAL, s TEXT, b BOOLEAN, j JSON, n) USING %s"):format(
              fmt,
              fmt
            )
          )
        )
        assert(
          db:exec(
            ("INSERT INTO t_%s VALUES (1, 1.5, 'a, \"b\"', TRUE, '{\"k\": [1]}', NULL), (2, -0.25, 'yes', FALSE, '[]', 'x')"):format(
              fmt
            )
          )
        )
      end
      db:close()
      db = assert(flatql.open(dir, opts))
      for _, fmt in ipairs({ "json", "csv", "yaml" }) do
        assert.are.same(
          { '1|1.5|a, "b"|true|{"k": [1]}|NULL', "2|-0.25|yes|false|[]|x" },
          all(db, ("SELECT * FROM t_%s ORDER BY id"):format(fmt)),
          fmt
        )
      end
    end)
  end)
end
