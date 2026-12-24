-- Dynamic SQL (dynamic.lua, paramtype.lua) where a script does not show it: the types a text's
-- parameters get, the Lua API's own parameters, SQLSTATEs, attached databases, other handles.
-- The statements themselves: spec/sql/dynamic.test.
local flatql = require("flatql")

local SETUP = [[
  CREATE TABLE t (i integer PRIMARY KEY, v varchar(10), d date, ts timestamp, b bigint,
    a integer ARRAY, x blob, y decimal(6, 2));
  CREATE FUNCTION f (x smallint) RETURNS integer LANGUAGE SQL RETURN x;
  CREATE TYPE usd AS decimal(8, 2);
  CREATE TABLE m (p usd);
]]

local function open()
  local db = assert(flatql.open(":memory:"))
  assert(db:exec(SETUP))
  return db
end

-- A text and the types of its parameters ("*": of any type, the value as it is), in the order
-- of 9075-2 20.6 GR 5 a's rules. Those PostgreSQL 19 gives other types say so.
local TYPES = {
  { "SELECT substring('abc' FROM ? FOR ?)", "integer, integer" }, -- vi; PostgreSQL: text
  { "SELECT char_length(?)", "text" }, -- iii
  { "SELECT mod(?, 5)", "integer" }, -- iv
  { "SELECT mod(b, ?) FROM t", "bigint" },
  { "SELECT position(? IN 'abc')", "text" }, -- v
  { "SELECT overlay('abc' PLACING ? FROM ?)", "text, integer" }, -- viii
  { "SELECT ? || 'x'", "text" }, -- ix
  { "SELECT x || ? FROM t", "blob" },
  { "SELECT ? || 1", "text" }, -- the standard: integer, which || does not take
  { "SELECT y * ? FROM t", "decimal(6,2)" }, -- x
  { "SELECT ? / b FROM t", "bigint" },
  { "SELECT INTERVAL '1' DAY * ?", "numeric" },
  { "SELECT ? * INTERVAL '1' DAY", "numeric" }, -- the standard: interval, which * does not take
  { "SELECT i + ? FROM t", "integer" }, -- xi
  { "SELECT d + ? FROM t", "interval" },
  { "SELECT d - ? FROM t", "interval" }, -- PostgreSQL: date
  { "SELECT ? - d FROM t", "date" },
  { "SELECT ts - ? FROM t", "interval" }, -- PostgreSQL: timestamp
  { "SELECT i FROM t WHERE ? AND i > 1 OR NOT ?", "boolean, boolean" }, -- xii
  { "SELECT i FROM t WHERE ?", "boolean" },
  { "SELECT v FROM t GROUP BY v HAVING ?", "boolean" },
  { "SELECT t.i FROM t JOIN m ON ?", "boolean" },
  { "SELECT count(*) FILTER (WHERE ?) FROM t", "boolean" },
  { "SELECT ARRAY[?, 1.5]", "numeric" }, -- xiii
  { "SELECT MULTISET[1, ?]", "integer" }, -- xiv
  { "SELECT CAST(? AS date)", "date" }, -- xv
  { "SELECT CAST(? AS usd)", "usd" },
  { "SELECT coalesce(?, i), nullif(?, 1.5) FROM t", "integer, numeric" }, -- xvi
  { "SELECT CASE WHEN i = 1 THEN ? ELSE d END FROM t", "date" }, -- xvii
  -- xviii
  { "SELECT CASE i WHEN ? THEN 1 END, CASE ? WHEN b THEN 1 END FROM t", "integer, bigint" },
  { "SELECT CASE WHEN ? THEN 1 END", "boolean" },
  { "INSERT INTO t (i, v, d) VALUES (?, ?, ?)", "integer, varchar(10), date" }, -- xix
  { "INSERT INTO t (d) SELECT ?", "date" },
  { "SELECT * FROM (VALUES (1, 'a'), (?, ?)) AS q", "integer, text" },
  { "SELECT d FROM t UNION SELECT ?", "date" },
  {
    [[MERGE INTO t USING (VALUES (1)) s (k) ON t.i = s.k WHEN MATCHED THEN UPDATE SET d = ?
      WHEN NOT MATCHED THEN INSERT (i, v) VALUES (?, ?)]], -- xx
    "date, integer, varchar(10)",
  },
  { "SELECT i FROM t WHERE b = ? AND ? < y", "bigint, decimal(6,2)" }, -- xxi
  { "SELECT i FROM t WHERE v IS DISTINCT FROM ?", "varchar(10)" },
  { "SELECT i FROM t WHERE i BETWEEN ? AND ?", "integer, integer" },
  { "SELECT i FROM t WHERE (i, d) = (?, ?)", "integer, date" },
  { "SELECT ? = ?", "text, text" },
  { "SELECT ? > ALL (SELECT b FROM t)", "bigint" }, -- xxii
  { "SELECT ? = ANY (SELECT d FROM t)", "date" },
  { "SELECT i FROM t WHERE i IN (?, 2)", "integer" }, -- xxiii
  { "SELECT ? IN (SELECT d FROM t)", "date" },
  { "SELECT i FROM t WHERE (i, d) IN ((?, ?))", "integer, date" },
  { "SELECT (d, d) OVERLAPS (?, ?) FROM t", "date, *" }, -- xxiv
  { "SELECT (?, INTERVAL '1' DAY) OVERLAPS (?, INTERVAL '1' DAY)", nil }, -- below
  { "SELECT v LIKE ? ESCAPE ? FROM t", "text, text" }, -- xxv
  { "SELECT x LIKE ? FROM t", "blob" },
  { "SELECT v SIMILAR TO ? FROM t", "text" },
  -- xxvi
  { "UPDATE t SET d = ?, (i, v) = (?, ?) WHERE b = ?", "date, integer, varchar(10), bigint" },
  { "UPDATE t SET a[?] = ?", "integer, integer" },
  { "SELECT f(?)", "smallint" }, -- xxxi
  { "SELECT sum(i) OVER (ORDER BY i ROWS ? PRECEDING) FROM t", "bigint" }, -- xxxii
  { "SELECT sum(i) OVER (ORDER BY i RANGE ? PRECEDING) FROM t", "integer" },
  { "SELECT sum(i) OVER (ORDER BY d RANGE ? PRECEDING) FROM t", "interval" },
  { "SELECT ntile(?) OVER (), nth_value(i, ?) OVER () FROM t", "integer, integer" }, -- xxxiii
  { "SELECT lag(d, ?, ?) OVER (ORDER BY i) FROM t", "integer, date" }, -- xxxiv
  { "SELECT a[?] FROM t", "integer" }, -- ii
  { "SELECT i FROM t ORDER BY i OFFSET ? ROWS FETCH FIRST ? ROWS ONLY", "bigint, bigint" },
  { "SELECT p FROM m WHERE p = ?", "usd" },
  { "INSERT INTO m VALUES (?)", "usd" },
  { "WITH c AS (SELECT i FROM t WHERE d = ?) SELECT i FROM c WHERE i = ?", "date, integer" },
  { "SELECT (SELECT i FROM t WHERE t.i = q.i AND d = ?) FROM t q", "date" },
  { "DELETE FROM t WHERE d < ? RETURNING i + ?", "date, integer" },
  { "INSERT INTO t (i) VALUES (?) ON CONFLICT (i) DO UPDATE SET d = ?", "integer, date" },
  { "SELECT ?", "text" }, -- PostgreSQL's; the standard: an error
  { "SELECT typeof(?)", "*" },
  { "SELECT $2 + i, $1 = d FROM t WHERE $2 > 1", "date, integer" },
}

local function types_of(db, sql)
  local ok, err = db:exec("PREPARE p FROM ?", { sql })
  assert.equal(nil, err and sql .. ": " .. err.message)
  assert.is_true(ok)
  local out = {}
  for k, t in ipairs(db.prepared["=p"].types) do
    out[k] = t.key and t.type:gsub(", ", ",") or "*"
  end
  return table.concat(out, ", ")
end

describe("the parameters of a prepared text", function()
  it("have the types their places ask for", function()
    local db = open()
    for _, c in ipairs(TYPES) do
      if c[2] then
        assert.equal(c[1] .. " -> " .. c[2], c[1] .. " -> " .. types_of(db, c[1]))
      end
    end
  end)

  it("are timestamps with time zone where both of OVERLAPS start with one", function()
    local db = open()
    assert.equal(
      "timestamp with time zone, timestamp with time zone",
      types_of(db, "SELECT (?, INTERVAL '1' DAY) OVERLAPS (?, INTERVAL '1' DAY)")
    )
  end)

  it("leave no types behind for the statements after", function()
    local db = open()
    db:exec("PREPARE p FROM 'SELECT nosuch, ? + 1'")
    assert.is_nil(rawget(db, "typing"))
    types_of(db, "SELECT ? + 1")
    assert.is_nil(rawget(db, "typing"))
  end)
end)

local function state(db, sql, params)
  local ok, err = db:exec(sql, params)
  return ok and "ok" or err.sqlstate
end

describe("dynamic SQL", function()
  it("gives the standard's SQLSTATEs, PostgreSQL's for its own forms", function()
    local db = open()
    assert(db:exec("PREPARE p FROM 'SELECT i FROM t WHERE i = ?'"))
    assert(db:exec([[
      CREATE PROCEDURE q () BEGIN ATOMIC PREPARE z FROM 'SELECT 1'; EXECUTE z; END;
      CREATE PROCEDURE r (OUT x int) BEGIN ATOMIC EXECUTE GLOBAL 'm' INTO x; END;
    ]]))
    for _, c in ipairs({
      { "EXECUTE p", "07004" },
      { "EXECUTE p USING 1, 2", "07001" },
      { "EXECUTE p (1, 2)", "42601" },
      { "EXECUTE p USING 'x'", "22P02" },
      { "EXECUTE nosuch", "26000" },
      { "DEALLOCATE PREPARE nosuch", "26000" },
      { "PREPARE p AS SELECT 1", "42P05" },
      { "PREPARE '1x' FROM 'SELECT 1'", "30000" },
      { "PREPARE q FROM 'SELECT 1; SELECT 2'", "42601" },
      { "PREPARE q FROM 'SELECT 1 -- x'", "42601" },
      { "PREPARE q FROM 'EXECUTE p'", "42601" },
      { "PREPARE q FROM 5", "42804" },
      { "PREPARE q FROM 'INSERT INTO t (i, v) VALUES ($1, $1)'", "42P08" },
      { "PREPARE q ATTRIBUTES 'FAST' FROM 'SELECT 1'", "42601" },
      { "PREPARE q ATTRIBUTES 5 FROM 'SELECT 1'", "42804" },
      { "ALLOCATE 'c' CURSOR FOR 'p'", "26000" },
      { "ALLOCATE '1 c' CURSOR FOR 'p'", "34000" },
      { "FETCH FROM 'c'", "34000" },
      { "OPEN c", "34000" },
      { "PREPARE q FROM 'DELETE WHERE CURRENT OF c'", "34000" },
      { "ALLOCATE DESCRIPTOR '1 d'", "33000" },
      { "GET DESCRIPTOR d n = COUNT", "33000" },
      { "ALLOCATE DESCRIPTOR d WITH MAX 0", "07009" },
      { "ALLOCATE DESCRIPTOR d WITH MAX 2; SET DESCRIPTOR d VALUE 3 TYPE = 4", "07009" },
      { "SET DESCRIPTOR d VALUE 1 DATA = 1", "22005" },
      { "SET DESCRIPTOR d VALUE 1 LEVEL = 1", "0700E" },
      { "SET DESCRIPTOR d VALUE 1 TYPE = 9, DATETIME_INTERVAL_CODE = 6", "0700F" },
      { "SET DESCRIPTOR d COUNT = 3; EXECUTE p USING DESCRIPTOR d", "07008" },
      { "PREPARE two FROM 'SELECT 1, 2'; EXECUTE two INTO DESCRIPTOR d", "07008" },
      { "SET DESCRIPTOR d COUNT = 1; EXECUTE two INTO DESCRIPTOR d", "07002" },
      { "DESCRIBE CURSOR c STRUCTURE USING DESCRIPTOR d", "34000" },
      { "CALL q()", "07007" },
      { "PREPARE GLOBAL 'm' FROM 'VALUES (1), (2)'; CALL r(NULL)", "21000" },
      { "EXECUTE IMMEDIATE 'SELECT 1'", "42601" },
      { "EXECUTE IMMEDIATE 'DELETE FROM t WHERE i = ?'", "42601" },
    }) do
      assert.equal(c[1] .. " " .. c[2], c[1] .. " " .. state(db, c[1]))
    end
  end)

  it("takes its names, texts and values from the Lua API's parameters", function()
    local db = open()
    assert(db:exec("PREPARE ? FROM ?", { "ins", "INSERT INTO t (i, v) VALUES (?, ?)" }))
    assert(db:exec("EXECUTE :n USING :a, :b", { n = "ins", a = 1, b = "x" }))
    assert(db:exec("EXECUTE :n USING :a, :b", { n = "ins", a = "2", b = "y" }))
    local st = assert(db:prepare("EXECUTE ? USING ?, ?"))
    assert(st:exec({ "ins", 3, "z" }))
    assert(st:exec({ "ins", 4 }))
    assert(db:exec("EXECUTE IMMEDIATE ?", { "DELETE FROM t WHERE i = 3" }))
    local got = {}
    for row in db:rows("SELECT i, v FROM t ORDER BY i") do
      got[#got + 1] = row.i .. "=" .. tostring(row.v)
    end
    assert.same({ "1=x", "2=y", "4=NULL" }, got)
    assert.equal(1, db:changes())
  end)

  it("gives cursors their names and values from the Lua API's parameters", function()
    local db = open()
    assert(db:exec("INSERT INTO t (i, v) VALUES (1, 'a'), (2, 'b'), (3, 'c')"))
    assert(db:exec("PREPARE 's' FROM 'SELECT i, v FROM t WHERE i > ? ORDER BY i'"))
    assert(db:exec("ALLOCATE ? CURSOR FOR ?", { "c", "s" }))
    assert.equal("07004", state(db, "BEGIN; OPEN 'c'"))
    assert(db:exec("OPEN ? USING ?", { "c", "1" }))
    assert.equal("b", db:rows("FETCH FROM ?", { "c" })().v)
    assert(db:exec("UPDATE t SET v = ? WHERE CURRENT OF ?", { "B", "c" }))
    assert.equal("24000", state(db, "DEALLOCATE ALL"))
    assert.equal("24000", state(db, "OPEN 'c' USING 1"))
    assert(db:exec("PREPARE u FROM 'UPDATE SET v = v || ? WHERE CURRENT OF c'"))
    assert(db:exec("DECLARE c CURSOR FOR s"))
    assert.equal("3C000", state(db, "PREPARE w FROM 'DELETE WHERE CURRENT OF c'"))
    assert(db:exec("EXECUTE u USING '!'; CLOSE ?; COMMIT", { "c" }))
    assert.equal("B!", db:rows("SELECT v FROM t WHERE i = 2")().v)
    assert(db:exec("DEALLOCATE ALL"))
    assert.equal("34000", state(db, "BEGIN; OPEN 'c' USING 1"))
    assert.equal("26000", state(db, "EXECUTE u USING 'x'"))
  end)

  it("opens a dynamic cursor on the tables as they are", function()
    local db = open()
    assert(db:exec("ATTACH ':memory:' AS o; CREATE TABLE o.z (k integer); CREATE TABLE z (k text)"))
    assert(db:exec("INSERT INTO o.z VALUES (7); INSERT INTO z VALUES ('main')"))
    assert(db:exec("PREPARE p FROM 'SELECT * FROM z'; DECLARE c CURSOR WITH HOLD FOR p; OPEN c"))
    assert.equal("main", db:rows("FETCH c")().k)
    assert(db:exec("CLOSE c; USE o; ALTER TABLE o.z ADD COLUMN w integer DEFAULT 8; OPEN c"))
    local r = assert(db:rows("FETCH c")())
    assert.same({ 7, 8 }, { r.k, r.w })
  end)

  it("takes any interval for a parameter of one", function()
    local db = open()
    assert(db:exec("CREATE TABLE v (s interval day(3) to second, m interval year to month)"))
    assert(db:exec("PREPARE p FROM 'INSERT INTO v VALUES (?, ?)'"))
    assert(
      db:exec("EXECUTE p USING INTERVAL '1 02:03' DAY TO MINUTE, INTERVAL '3-2' YEAR TO MONTH")
    )
    local r = assert(db:rows("SELECT CAST(s AS text) AS s, CAST(m AS text) AS m FROM v")())
    assert.same({ "1 day 02:03:00", "3 years 2 mons" }, { r.s, r.m })
  end)

  it("fills descriptor areas, a warning with one too small", function()
    local db = open()
    assert(db:exec("INSERT INTO t (i, v) VALUES (1, 'a')"))
    assert(db:exec("ALLOCATE DESCRIPTOR ? WITH MAX ?", { "d", 1 }))
    assert(db:exec("PREPARE p FROM 'SELECT i, v FROM t WHERE i = ?'"))
    db:events()
    assert(db:exec("DESCRIBE p USING DESCRIPTOR ?", { "d" }))
    assert.same(
      { { kind = "warning", message = "insufficient item descriptor areas: 1 of 2" } },
      db:events()
    )
    assert(db:exec("DEALLOCATE DESCRIPTOR 'd'; ALLOCATE DESCRIPTOR 'd'"))
    assert(db:exec("DESCRIBE INPUT p USING DESCRIPTOR 'd'"))
    assert(db:exec("SET DESCRIPTOR 'd' VALUE ? DATA = ?", { 1, 1 }))
    assert(db:exec("ALLOCATE DESCRIPTOR o; DESCRIBE p USING DESCRIPTOR o"))
    assert(db:exec("EXECUTE p INTO DESCRIPTOR o USING DESCRIPTOR 'd'"))
    local r = assert(db:rows("GET DESCRIPTOR o VALUE 2 v = DATA, l = LENGTH")())
    assert.same({ "a", 10 }, { r.v, r.l })
    assert.is_nil(db:rows("GET DESCRIPTOR o VALUE 3 v = DATA")())
  end)

  it("names the database of a distinct type and of a routine", function()
    local db = open()
    assert(db:exec("ATTACH ':memory:' AS o; CREATE TYPE o.eur AS integer; USE o"))
    assert(db:exec("CREATE TABLE o.e (x eur); PREPARE p FROM 'SELECT x FROM o.e'"))
    assert(db:exec("ALLOCATE DESCRIPTOR d; DESCRIBE p USING DESCRIPTOR d"))
    local r =
      db:rows("GET DESCRIPTOR d VALUE 1 s = USER_DEFINED_TYPE_SCHEMA, n = USER_DEFINED_TYPE_NAME")()
    assert(r)
    assert.same({ "o", "eur" }, { r.s, r.n })
  end)

  it("leaves no name of a CALL that failed", function()
    local db = open()
    local body = "BEGIN ATOMIC PREPARE p FROM 'SELECT 1'; EXECUTE p; END"
    assert(db:exec("CREATE PROCEDURE q () " .. body))
    assert.is_nil(db:exec("CALL q()"))
    local ok, err = db:exec("EXECUTE p")
    assert.is_nil(ok)
    assert.are.equal("26000", assert(err).sqlstate)
  end)

  it("undoes what a text did when the CALL fails", function()
    local db = open()
    assert(db:exec([[CREATE PROCEDURE q (n integer) BEGIN ATOMIC
      EXECUTE IMMEDIATE 'CREATE TABLE made (x integer)';
      PREPARE p FROM 'INSERT INTO t (i) VALUES (?)';
      EXECUTE p USING n;
      EXECUTE p USING 'x';
    END]]))
    assert.is_nil(db:exec("CALL q(77)"))
    assert.are.equal(0, assert(db:rows("SELECT count(*) AS n FROM t WHERE i = 77")()).n)
    assert.is_nil(db:exec("SELECT * FROM made"))
  end)

  it("runs in a body of an attached database, whose tables its expressions name", function()
    local db = open()
    assert(db:exec("ATTACH ':memory:' AS o; CREATE TABLE o.e (x integer)"))
    assert(db:exec("INSERT INTO o.e VALUES (4)"))
    assert(db:exec([[CREATE PROCEDURE o.q (OUT v integer) BEGIN ATOMIC
      PREPARE p FROM 'SELECT CAST(? AS integer) * 2'; EXECUTE p INTO v USING (SELECT x FROM e);
    END]]))
    assert.are.equal(8, assert(db:rows("CALL o.q(NULL)")()).v)
  end)

  it("runs a prepared statement while its rows are read", function()
    local db = open()
    assert(db:exec("INSERT INTO t (i) VALUES (1), (2), (3)"))
    assert(db:exec("PREPARE p FROM 'SELECT i FROM t WHERE i >= ? ORDER BY i'"))
    local got = {}
    for a in db:rows("EXECUTE p USING 2") do
      for b in db:rows("EXECUTE p USING 3") do
        got[#got + 1] = a.i .. b.i
      end
    end
    assert.same({ "23", "33" }, got)
  end)

  it("keeps the statements of a handle to itself", function()
    local a, b = open(), open()
    assert(a:exec("PREPARE p FROM 'SELECT 1'"))
    assert.equal("26000", state(b, "EXECUTE p"))
  end)

  it("plans again when the tables change: another USE, other columns", function()
    local db = open()
    assert(db:exec("ATTACH ':memory:' AS o; CREATE TABLE o.z (k integer); CREATE TABLE z (k text)"))
    assert(db:exec("INSERT INTO o.z VALUES (7); INSERT INTO z VALUES ('main')"))
    assert(db:exec("PREPARE p FROM 'SELECT * FROM z'"))
    assert.equal("main", db:rows("EXECUTE p")().k)
    assert(db:exec("USE o"))
    assert.equal(7, db:rows("EXECUTE p")().k)
    assert(db:exec("ALTER TABLE o.z ADD COLUMN w integer DEFAULT 8"))
    assert.equal(8, db:rows("EXECUTE p")().w)
  end)
end)
