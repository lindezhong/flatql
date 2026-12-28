-- ALTER TABLE on disk (design 7.5): the data files' keys and names change in place, the
-- rest of each file byte for byte; the change is the transaction's, as any write.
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

local function mkdir(path)
  assert(os.execute((helpers.windows and 'mkdir "%s"' or "mkdir -p '%s'"):format(path)))
end

local backends = {}
for _, name in ipairs(F.ORDER) do
  local forced = helpers.fs_backend()
  if (not forced or forced == name) and F.available(name) then
    backends[#backends + 1] = name
  end
end

for _, backend in ipairs(backends) do
  describe("ALTER TABLE on disk (" .. backend .. ")", function()
    local dir, opts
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
    local function p(name)
      return dir .. "/" .. name
    end

    it("renames a column's key in every JSON record, comments and layout kept", function()
      write(
        p("t.json"),
        '[\n  // people\n  {"id": 1, "name": "a"},\n  {"id": 2,\n   "name": "b", "x": [1, 2]}\n]\n'
      )
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE t (id INTEGER, name TEXT, x)"))
      assert(db:exec('ALTER TABLE t RENAME COLUMN name TO "full name"'))
      assert.are.equal(
        '[\n  // people\n  {"id": 1, "full name": "a"},\n  {"id": 2,\n   "full name": "b",'
          .. ' "x": [1, 2]}\n]\n',
        read(p("t.json"))
      )
      local other = assert(flatql.open(dir, opts))
      assert.are.same({ "1|a", "2|b" }, all(other, 'SELECT id, "full name" FROM t'))
    end)

    it("renames a CSV header's name, the others as written", function()
      write(p("c.csv"), 'id,"na me",x\r\n1,a,"q,1"\r\n2,b,\r\n')
      local db = assert(flatql.open(dir, opts))
      assert(db:exec('CREATE TABLE c (id INTEGER, "na me" TEXT, x TEXT) USING csv'))
      assert(db:exec('ALTER TABLE c RENAME COLUMN "na me" TO name'))
      assert.are.equal('id,name,x\r\n1,a,"q,1"\r\n2,b,\r\n', read(p("c.csv")))
      assert(db:exec('ALTER TABLE c RENAME COLUMN x TO "x,y"'))
      assert.are.equal('id,name,"x,y"\r\n1,a,"q,1"\r\n2,b,\r\n', read(p("c.csv")))
    end)

    it("renames a key in YAML block and flow records", function()
      write(p("y.yaml"), "# people\n- id: 1   # first\n  name: a\n- {id: 2, name: b}\n-\n  id: 3\n")
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE y (id INTEGER, name TEXT) USING yaml"))
      assert(db:exec('ALTER TABLE y RENAME COLUMN name TO "full name"'))
      assert(db:exec('ALTER TABLE y RENAME COLUMN id TO "a,b"'))
      assert.are.equal(
        '# people\n- a,b: 1   # first\n  full name: a\n- {"a,b": 2, full name: b}\n-\n  a,b: 3\n',
        read(p("y.yaml"))
      )
      local other = assert(flatql.open(dir, opts))
      assert.are.same({ "1|a", "2|b", "3|NULL" }, all(other, 'SELECT "a,b", "full name" FROM y'))
    end)

    it(
      "moves the data file with RENAME TO, at the commit, with the rows written meanwhile",
      function()
        write(p("t.json"), '[\n  {"a": 1}\n]\n')
        local db = assert(flatql.open(dir, opts))
        assert(db:exec("CREATE TABLE t (a INTEGER)"))
        assert(db:exec("BEGIN; INSERT INTO t VALUES (2); ALTER TABLE t RENAME TO t2"))
        assert.are.equal('[\n  {"a": 1}\n]\n', read(p("t.json")))
        assert.is_nil(read(p("t2.json")))
        assert(db:exec("COMMIT"))
        assert.is_nil(read(p("t.json")))
        assert.are.equal('[\n  {"a": 1},\n  {"a": 2}\n]\n', read(p("t2.json")))
        -- A file of the new name is not overwritten.
        write(p("t3.json"), "[]\n")
        local _, err = db:exec("ALTER TABLE t2 RENAME TO t3")
        assert.are.equal(
          "there is already another table or index with this name: t3",
          assert(err).message
        )
        -- Undone: both files as they were.
        assert(db:exec("BEGIN; ALTER TABLE t2 RENAME TO t4; ALTER TABLE t4 RENAME COLUMN a TO b"))
        assert(db:exec("ROLLBACK"))
        assert.is_nil(read(p("t4.json")))
        assert.are.equal('[\n  {"a": 1},\n  {"a": 2}\n]\n', read(p("t2.json")))
        assert.are.same({ "1", "2" }, all(db, "SELECT a FROM t2"))
        local other = assert(flatql.open(dir, opts))
        assert.are.same({ "1", "2" }, all(other, "SELECT a FROM t2"))
      end
    )

    it("drops a column's field from every record, separators as they were", function()
      write(
        p("j.json"),
        '[\n  {"id": 1, "a": "x", "b": 2},\n  {"id": 2,\n   "b": 3, "a": "y",},\n  {"a": "z"}\n]\n'
      )
      write(p("c.csv"), 'id,a,b\r\n1,x,2\r\n2,"y,1",3\r\n')
      write(
        p("y.yaml"),
        "- id: 1   # first\n  a: x\n  b: 2\n- {id: 2, a: y, b: 3}\n- a: z\n-\n  a: v\n  b: 9\n"
      )
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE j (id INTEGER, a TEXT, b INTEGER)"))
      assert(db:exec("CREATE TABLE c (id INTEGER, a TEXT, b INTEGER) USING csv"))
      assert(db:exec("CREATE TABLE y (id INTEGER, a TEXT, b INTEGER) USING yaml"))
      assert(db:exec("ALTER TABLE j DROP COLUMN a; ALTER TABLE c DROP a; ALTER TABLE y DROP a"))
      assert.are.equal(
        '[\n  {"id": 1, "b": 2},\n  {"id": 2,\n   "b": 3,},\n  {}\n]\n',
        read(p("j.json"))
      )
      assert.are.equal("id,b\r\n1,2\r\n2,3\r\n", read(p("c.csv")))
      assert.are.equal(
        "- id: 1   # first\n  b: 2\n- {id: 2, b: 3}\n- {}\n-\n  b: 9\n",
        read(p("y.yaml"))
      )
      local other = assert(flatql.open(dir, opts))
      assert.are.same({ "1|2", "2|3", "NULL|NULL" }, all(other, "SELECT * FROM j"))
      assert.are.same({ "1|2", "2|3", "NULL|NULL", "NULL|9" }, all(other, "SELECT * FROM y"))
      -- A record left with no key takes new ones as any.
      assert(other:exec("UPDATE y SET b = 1 WHERE b IS NULL"))
      assert.are.equal(
        "- id: 1   # first\n  b: 2\n- {id: 2, b: 3}\n- {b: 1}\n-\n  b: 9\n",
        read(p("y.yaml"))
      )
    end)

    it("adds a column: a CSV line gets its DEFAULT, JSON and YAML stay as they are", function()
      write(p("j.json"), '[\n  {"id": 1}\n]\n')
      write(p("c.csv"), "id\r\n1\r\n2\r\n")
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE j (id INTEGER); CREATE TABLE c (id INTEGER) USING csv"))
      assert(db:exec("ALTER TABLE j ADD COLUMN n INTEGER DEFAULT 7"))
      assert(db:exec("ALTER TABLE c ADD COLUMN \"n m\" TEXT DEFAULT 'q,r'"))
      assert(db:exec("ALTER TABLE c ADD COLUMN z"))
      assert.are.equal('[\n  {"id": 1}\n]\n', read(p("j.json")))
      assert.are.equal('id,n m,z\r\n1,"q,r",\r\n2,"q,r",\r\n', read(p("c.csv")))
      local other = assert(flatql.open(dir, opts))
      assert.are.same({ "1|7" }, all(other, "SELECT * FROM j"))
      assert.are.same({ "1|q,r|NULL", "2|q,r|NULL" }, all(other, "SELECT * FROM c"))
      -- Undone with the transaction, the rows written meanwhile too.
      assert(db:exec("BEGIN; INSERT INTO c (id) VALUES (3); ALTER TABLE c DROP COLUMN z"))
      assert(db:exec("ROLLBACK"))
      assert.are.equal('id,n m,z\r\n1,"q,r",\r\n2,"q,r",\r\n', read(p("c.csv")))
      assert.are.same({ "1|q,r|NULL", "2|q,r|NULL" }, all(db, "SELECT * FROM c"))
    end)

    it("reads a key records lack as a DEFAULT of false too", function()
      for _, format in ipairs({ "json", "yaml", "csv" }) do
        local db = assert(flatql.open(dir, opts))
        assert(db:exec("CREATE TABLE b (id INTEGER) USING " .. format))
        assert(db:exec("INSERT INTO b VALUES (1)"))
        assert(db:exec("ALTER TABLE b ADD COLUMN no BOOLEAN NOT NULL DEFAULT false"))
        assert(db:exec("INSERT INTO b (id) VALUES (2)"))
        db:close()
        db = assert(flatql.open(dir, opts))
        assert.are.same({ "1|false", "2|false" }, all(db, "SELECT * FROM b WHERE NOT no"), format)
        assert.are.same({ "ok" }, all(db, "PRAGMA integrity_check"))
        assert(db:exec("DROP TABLE b"))
        db:close()
      end
    end)

    it("writes a key records lack before their DEFAULT changes, and converts a type", function()
      write(p("j.json"), '[\n  {"id": 1},\n  {"id": 2, "s": "x"}\n]\n')
      write(p("y.yaml"), "- id: 1\n- id: 2\n  s: x\n")
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE j (id INTEGER, s TEXT DEFAULT 'old')"))
      assert(db:exec("CREATE TABLE y (id INTEGER, s TEXT DEFAULT 'old') USING yaml"))
      assert(db:exec("ALTER TABLE j ALTER COLUMN s SET DEFAULT 'new'"))
      assert(db:exec("ALTER TABLE y ALTER COLUMN s DROP DEFAULT"))
      assert.are.equal('[\n  {"id": 1, "s": "old"},\n  {"id": 2, "s": "x"}\n]\n', read(p("j.json")))
      assert.are.equal("- id: 1\n  s: old\n- id: 2\n  s: x\n", read(p("y.yaml")))
      local other = assert(flatql.open(dir, opts))
      assert.are.same({ "1|old", "2|x" }, all(other, "SELECT * FROM j"))
      assert.are.same({ "1|old", "2|x" }, all(other, "SELECT * FROM y"))
      -- A NULL too: a column added without a DEFAULT, given one.
      assert(
        db:exec("CREATE TABLE n (id INTEGER) WITH (schema = 'none'); INSERT INTO n VALUES (1)")
      )
      assert(db:exec("CREATE TABLE m (id INTEGER) USING yaml; INSERT INTO m VALUES (1)"))
      for _, t in ipairs({ "n", "m" }) do
        assert(db:exec("ALTER TABLE " .. t .. " ADD COLUMN e INTEGER"))
        assert(db:exec("ALTER TABLE " .. t .. " ALTER COLUMN e SET DEFAULT 7"))
      end
      assert.are.equal('[\n  {"id": 1, "e": null}\n]\n', read(p("n.json")))
      other = assert(flatql.open(dir, opts))
      assert.are.same({ "1|NULL" }, all(other, "SELECT * FROM n"))
      assert.are.same({ "1|NULL" }, all(other, "SELECT * FROM m"))
      assert(db:exec("ALTER TABLE j ALTER COLUMN id TYPE REAL USING id * 1.5"))
      assert.are.equal(
        '[\n  {"id": 1.5, "s": "old"},\n  {"id": 3.0, "s": "x"}\n]\n',
        read(p("j.json"))
      )
    end)

    it("fails on rows a UNIQUE refuses with CONSTRAINT, the file not CORRUPT", function()
      local db = assert(flatql.open(dir, opts))
      assert(db:exec([[
        CREATE TABLE u (a INT, b INT, UNIQUE (a) DEFERRABLE INITIALLY DEFERRED);
        INSERT INTO u VALUES (5, 5), (6, 5)]]))
      local function fails(sql, message)
        local ok, err = db:exec(sql)
        assert.is_nil(ok)
        assert.are.equal("CONSTRAINT", assert(err).code)
        assert.are.equal(message, assert(err).message)
      end
      fails("ALTER TABLE u ADD UNIQUE (b)", "UNIQUE constraint failed: u.b")
      -- what a deferred key let in is not checked yet
      assert(db:exec("BEGIN; INSERT INTO u VALUES (1, 1), (1, 2)"))
      fails("ALTER TABLE u ADD COLUMN c INT", "UNIQUE constraint failed: u.a")
      fails("ALTER TABLE u RENAME TO w", "UNIQUE constraint failed: w.a")
      assert(db:exec("ROLLBACK"))
      assert.are.same({ "5|5", "6|5" }, all(db, "SELECT * FROM u"))
    end)

    it("gives a table without a file none when it is renamed", function()
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE e (a) WITH (schema = 'none'); ALTER TABLE e RENAME TO f"))
      assert.is_nil(read(p("e.json")))
      assert.is_nil(read(p("f.json")))
      assert(db:exec("INSERT INTO f VALUES (1)"))
      assert.are.equal('[\n  {"a": 1}\n]\n', read(p("f.json")))
    end)
  end)
end

describe("ALTER TABLE in an attached database", function()
  local dir, db

  before_each(function()
    dir = helpers.tmpdir()
    db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TABLE t (a text, b text, c text);
      CREATE VIEW v AS SELECT a FROM t WHERE b = 'x';
      CREATE VIEW w AS SELECT b FROM v2;
      CREATE VIEW v2 AS SELECT b, c FROM t;
      CREATE MATERIALIZED VIEW m AS SELECT a, c FROM t;
      INSERT INTO t VALUES ('a', 'x', 'c');
    ]]))
    db:close()
    db = assert(flatql.open(":memory:"))
    -- (a table of the same name in main is another)
    assert(db:exec("CREATE TABLE t (z int); ATTACH '" .. dir .. "' AS far"))
  end)

  after_each(function()
    db:close()
  end)

  it("renames in its views", function()
    assert(db:exec("ALTER TABLE far.t RENAME COLUMN a TO aa; ALTER TABLE far.t RENAME TO u"))
    assert(
      db:exec("ALTER TABLE far.u ADD COLUMN d text; ALTER TABLE far.u ALTER d TYPE varchar(9)")
    )
    assert.are.same({ "a" }, all(db, "SELECT * FROM far.v"))
    db:close()
    db = assert(flatql.open(dir))
    assert.are.same({ "a" }, all(db, "SELECT * FROM v"))
    assert.are.same({ "x" }, all(db, "SELECT * FROM w"))
    assert.are.same({ "a|x|c|NULL" }, all(db, "SELECT * FROM u"))
  end)

  it("finds the views a drop breaks", function()
    local ok, e = db:exec("ALTER TABLE far.t DROP COLUMN b")
    assert.is_nil(ok)
    assert.are.equal("error in view v after drop column: no such column: b", e.message)
    assert(db:exec("ALTER TABLE far.t DROP COLUMN b CASCADE"))
    local LEFT = "SELECT name FROM flatql.table_list WHERE schema = 'far' ORDER BY 1"
    assert.are.same({ "m", "t" }, all(db, LEFT))
    assert(db:exec("DROP TABLE far.t CASCADE"))
    assert.are.same({}, all(db, LEFT))
    assert.are.same({}, all(db, "SELECT * FROM t"))
  end)
end)

describe("ALTER TABLE ... RENAME", function()
  it("follows into every part of a body's writes", function()
    local M = "merge into t using s on t.i = s.i when "
    for _, c in ipairs({
      { "update t set v = default where i = 1", "update u set w = default where i = 1" },
      { "update t set (i, v) = (3, default)", "update u set (i, w) = (3, default)" },
      {
        "insert into t values (1, 2) on conflict (i) do update set v = default",
        "insert into u values (1, 2) on conflict (i) do update set w = default",
      },
      { "insert into t (v) values (1) returning v", "insert into u (w) values (1) returning w" },
      { "update t set v = 1 returning v + 1, i", "update u set w = 1 returning w + 1, i" },
      {
        "delete from t returning (select max(v) from t)",
        "delete from u returning (select max(w) from u)",
      },
      {
        "select f.v from final table (insert into t (v) values (2)) f",
        "select f.w from final table (insert into u (w) values (2)) f",
      },
      {
        "with c as (select v as x from t) select v from old table (delete from t where v in"
          .. " (select x from c))",
        "with c as (select w as x from u) select w from old table (delete from u where w in"
          .. " (select x from c))",
      },
      {
        "insert into s (v) select v from new table (update t set v = default)",
        "insert into s (v) select w from new table (update u set w = default)",
      },
      {
        M .. "matched then update set v = default returning t.v, s.v, merge_action()",
        "merge into u using s on u.i = s.i when matched then update set w = default"
          .. " returning u.w, s.v, merge_action()",
      },
      {
        M .. "not matched then insert values (i, v)",
        "merge into u using s on u.i = s.i when not matched then insert values (i, v)",
      },
      {
        M .. "not matched by source and v = 1 then update set v = v + 1",
        "merge into u using s on u.i = s.i when not matched by source and w = 1 then update"
          .. " set w = w + 1",
      },
    }) do
      local db = assert(flatql.open(":memory:"))
      assert(db:exec("create table t (i integer primary key, v integer default 5)"))
      assert(db:exec("create table s (i integer, v integer)"))
      assert(db:exec("create procedure p () language sql begin atomic " .. c[1] .. "; end"))
      assert(db:exec("alter table t rename column v to w"))
      assert(db:exec("alter table t rename to u"))
      local row = db:rows("select routine_definition from information_schema.routines")()
      assert.are.equal("begin atomic " .. c[2] .. "; end", assert(row)[1])
      assert(db:exec("call p()"))
    end
  end)

  it("takes a trigger with SET ... = DEFAULT", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec("create table t (i integer, v integer default 5); create table o (z integer)"))
    assert(db:exec("create trigger g after insert on o begin atomic update t set v = default; end"))
    assert(db:exec("alter table t rename column v to w; alter table t rename to u"))
    assert(db:exec("insert into u values (1, 1); insert into o values (1)"))
    assert.are.equal(5, assert(db:rows("select w from u")()).w)
  end)
end)
