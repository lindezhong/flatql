-- Structured types (doc/sql.md#structured-types) where a script does not see them: the three
-- formats' files, Lua's values, SQLSTATEs, two sessions, what a prepared statement's markers are.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local SETUP = [[
  CREATE TYPE usd AS decimal(5, 2);
  CREATE TYPE addr AS (street varchar(5), "Zip c" integer DEFAULT 7, b blob, d date, p usd) NOT FINAL;
  CREATE TYPE deep AS (a addr, l addr ARRAY, r ROW(x addr)) FINAL;
]]

local function texts(db, sql)
  local out = {}
  for row in db:rows(sql) do
    local r = {}
    for i = 1, #row do
      r[i] = flatql.typeof(row, i) == "null" and "NULL" or tostring(row[i])
    end
    out[#out + 1] = table.concat(r, " ")
  end
  return out
end

describe("structured types", function()
  for _, format in ipairs({ "json", "yaml", "csv" }) do
    it("have values that are the same when read again: " .. format, function()
      local dir = helpers.tmpdir()
      local db = assert(flatql.open(dir))
      assert(db:exec(SETUP))
      assert(db:exec("CREATE TABLE t (id integer PRIMARY KEY, a addr, d deep) USING " .. format))
      assert(db:exec([[INSERT INTO t VALUES (1, NULL, NULL), (2, NEW addr(), NEW deep()),
        (3, NEW addr().street('x').b(x'00ff').d(DATE '2024-01-31').p(1.5),
          NEW deep().a(addr()).l(ARRAY[addr(), NULL]).r(ROW(addr())))]]))
      local sql = [[SELECT id, CAST(a AS text), CAST(d AS text), t.d.l[1]."Zip c", a.b(), a.d(),
        a.p(), a = NEW addr() FROM t ORDER BY id]]
      local before = texts(db, sql)
      assert.are.equal(3, #before)
      db:close()
      db = assert(flatql.open(dir))
      assert.same(before, texts(db, sql))
      assert(db:exec("UPDATE t SET a.street = 'y', d.a.street = 'z' WHERE id = 3"))
      local after = texts(db, sql)
      assert.is_not.same(before, after)
      db:close()
      db = assert(flatql.open(dir))
      assert.same(after, texts(db, sql))
      assert.same({ "ok" }, texts(db, "PRAGMA integrity_check"))
      db:close()
    end)
  end

  it("have Lua tables by the attributes' names as values", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TYPE addr AS (street text, zip integer); CREATE TABLE t (a addr)"))
    assert(db:exec("INSERT INTO t VALUES (?)", { { street = "Main", zip = 5 } }))
    for row in db:rows("SELECT a, a.zip() FROM t") do
      assert.are.equal("Main", row[1].street)
      assert.are.equal(5, row[1].zip)
      assert.are.equal(5, row[2])
      for n in db:rows("SELECT count(*) FROM t WHERE a = ?", { row[1] }) do
        assert.are.equal(1, n[1])
      end
    end
    db:close()
  end)

  it("have the standard's SQLSTATEs", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TYPE addr AS (zip integer); CREATE TABLE t (a addr)"))
    for sql, state in pairs({
      ["SELECT CAST(NULL AS addr).zip(1)"] = "2202D",
      ["CREATE TYPE s UNDER addr AS (x integer) FINAL"] = "42809",
      ["CREATE TYPE s AS (x integer, X integer)"] = "42701",
      ["CREATE TYPE s AS (x integer) FINAL NOT INSTANTIABLE"] = "42P17",
      ["SELECT NEW addr().town()"] = "42883",
      ["SELECT TREAT(NEW addr() AS town)"] = "42704",
      ["SELECT TREAT(5 AS addr)"] = "42809",
      ["SELECT NEW town()"] = "42704",
      ["SELECT NEW addr() + 1"] = "42883",
      ["SELECT CAST(1 AS addr)"] = "42846",
      ["INSERT INTO t VALUES (1)"] = "42804",
      ["CREATE TYPE addr AS (zip integer)"] = "42710",
      ["DROP TYPE addr"] = "2BP01",
    }) do
      local ok, err = db:exec(sql)
      assert(not ok and err, sql)
      assert.are.equal(state, err.sqlstate, sql)
    end
    db:close()
  end)

  for _, format in ipairs({ "json", "yaml", "csv" }) do
    it(
      "have the name of a subtype in the file where a supertype is declared: " .. format,
      function()
        local dir = helpers.tmpdir()
        local db = assert(flatql.open(dir))
        assert(
          db:exec(
            [[
        CREATE TYPE person AS (name text) NOT FINAL;
        CREATE TYPE student UNDER person AS (friend person) FINAL;
        CREATE TABLE t (id integer PRIMARY KEY, p person, s student, l person ARRAY) USING ]]
              .. format
          )
        )
        assert(
          db:exec(
            [[INSERT INTO t VALUES (1, NEW person().name('a'), NEW student(), NULL),
        (2, NEW student().friend(NEW student()), NULL, ARRAY[NEW student(), NEW person()])]]
          )
        )
        local sql = [[SELECT id, CAST(p AS text), p.specifictype,
        CASE WHEN p IS OF (student) THEN TREAT(p AS student).friend().specifictype() END,
        s.specifictype(), l[1].specifictype(), l[2].specifictype() FROM t
        WHERE p IS OF (person) ORDER BY id]]
        local before = texts(db, sql)
        db:close()
        local f = assert(io.open(dir .. "/t." .. format, "rb"))
        local text = f:read("*a")
        f:close()
        assert.are.equal(3, select(2, text:gsub("_flatql_type", "")))
        db = assert(flatql.open(dir))
        assert.same(before, texts(db, sql))
        assert.same({ "ok" }, texts(db, "PRAGMA integrity_check"))
        -- An UPDATE from one type to another with the same text is written.
        assert(db:exec("UPDATE t SET p = NEW person().name('b') WHERE id = 1"))
        assert(db:exec("CREATE TYPE plain UNDER person FINAL"))
        assert(db:exec("UPDATE t SET p = NEW plain().name('b') WHERE id = 1"))
        db:close()
        db = assert(flatql.open(dir))
        assert.same(
          { '"flatql"."main"."plain"' },
          texts(db, "SELECT p.specifictype() FROM t WHERE id = 1")
        )
        db:close()
      end
    )
  end

  it("have methods that other sessions and a later one call", function()
    local dir = helpers.tmpdir()
    local a, b = assert(flatql.open(dir)), assert(flatql.open(dir))
    assert(a:exec([[
      CREATE TYPE p AS (n integer) NOT FINAL METHOD m (k integer) RETURNS integer;
      CREATE TYPE c UNDER p NOT FINAL OVERRIDING METHOD m (k integer) RETURNS integer;
      CREATE METHOD m (k integer) FOR p RETURN SELF.n * k;
      CREATE TABLE t (id integer, x p);
      INSERT INTO t VALUES (1, NEW p().n(3)), (2, NEW c().n(3))]]))
    local sql = "SELECT id, t.x.m(2) FROM t ORDER BY id"
    assert.same({ "1 6", "2 6" }, texts(b, sql))
    assert(a:exec("CREATE METHOD m (k integer) FOR c RETURN -k"))
    assert.same({ "1 6", "2 -2" }, texts(b, sql))
    a:close()
    b:close()
    a = assert(flatql.open(dir))
    assert.same({ "1 6", "2 -2" }, texts(a, sql))
    assert.same({ "ok" }, texts(a, "PRAGMA integrity_check"))
    for row in a:rows("SELECT NEW p().n(?).m(?)", { 3, 4 }) do
      assert.are.equal(12, row[1])
    end
    a:close()
  end)

  it("are compared by an ordering that another session makes", function()
    local dir = helpers.tmpdir()
    local a, b = assert(flatql.open(dir)), assert(flatql.open(dir))
    assert(a:exec([[
      CREATE TYPE n AS (v integer) NOT FINAL;
      CREATE FUNCTION f (x n) RETURNS integer DETERMINISTIC RETURN x.v % 10;
      CREATE TABLE t (id integer PRIMARY KEY, x n UNIQUE);
      INSERT INTO t VALUES (1, NEW n().v(3)), (2, NEW n().v(14))]]))
    local sql = "SELECT id FROM t WHERE x = NEW n().v(13)"
    assert.same({}, texts(b, sql))
    assert(a:exec("CREATE ORDERING FOR n ORDER FULL BY MAP WITH FUNCTION f"))
    assert.same({ "1" }, texts(b, sql))
    local ok, e = b:exec("INSERT INTO t VALUES (3, NEW n().v(13))")
    assert.is_nil(ok)
    ---@cast e flatql.Error
    assert.are.equal("23505", e.sqlstate)
    local f = "CREATE OR REPLACE FUNCTION f (x n) RETURNS integer DETERMINISTIC RETURN x.v % "
    assert(b:exec(f .. "100"))
    assert.same({}, texts(a, sql))
    assert(a:exec("INSERT INTO t VALUES (3, NEW n().v(13))"))
    -- Values that would be equal again keep the function as it is.
    ok, e = b:exec(f .. "10")
    assert.is_nil(ok)
    ---@cast e flatql.Error
    assert.are.equal("23505", e.sqlstate)
    assert.same({ "3" }, texts(b, sql))
    -- What a ROLLBACK undoes is undone in the indexes.
    assert(a:exec("BEGIN; DROP ORDERING FOR n RESTRICT"))
    assert.same({}, texts(a, "SELECT id FROM t WHERE x = NEW n().v(103)"))
    assert(a:exec("ROLLBACK"))
    assert.same({ "1" }, texts(a, "SELECT id FROM t WHERE x = NEW n().v(103)"))
    a:close()
    b:close()
    a = assert(flatql.open(dir))
    assert.same({ "1" }, texts(a, "SELECT id FROM t WHERE x = NEW n().v(103)"))
    assert.same({ "ok" }, texts(a, "PRAGMA integrity_check"))
    a:close()
  end)

  for _, format in ipairs({ "json", "yaml", "csv" }) do
    it("have the new names of ALTER TYPE in their files: " .. format, function()
      local dir = helpers.tmpdir()
      local a, b = assert(flatql.open(dir)), assert(flatql.open(dir))
      assert(a:exec("CREATE TYPE p AS (num integer) NOT FINAL; CREATE TYPE c UNDER p NOT FINAL"))
      local none = format ~= "csv" and " WITH (schema = 'none')" or ""
      assert(a:exec("CREATE TABLE t (id integer, x p UNIQUE) USING " .. format .. none))
      assert(a:exec("INSERT INTO t VALUES (1, NEW p().num(1)), (2, NEW c().num(2))"))
      local function text()
        local f = assert(io.open(dir .. "/t." .. format, "rb"))
        local s = f:read("*a")
        f:close()
        return s
      end
      local before = text()
      assert.same({ "1", "2" }, texts(b, "SELECT t.x.num FROM t ORDER BY id"))
      assert(a:exec("ALTER TYPE p RENAME TO q"))
      assert.are.equal(before, text()) -- (only a subtype's name is there)
      assert(b:exec("ALTER TYPE c RENAME TO d; ALTER TYPE q RENAME ATTRIBUTE num TO size"))
      local now = before:gsub("num", "size")
      now = now:gsub("(_flatql_type%A+)c", "%1d")
      assert.are.equal(now, text())
      local sql = "SELECT t.x.size, t.x.SPECIFICTYPE FROM t ORDER BY id"
      local want = { '1 "flatql"."main"."q"', '2 "flatql"."main"."d"' }
      assert.same(want, texts(a, sql))
      local ok, e = a:exec("INSERT INTO t VALUES (3, NEW q().size(1))")
      assert.is_nil(ok)
      assert.are.equal("23505", assert(e).sqlstate)
      a:close()
      b:close()
      a = assert(flatql.open(dir))
      assert.same(want, texts(a, sql))
      assert.same({ "ok" }, texts(a, "PRAGMA integrity_check"))
      a:close()
    end)
  end

  it("have typed tables whose CREATE TABLE says the same again", function()
    local create_sql = require("flatql.catalog").create_sql
    local db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TYPE a AS (s varchar(9) COLLATE nocase, z integer DEFAULT 4, n text)"))
    for made, sql in pairs({
      ["(z DEFAULT 5 NOT NULL UNIQUE, PRIMARY KEY (s), CHECK (z > 0), n COLLATE rtrim)"] = " (s "
        .. "WITH OPTIONS PRIMARY KEY, z WITH OPTIONS NOT NULL UNIQUE DEFAULT 5, "
        .. "n WITH OPTIONS COLLATE rtrim, CHECK (z > 0))",
      ["(n CHECK (n <> ''), UNIQUE (z, n))"] = " (n WITH OPTIONS CHECK (n <> ''), UNIQUE (z, n))",
      [""] = "",
    }) do
      assert(db:exec("CREATE TABLE t OF main.a " .. made))
      local _, def = db.dbs:find(nil, "t")
      assert.are.equal("CREATE TABLE t OF main.a" .. sql, create_sql(def))
      assert(db:exec("DROP TABLE t; " .. create_sql(def)))
      _, def = db.dbs:find(nil, "t")
      assert.are.equal("CREATE TABLE t OF main.a" .. sql, create_sql(def))
      assert(db:exec("DROP TABLE t"))
    end
    assert(db:exec("CREATE TABLE t OF a; ALTER TABLE t ALTER z DROP DEFAULT"))
    local _, def = db.dbs:find(nil, "t")
    assert.are.equal("CREATE TABLE t OF a (z WITH OPTIONS DEFAULT NULL)", create_sql(def))
    db:close()
  end)

  it("keep the layout of a file that a new name does not change", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TYPE p AS (n integer) NOT FINAL; CREATE TABLE t (id integer, x p)"))
    db:close()
    local rows = '[\n  { "id":1,   "x":{ "n":1 } }\n]\n'
    local f = assert(io.open(dir .. "/t.json", "wb"))
    f:write(rows)
    f:close()
    db = assert(flatql.open(dir))
    assert(db:exec("ALTER TYPE p RENAME TO q"))
    db:close()
    f = assert(io.open(dir .. "/t.json", "rb"))
    assert.are.equal(rows, f:read("*a"))
    f:close()
  end)

  it("refuse the COMMIT of a transaction that ALTER TYPE came between", function()
    local dir = helpers.tmpdir()
    local a, b = assert(flatql.open(dir)), assert(flatql.open(dir))
    assert(a:exec("CREATE TYPE p AS (n integer)"))
    assert(a:exec("BEGIN; CREATE TABLE t (x p); INSERT INTO t VALUES (NEW p().n(1))"))
    assert(b:exec("ALTER TYPE p ADD ATTRIBUTE m integer"))
    local ok, e = a:exec("COMMIT")
    assert.is_nil(ok)
    assert.are.equal("40001", assert(e).sqlstate)
    a:close()
    b:close()
  end)

  it("have methods only as CREATE TYPE writes them", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TYPE p AS (n integer) NOT FINAL METHOD m () RETURNS integer"))
    assert(db:exec("CREATE METHOD m () FOR p RETURN 1"))
    db:close()
    local function altered(file, from, to)
      local path = dir .. "/.flatql/" .. file .. ".json"
      local f = assert(io.open(path, "rb"))
      local text = f:read("*a")
      f:close()
      local at, stop = assert(text:find(from, 1, true))
      f = assert(io.open(path, "wb"))
      f:write(text:sub(1, at - 1), to, text:sub(stop + 1))
      f:close()
      local opened, e = flatql.open(dir)
      local d
      if opened then
        d, e = opened:exec("SELECT NEW p().m()")
      end
      f = assert(io.open(path, "wb"))
      f:write(text)
      f:close()
      assert.is_nil(d)
      return tostring(e)
    end
    local e = altered("types", '\\"kind\\": \\"instance\\"', '\\"kind\\": \\"odd\\"')
    assert.truthy(e:find("the methods of type p are not as CREATE TYPE writes them", 1, true))
    e = altered("routines", '"specific": "m"', '"specific": "z"')
    assert.truthy(e:find("method m is specified by no type", 1, true))
  end)

  it("are refused when written wrong by hand", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TYPE addr AS (zip integer)"))
    db:close()
    for attributes, said in pairs({
      ["x"] = "type addr needs its source, or its attributes as a JSON array",
      ["[1]"] = "type addr needs its source, or its attributes as a JSON array",
      ['[{\\"name\\":\\"a\\"}]'] = "type addr needs its source, or its attributes",
      ['[{\\"name\\":\\"a\\",\\"type\\":\\"addr\\"}]'] = "type addr has itself as an attribute",
      ['[{\\"name\\":\\"a\\",\\"type\\":\\"addr ARRAY\\"}]'] = "has itself as an attribute",
    }) do
      local f = assert(io.open(dir .. "/.flatql/types.json", "wb"))
      f:write('[{"schema": "main", "name": "addr", "attributes": "' .. attributes .. '"}]')
      f:close()
      local opened, e = flatql.open(dir)
      local d
      if opened then
        d, e = opened:exec("SELECT NEW addr()")
      end
      assert.is_nil(d)
      assert.truthy(tostring(e):find(said, 1, true))
    end
  end)

  it("are read anew when another session changes them", function()
    local dir = helpers.tmpdir()
    local a, b = assert(flatql.open(dir)), assert(flatql.open(dir))
    assert(a:exec("CREATE TYPE addr AS (zip integer); CREATE TABLE t (a addr)"))
    assert(a:exec("INSERT INTO t VALUES (NEW addr().zip(1))"))
    assert.same({ "1" }, texts(b, "SELECT a.zip() FROM t WHERE a = NEW addr().zip(1)"))
    assert(b:exec("CREATE TYPE other AS (x integer); INSERT INTO t VALUES (NEW addr().zip(2))"))
    assert.same({ "1", "2" }, texts(a, "SELECT a.zip() FROM t ORDER BY a"))
    assert(b:exec("INSERT INTO t VALUES (NEW addr().zip(1))"))
    assert.same({ "1 2", "2 1" }, texts(a, "SELECT a.zip(), count(*) FROM t GROUP BY a ORDER BY a"))
    a:close()
    b:close()
  end)

  it("have subtables in files of their own, which two sessions write", function()
    for _, format in ipairs({ "json", "csv", "yaml" }) do
      local dir = helpers.tmpdir()
      local a = assert(flatql.open(dir, { format = format }))
      assert(a:exec([[
        CREATE TYPE person AS (name text, born integer) NOT FINAL;
        CREATE TYPE student UNDER person AS (school text) NOT FINAL;
        CREATE TABLE people OF person (REF IS oid SYSTEM GENERATED);
        CREATE TABLE students OF student UNDER people;
        INSERT INTO people (name) VALUES ('Ann');
        INSERT INTO students (name, school) VALUES ('Bob', 'X');
      ]]))
      local b = assert(flatql.open(dir))
      assert.same({ "1 Ann", "2 Bob" }, texts(b, "SELECT oid, name FROM people"))
      assert(b:exec("INSERT INTO students (name) VALUES ('Cy')"))
      -- (rows read, then read again to be written)
      assert(a:exec("UPDATE people SET born = 9 WHERE name <> 'Ann'"))
      assert.same({ "Bob 9 X", "Cy 9 NULL" }, texts(b, "SELECT name, born, school FROM students"))
      assert(a:exec("BEGIN; INSERT INTO people (name) VALUES ('Di')"))
      assert(b:exec("BEGIN; INSERT INTO students (name) VALUES ('Eve')"))
      assert(a:exec("COMMIT"))
      assert(b:exec("COMMIT"))
      for _, db in ipairs({ a, b }) do
        assert.same({ "5 5" }, texts(db, "SELECT count(*), count(DISTINCT oid) FROM people"))
      end
      assert(b:exec("CREATE TYPE grad UNDER student AS (t text)"))
      assert(b:exec("CREATE TABLE grads OF grad UNDER students"))
      assert(b:exec("INSERT INTO grads (name) VALUES ('Flo')"))
      assert.same({ "6" }, texts(a, "SELECT count(*) FROM people"))
      a:close()
      b:close()
    end
  end)

  it("have a key over a family that two sessions write", function()
    local dir = helpers.tmpdir()
    local a = assert(flatql.open(dir))
    assert(a:exec([[
      CREATE TYPE p AS (k integer) NOT FINAL;
      CREATE TYPE q UNDER p AS (c integer);
      CREATE TABLE tp OF p (REF IS oid SYSTEM GENERATED, UNIQUE (k), CHECK (k < 100));
      CREATE TABLE tq OF q UNDER tp;
      CREATE TABLE r (k integer REFERENCES tp (k));
      INSERT INTO tq (k) VALUES (2);
    ]]))
    a:close()
    a = assert(flatql.open(dir))
    local b = assert(flatql.open(dir))
    local function race(one, other)
      assert(a:exec("BEGIN; " .. one))
      assert(b:exec("BEGIN; " .. other))
      assert(a:exec("COMMIT"))
      local _, e = b:exec("COMMIT")
      assert.are.equal("BUSY_SNAPSHOT", assert(e).code)
      _, e = b:exec(other)
      return assert(e).sqlstate
    end
    -- the other table of the family has the key; it had the row referenced
    local put = "INSERT INTO tq (k) VALUES (5)"
    assert.are.equal("23505", race("INSERT INTO tp (k) VALUES (5)", put))
    assert.are.equal("23503", race("DELETE FROM tq WHERE k = 2", "INSERT INTO r VALUES (2)"))
    a:close()
    b:close()
    -- rows written by hand: PRAGMA integrity_check names what they break
    local f = assert(io.open(dir .. "/tq.json", "wb"))
    f:write('[{"oid": 8, "k": 5, "c": 1}, {"oid": 9, "k": 500, "c": 1}]')
    f:close()
    a = assert(flatql.open(dir))
    assert.same({
      "UNIQUE constraint failed: tp.k",
      "CHECK constraint failed: k < 100 in tq",
    }, texts(a, "PRAGMA integrity_check"))
    a:close()
  end)

  it("leave SQL and come in by the transform group of the session", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TYPE p AS (n integer, s text) NOT FINAL
        METHOD of_text (t text) RETURNS p SELF AS RESULT DETERMINISTIC;
      CREATE METHOD of_text (t text) FOR p RETURN SELF.n(length(t)).s(t);
      CREATE FUNCTION p_text (x p) RETURNS text DETERMINISTIC RETURN x.s || x.n;
      CREATE TYPE mm AS integer;
      CREATE FUNCTION mm_out (x mm) RETURNS integer DETERMINISTIC RETURN integer(x) / 10;
      CREATE FUNCTION mm_in (x integer) RETURNS mm DETERMINISTIC RETURN mm(x * 10);
      CREATE TRANSFORM FOR p g (TO SQL WITH METHOD of_text (text) FOR p,
        FROM SQL WITH FUNCTION p_text);
      CREATE TRANSFORM FOR mm g (TO SQL WITH FUNCTION mm_in, FROM SQL WITH FUNCTION mm_out);
      CREATE TABLE t (id integer, x p, w mm);
    ]]))
    db:close()
    db = assert(flatql.open(dir))
    local function rows(sql, params, st)
      local out = {}
      for r in st and st:rows(params) or db:rows(sql, params) do
        out[#out + 1] = { r[1], r[2] }
      end
      return out
    end
    local plain = assert(db:prepare("SELECT x, w FROM t WHERE id = ?"))
    assert(db:exec("INSERT INTO t VALUES (?, ?, ?)", { 1, { n = 1, s = "a" }, 20 }))
    assert(db:exec("SET DEFAULT TRANSFORM GROUP 'g'"))
    for i = 2, 3 do
      assert(db:exec("INSERT INTO t VALUES (?, ?, ?)", { i, ("b"):rep(i), i }))
    end
    assert.same({ { "a1", 2 }, { "bb2", 2 }, { "bbb3", 3 } }, rows("SELECT x, w FROM t"))
    assert.same({ { 2, 2 } }, rows("SELECT id, w FROM t WHERE x = :x", { x = "bb" }))
    assert.same({ { 3, 5 } }, rows("UPDATE t SET w = ? WHERE id = 3 RETURNING id, w", { 5 }))
    local new = assert(db:prepare("SELECT x, w FROM t WHERE w = ?"))
    local _, err = db:exec("SELECT * FROM t WHERE w = ?", { "x" })
    assert.are.equal("07006", assert(err).sqlstate)
    -- a prepared statement keeps the groups it was made with
    assert.same({ { { n = 2, s = "bb" }, 20 } }, rows("", { 2 }, plain))
    assert(db:exec("SET DEFAULT TRANSFORM GROUP 'flatql'"))
    assert.same({ { "bbb3", 5 } }, rows("", { 5 }, new))
    assert.same({ { "a1", 2 }, { "bb2", 2 } }, rows("", { 2 }, new))
    assert.same({ { { n = 1, s = "a" }, 20 } }, rows("SELECT x, w FROM t WHERE id = 1"))
    db:close()
    -- transforms written by hand
    local path = dir .. "/.flatql/types.json"
    local file = assert(io.open(path, "rb"))
    local text = file:read("*a")
    file:close()
    file = assert(io.open(path, "wb"))
    file:write((text:gsub('group\\"', 'grop\\"', 1)))
    file:close()
    local bad
    bad, err = flatql.open(dir)
    assert.is_nil(bad)
    assert.truthy(assert(err).message:find("the transforms of type ", 1, true))
  end)

  it("have views of a type in a file and in an attached database", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TYPE p AS (n integer, s text) NOT FINAL REF USING integer;
      CREATE TYPE q UNDER p AS (up REF(p)) NOT FINAL;
      CREATE TABLE tp OF p (REF IS id USER GENERATED);
      CREATE TABLE tq OF q UNDER tp;
      INSERT INTO tp VALUES (CAST(1 AS REF(p)), 10, 'a');
      INSERT INTO tq VALUES (CAST(2 AS REF(q)), 20, 'b', CAST(1 AS REF(p)));
      CREATE VIEW vp OF p (REF IS oid)
        AS SELECT CAST(CAST(id AS integer) AS REF(p)), n, s FROM ONLY (tp);
      CREATE VIEW vq OF q UNDER vp (up WITH OPTIONS SCOPE vp)
        AS SELECT CAST(CAST(id AS integer) AS REF(q)), n, s, up FROM ONLY (tq);
      CREATE TABLE r (x REF(p) SCOPE vp);
      INSERT INTO r SELECT oid FROM vp;
    ]]))
    db:close()
    db = assert(flatql.open(dir))
    assert.same({ "a", "b" }, texts(db, "SELECT x -> s FROM r"))
    db:close()
    local main = assert(flatql.open(":memory:"))
    assert(main:exec("ATTACH '" .. dir .. "' AS d"))
    assert(main:exec("UPDATE d.vp SET n = n + 1 WHERE oid -> n > 10"))
    assert.same({ "10", "21" }, texts(main, "SELECT x -> n FROM d.r"))
    assert.same({ "a" }, texts(main, "SELECT up -> s FROM d.vq"))
    main:close()
    -- of_type and under say what the text says
    local path = dir .. "/.flatql/tables.json"
    local file = assert(io.open(path, "rb"))
    local text = file:read("*a")
    file:close()
    local function put(from, to)
      local new, n = text:gsub(from, to)
      assert.are.equal(1, n)
      local f = assert(io.open(path, "wb"))
      f:write(new)
      f:close()
    end
    put('"under": "vp"', '"under": "tp"')
    local bad, err = flatql.open(dir)
    assert.is_nil(bad)
    assert.truthy(assert(err).message:find("the under of view vq is not that of its sql", 1, true))
    put('"of_type": "q", "under": "vp"', '"of_type": "p", "under": "vp"')
    err = select(2, flatql.open(dir))
    assert.truthy(assert(err).message:find("the of_type of view vq", 1, true))
  end)

  it("have a subtable's statement written as CREATE TABLE takes it", function()
    local setup = [[
      CREATE TYPE person AS (name text DEFAULT 'n', boss REF(person)) NOT FINAL;
      CREATE TYPE student UNDER person AS (school text) NOT FINAL;
      CREATE TABLE people OF person (REF IS oid SYSTEM GENERATED, boss SCOPE people);
    ]]
    local create = [[CREATE TABLE "a b" OF student UNDER people (name WITH OPTIONS NOT NULL]]
      .. " DEFAULT 'm', school WITH OPTIONS UNIQUE, CHECK (school <> ''))"
    local a, b = assert(flatql.open(":memory:")), assert(flatql.open(":memory:"))
    assert(a:exec(setup .. create))
    local create_sql = require("flatql.catalog").create_sql
    local sql = create_sql(a.dbs.catalog:def("main", "a b"))
    assert.truthy(sql:find('CREATE TABLE "a b" OF "?student"? UNDER "?people"? %('))
    assert.is_nil(sql:find("SCOPE", 1, true))
    assert(b:exec(setup .. sql))
    assert.are.equal(sql, create_sql(b.dbs.catalog:def("main", "a b")))
  end)

  it("bear a supertable that a file has wrong", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TYPE p AS (n integer) NOT FINAL; CREATE TYPE q UNDER p AS (m integer) NOT FINAL;
      CREATE TABLE tp OF p (REF IS oid SYSTEM GENERATED); CREATE TABLE tq OF q UNDER tp;
      INSERT INTO tq (n) VALUES (1);
    ]]))
    db:close()
    local path = dir .. "/.flatql/tables.json"
    local file = assert(io.open(path, "rb"))
    local text = file:read("*a")
    file:close()
    for under, count in pairs({ tq = "0", nope = "0" }) do
      local f = assert(io.open(path, "wb"))
      f:write((text:gsub('"under": "tp"', '"under": "' .. under .. '"')))
      f:close()
      db = assert(flatql.open(dir))
      assert.same({ count }, texts(db, "SELECT count(*) FROM tp"))
      assert.same({ "1" }, texts(db, "SELECT count(*) FROM tq"))
      db:close()
    end
  end)
end)
