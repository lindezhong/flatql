-- Flagging (the standard's F812): with PRAGMA flagging on, or open's flagging option, what
-- of a statement is not the standard's SQL gives a warning event, "non-standard SQL: ...";
-- the standard's SQL gives none (doc/sql.md#flagging).
local flatql = require("flatql")

local function open(opts)
  local db = assert(flatql.open(":memory:", opts or { flagging = true }))
  assert(db:exec("CREATE TABLE t (a integer PRIMARY KEY, b varchar(10))"))
  db:events()
  return db
end

-- The labels of the warnings a statement gives (it runs, or fails: they come first).
local function flags(db, sql)
  db:exec(sql)
  local out = {}
  for _, ev in ipairs(db:events()) do
    assert.equal("warning", ev.kind)
    out[#out + 1] = (ev.message:gsub("^non%-standard SQL: ", ""))
  end
  return out
end

describe("flagging", function()
  it("is off by default, and PRAGMA flagging turns it on and off", function()
    local db = open({})
    assert.same({}, flags(db, "SELECT a FROM t LIMIT 1"))
    assert.equal(0, db:rows("PRAGMA flagging")()[1])
    assert(db:exec("PRAGMA flagging = on"))
    assert.equal(1, db:rows("PRAGMA flagging")()[1])
    assert.same({ { kind = "warning", message = "non-standard SQL: PRAGMA" } }, db:events())
    assert.same({ "LIMIT" }, flags(db, "SELECT a FROM t LIMIT 1"))
    assert(db:exec("PRAGMA flagging = off"))
    db:events() -- its own PRAGMA's
    assert.same({}, flags(db, "SELECT a FROM t LIMIT 1"))
    db:close()
  end)

  it("warns of ADD COLUMN of a system-versioned table, which the standard refuses", function()
    local db = open()
    local columns = "a integer, s timestamp(6) generated always as row start, "
      .. "e timestamp(6) generated always as row end, period for system_time (s, e)"
    assert.same({}, flags(db, "CREATE TABLE v (" .. columns .. ") WITH SYSTEM VERSIONING"))
    assert.same({}, flags(db, "CREATE TABLE w (" .. columns .. ")"))
    local want = { "ADD COLUMN of a system-versioned table" }
    assert.same(want, flags(db, "ALTER TABLE v ADD COLUMN b integer"))
    assert.same({}, flags(db, "ALTER TABLE w ADD COLUMN b integer"))
    db:close()
  end)

  it("gives no warning for the standard's SQL", function()
    local db = open()
    for _, sql in ipairs({
      "INSERT INTO t VALUES (1, 'x'), (2, 'y')",
      "SELECT a, upper(b), char_length(b), coalesce(b, 'z') FROM t WHERE a <> 2 ORDER BY a"
        .. " OFFSET 0 ROWS FETCH FIRST 1 ROW ONLY",
      "SELECT trim(LEADING 'x' FROM b), substring(b FROM 1 FOR 1), position('x' IN b),"
        .. " extract(YEAR FROM CURRENT_DATE) FROM t",
      "SELECT count(*), sum(a), max(b) FROM t GROUP BY b HAVING count(*) > 0",
      "SELECT a FROM t WHERE b IS NOT NULL AND (a > 0) IS TRUE AND a IS NOT DISTINCT FROM 1",
      "SELECT a FROM t WHERE a = ?",
      "SELECT row_number() OVER (ORDER BY a) FROM t",
      "VALUES (1, 'a')",
      "SELECT a[1], u.a[1], cardinality(a), a || ARRAY[2] FROM (VALUES (ARRAY[1])) AS u (a)",
      "SELECT CAST(ARRAY[] AS integer ARRAY[3]) = ARRAY[1], trim_array(ARRAY[1, 2], 1) FROM t",
      "SELECT element(MULTISET[a]), a MEMBER OF MULTISET[1], SET(MULTISET[a]) IS A SET FROM t",
      "SELECT MULTISET[a] MULTISET UNION DISTINCT CAST(MULTISET[] AS integer MULTISET) FROM t",
      "SELECT MULTISET(SELECT a FROM t), COLLECT(a), FUSION(MULTISET[a]) FROM t",
      "SELECT INTERSECTION(MULTISET[x]) FROM UNNEST(MULTISET[1, 2]) AS u (x)",
      "START TRANSACTION",
      "UPDATE t SET b = 'z' WHERE a = 1",
      "COMMIT",
      "CREATE TABLE c (a int, b int, FOREIGN KEY (a) REFERENCES t (a) MATCH FULL)",
      "CREATE VIEW v AS SELECT a FROM t WITH CHECK OPTION",
      "CREATE FUNCTION plus1 (x integer) RETURNS integer RETURN x + 1",
      "SELECT plus1(a) FROM t",
      "MERGE INTO t USING (VALUES (3, 'w')) AS s (a, b) ON t.a = s.a"
        .. " WHEN NOT MATCHED THEN INSERT VALUES (s.a, s.b)",
      "SELECT n.a FROM FINAL TABLE (UPDATE t SET b = 'q' WHERE a = 1) AS n",
      "SELECT x.b, y.a FROM t AS x PARTITION BY (b) RIGHT JOIN t AS y ON x.a = y.a",
      "CREATE TABLE d (a int, b int, UNIQUE (VALUE), FOREIGN KEY (a, b) REFERENCES e (a, b)"
        .. " MATCH PARTIAL)",
      "START TRANSACTION",
      "DECLARE k CURSOR FOR SELECT a FROM t",
      "OPEN k",
      "FETCH NEXT FROM k",
      "CLOSE k",
      "CREATE PROCEDURE q () DYNAMIC RESULT SETS 1 BEGIN ATOMIC DECLARE k CURSOR WITH RETURN"
        .. " FOR SELECT a FROM t; END",
      "CALL q()",
      "ALLOCATE r CURSOR FOR PROCEDURE q",
      "CREATE PROCEDURE z () MODIFIES SQL DATA NEW SAVEPOINT LEVEL BEGIN ATOMIC SAVEPOINT s;"
        .. " ROLLBACK TO SAVEPOINT s; RELEASE SAVEPOINT s; END",
      "CREATE PROCEDURE y () SQL SECURITY INVOKER BEGIN ATOMIC CREATE TABLE made (a integer);"
        .. " INSERT INTO made VALUES (1); DROP TABLE made; END",
      "CALL y()",
      "CREATE FUNCTION tf2 (n integer) RETURNS integer RETURN n",
      "CREATE FUNCTION tf (n integer) RETURNS TABLE (m integer)"
        .. " RETURN TABLE (SELECT a FROM t WHERE a > n)",
      "SELECT m FROM TABLE (tf(1)) AS x",
      "SET PATH 'main'",
      "SET TIME ZONE INTERVAL '+00:00' HOUR TO MINUTE",
      "SET TIME ZONE LOCAL",
      "DROP SPECIFIC FUNCTION f1",
      "DROP ROUTINE f (integer)",
      "SELECT CURRENT_PATH FROM (VALUES (1)) AS t (a)",
      "SELECT main.tf2(1) FROM (VALUES (1)) AS t (a)",
      "CREATE TYPE usd AS integer FINAL CAST (SOURCE AS DISTINCT) WITH to_usd",
      "CREATE TABLE ty (a usd)",
      "SELECT a FROM ty WHERE a = to_usd(5) AND a > CAST(4 AS usd)",
      "DROP TABLE ty RESTRICT",
      "DROP TYPE usd RESTRICT",
      "CREATE TYPE addr AS (zip INTEGER DEFAULT 5) NOT FINAL INSTANTIABLE",
      "CREATE TABLE ty (a addr)",
      "INSERT INTO ty VALUES (NEW addr().zip(6))",
      "UPDATE ty SET a.zip = 7",
      "SELECT ty.a.zip(), addr().zip() FROM ty",
      "DECLARE m SENSITIVE CURSOR FOR SELECT a FROM t",
      "DECLARE k SCROLL CURSOR FOR SELECT a, b FROM t ORDER BY a FOR UPDATE OF b",
      "COMMIT",
      "CREATE PROCEDURE p (OUT n integer) BEGIN ATOMIC DECLARE k CURSOR FOR SELECT a FROM t;"
        .. " OPEN k; FETCH k INTO n; CLOSE k; END",
    }) do
      assert.same({}, flags(db, sql), sql)
    end
    db:close()
  end)

  -- Each once: the clauses the grammar flags first, then the tokens that say so alone,
  -- then the functions.
  it("flags each construct once", function()
    local db = open()
    local cases = {
      { "SELECT a FROM t WHERE a == 1 LIMIT 1", { "==", "LIMIT" } },
      { "SELECT a FROM t WHERE b != 'x' AND a = 1 AND a == 2", { "!=", "==" } },
      { "SELECT a % 2, a << 1, a & 3 FROM t", { "% (as MOD)", "bitwise operators" } },
      { "SELECT b -> '$' FROM t", { "-> and ->>" } },
      { "SELECT a FROM t WHERE a IS 1", { "IS (as IS NOT DISTINCT FROM)" } },
      { "SELECT a FROM t WHERE a NOT NULL", { "NOT NULL (as IS NOT NULL)" } },
      { "SELECT a FROM t WHERE a ISNULL OR a NOTNULL", { "ISNULL", "NOTNULL" } },
      { "SELECT a FROM t WHERE b GLOB 'x*'", { "GLOB" } },
      { "SELECT 1", { "SELECT without FROM" } },
      { "SET TIME ZONE DEFAULT", { "SET TIME ZONE DEFAULT (as LOCAL)" } },
      { "SET TIME ZONE 0", { "SET TIME ZONE to a number or a text" } },
      { "SET TIME ZONE 'UTC'", { "SET TIME ZONE to a number or a text" } },
      { "SELECT u.j.a, u.j[0], u.j.b[1].integer() FROM (VALUES (JSON('[1]'))) AS u (j)", {} },
      { "SELECT b FROM t WHERE b LIKE_REGEX 'x' FLAG 'i' AND b NOT LIKE_REGEX 'y'", {} },
      { "SELECT SUBSTRING(b SIMILAR 'x#\"y#\"' ESCAPE '#') FROM t", {} },
      { "SELECT POSITION_REGEX('x' IN b), TRANSLATE_REGEX('x' IN b WITH 'y') FROM t", {} },
      { "SELECT u.a [x] FROM (VALUES (1)) AS u (a)", { "[quoted] names" } },
      { "SELECT ARRAY[1] < ARRAY[2] FROM t", { "the order of arrays" } },
      { "SELECT a FROM (VALUES (ARRAY[1])) AS u (a) ORDER BY a", { "the order of arrays" } },
      { "SELECT max(a) FROM (VALUES (ARRAY[1])) AS u (a)", { "the order of arrays" } },
      { "SELECT u.a [1] FROM (VALUES (1)) AS u (a)", { "[quoted] names" } },
      { "SELECT `a`, [b] FROM t", { "`quoted` names", "[quoted] names" } },
      { 'SELECT a FROM t WHERE b = "x"', { 'a "double-quoted" string' } },
      { "SELECT a FROM t WHERE a = :x", { "parameters other than ?" } },
      { "SELECT length(b), group_concat(b) FROM t", { "length()", "group_concat()" } },
      { "INSERT OR REPLACE INTO t VALUES (1, 'z')", { "REPLACE" } },
      { "INSERT OR IGNORE INTO t VALUES (1, 'z')", { "OR IGNORE" } },
      {
        "INSERT INTO t VALUES (1, 'z') ON CONFLICT (a) DO NOTHING RETURNING a",
        { "ON CONFLICT", "RETURNING" },
      },
      { "UPDATE t SET b = s.b FROM t AS s WHERE t.a = s.a", { "UPDATE ... FROM" } },
      { "CREATE INDEX IF NOT EXISTS i ON t (b)", { "CREATE / DROP INDEX", "IF [NOT] EXISTS" } },
      { "CREATE TEMP TABLE tt (a int) STRICT", { "STRICT", "TEMP" } },
      { "CREATE TABLE w (a int) WITHOUT ROWID", { "WITHOUT ROWID" } },
      { "CREATE TABLE u (a INTEGER PRIMARY KEY AUTOINCREMENT)", { "AUTOINCREMENT" } },
      { "PRAGMA user_version", { "PRAGMA" } },
      { "EXPLAIN QUERY PLAN SELECT a FROM t", { "EXPLAIN" } },
      { "BEGIN", { "BEGIN (as START TRANSACTION)" } },
      { "END", { "END (as COMMIT)" } },
      { "COMMENT ON TABLE t IS 'x'", { "COMMENT ON" } },
      { "USE main", { "USE" } },
      { "VACUUM", { "VACUUM" } },
      {
        "CREATE TRIGGER r AFTER INSERT ON t BEGIN UPDATE t SET b = 'z'; END",
        { "a trigger's BEGIN without ATOMIC" },
      },
      {
        "CREATE TRIGGER r1 AFTER INSERT ON t FOR EACH ROW BEGIN SELECT a FROM t LIMIT 1; END",
        { "a trigger's BEGIN without ATOMIC", "LIMIT" },
      },
      {
        "CREATE TRIGGER r2 AFTER UPDATE ON t REFERENCING NEW ROW AS n FOR EACH ROW"
          .. " WHEN (n.a > 90) BEGIN ATOMIC DELETE FROM t WHERE a = n.a; END",
        {},
      },
      { "CREATE TRIGGER r3 AFTER DELETE ON t UPDATE t SET b = 'z' WHERE a = 99", {} },
    }
    for _, c in ipairs(cases) do
      assert.same(c[2], flags(db, c[1]), c[1])
    end
    db:close()
  end)

  it("flags a statement each time it runs, a prepared one too", function()
    local db = open()
    assert.same({ "LIMIT" }, flags(db, "SELECT a FROM t LIMIT 1"))
    assert.same({ "LIMIT" }, flags(db, "SELECT a FROM t LIMIT 1"))
    local st = assert(db:prepare("SELECT a FROM t LIMIT ?"))
    st:rows({ 1 })()
    st:rows({ 1 })()
    assert.equal(2, #db:events())
    db:close()
  end)

  it("does not flag a keyword taken as a name", function()
    local db = open()
    assert.same({}, flags(db, "CREATE TABLE k (replace int, abort int)"))
    assert.same({}, flags(db, "SELECT replace, abort FROM k"))
    db:close()
  end)

  it("does not flag SQL/JSON's RETURNING", function()
    local db = open()
    assert.same({}, flags(db, "SELECT JSON_VALUE('1', '$' RETURNING INTEGER) FROM t"))
    assert.same({}, flags(db, "SELECT JSON_ARRAY(a RETURNING VARCHAR(9)) FROM t"))
    assert.same({ "RETURNING" }, flags(db, "DELETE FROM t WHERE a = 9 RETURNING a"))
    db:close()
  end)

  it(
    "flags PostgreSQL's forms of dynamic SQL, values that are no variables, and the text",
    function()
      local db = open()
      local text = "SELECT a FROM t WHERE a = ?"
      db:exec("PREPARE p FROM ?", { text })
      db:exec("EXECUTE p USING ?", { 1 })
      db:exec("DEALLOCATE PREPARE p")
      assert.same({}, db:events())
      assert.same(
        { "PREPARE FROM an expression" },
        flags(db, "PREPARE p FROM 'SELECT a FROM t LIMIT 1'")
      )
      assert.same({ "LIMIT" }, flags(db, "EXECUTE p"))
      assert.same({ "DEALLOCATE without PREPARE" }, flags(db, "DEALLOCATE p"))
      assert.same({ "PREPARE ... AS" }, flags(db, "PREPARE p AS SELECT a FROM t"))
      assert.same({ "EXECUTE name (...)" }, flags(db, "EXECUTE p ()"))
      db:exec("PREPARE q ATTRIBUTES ? FROM ?", { "SCROLL", text })
      assert.same({}, flags(db, "DECLARE c CURSOR WITH HOLD FOR q"))
      assert.same({ "USING an expression" }, flags(db, "OPEN c USING 1"))
      assert.same({}, flags(db, "ALLOCATE DESCRIPTOR d WITH MAX 3"))
      assert.same(
        { "DATA an expression" },
        flags(db, "SET DESCRIPTOR d VALUE 1 TYPE = 4, DATA = 5")
      )
      db:close()
    end
  )
end)
