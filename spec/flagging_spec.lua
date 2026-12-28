-- Flagging (the standard's F812): with PRAGMA flagging on, or open's flagging option, what
-- of a statement is not the standard's SQL gives a warning event, "non-standard SQL: ...";
-- the standard's SQL gives none (doc/sql.md#flagging). So do types the standard does not let
-- together (its F813): typeflag.lua.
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

describe("flagging by the catalog (F813)", function()
  local function typed(opts)
    local db = assert(flatql.open(":memory:", opts or { flagging = true }))
    assert(
      db:exec(
        "CREATE TABLE t (id integer PRIMARY KEY, name varchar(20), d date, b boolean,"
          .. " ts timestamp, r double precision, x varbinary(9), iy interval year, ids interval day, u)"
      )
    )
    assert(db:exec("INSERT INTO t (id, name, d, b) VALUES (5, '5', DATE '2026-01-01', TRUE)"))
    assert(db:exec("CREATE TABLE s (id integer, name varchar(20))"))
    assert(db:exec("CREATE FUNCTION f (a integer) RETURNS integer RETURN a"))
    assert(db:exec("CREATE FUNCTION g (a timestamp) RETURNS integer RETURN 1"))
    db:events()
    return db
  end

  it("flags types that do not go together", function()
    local db = typed()
    local cases = {
      -- comparisons
      { "SELECT id FROM t WHERE name = 5", { "character varying = integer" } },
      { "SELECT id FROM t WHERE id = '5'", { "integer = character" } },
      { "SELECT id FROM t WHERE d < '2026-01-01'", { "date < character" } },
      { "SELECT id FROM t WHERE d = ts", { "date = timestamp" } },
      { "SELECT id FROM t WHERE b = 1", { "boolean = integer" } },
      { "SELECT id FROM t WHERE id IS TRUE", { "integer IS boolean" } },
      {
        "SELECT id FROM t WHERE id IS DISTINCT FROM name",
        { "integer IS DISTINCT FROM character varying" },
      },
      { "SELECT id FROM t WHERE id IN (1, 'a')", { "integer IN character" } },
      { "SELECT id FROM t WHERE id IN (SELECT name FROM s)", { "integer IN character varying" } },
      { "SELECT id FROM t WHERE id > ALL (SELECT name FROM s)", { "integer > character varying" } },
      { "SELECT id FROM t WHERE id BETWEEN '1' AND 9", { "integer BETWEEN character" } },
      { "SELECT id FROM t WHERE (id, name) = (1, 2)", { "character varying = integer" } },
      { "SELECT id FROM t WHERE id LIKE '5%'", { "integer LIKE character" } },
      { "SELECT nullif(id, name) FROM t", { "integer = character varying" } },
      { "SELECT CASE id WHEN '5' THEN 1 END FROM t", { "integer = character" } },
      { "SELECT ARRAY[1] = ARRAY['a'] FROM t", { "integer[] = text[]" } },
      { "SELECT t.id FROM t JOIN s ON t.id = s.name", { "integer = character varying" } },
      -- operators
      { "SELECT name + 1 FROM t", { "character varying + integer" } },
      { "SELECT -name FROM t", { "- character varying" } },
      { "SELECT id || name FROM t", { "integer || character varying" } },
      { "SELECT d + 1, d - d FROM t", { "date + integer", "date - date" } },
      { "SELECT iy + ids FROM t", { "interval year + interval day" } },
      -- conditions
      { "SELECT id FROM t WHERE id", { "WHERE of type integer" } },
      { "SELECT t.id FROM t JOIN s ON t.id", { "ON of type integer" } },
      { "SELECT t.id FROM t JOIN s USING (id) WHERE t.id", { "WHERE of type integer" } },
      { "SELECT id FROM t GROUP BY id HAVING id", { "HAVING of type integer" } },
      { "SELECT count(*) FILTER (WHERE id) FROM t", { "FILTER of type integer" } },
      { "SELECT CASE WHEN id THEN 1 END FROM t", { "WHEN of type integer" } },
      { "SELECT id FROM t WHERE id AND b", { "an operand of AND of type integer" } },
      { "SELECT id FROM t WHERE NOT id", { "an operand of NOT of type integer" } },
      { "DELETE FROM s WHERE id", { "WHERE of type integer" } },
      -- arguments and casts
      { "SELECT upper(id) FROM t", { "upper() of integer" } },
      { "SELECT substring(id FROM 1 FOR 1) FROM t", { "substring() of integer" } },
      { "SELECT position('5' IN id) FROM t", { "position() of integer" } },
      { "SELECT sum(name) FROM t", { "sum() of character varying" } },
      { "SELECT f(name) FROM t", { "character varying for a parameter of type integer" } },
      { "SELECT CAST(b AS integer) FROM t", { "CAST of boolean to integer" } },
      { "SELECT CAST(r AS interval day) FROM t", { "CAST of double precision to interval day" } },
      -- one type of several
      {
        "SELECT id FROM t UNION SELECT name FROM t",
        { "UNION of types integer and character varying" },
      },
      { "VALUES (1), ('a')", { "VALUES of types integer and character" } },
      {
        "SELECT CASE WHEN b THEN id ELSE name END FROM t",
        { "CASE of types integer and character varying" },
      },
      {
        "SELECT coalesce(id, name) FROM t",
        { "coalesce() of types integer and character varying" },
      },
      -- values stored
      {
        "INSERT INTO s VALUES ('7', 8)",
        {
          "character for a column of type integer",
          "integer for a column of type character varying",
        },
      },
      {
        "INSERT INTO s (name) SELECT id FROM t",
        { "integer for a column of type character varying" },
      },
      {
        "UPDATE s SET id = name WHERE id = 99",
        { "character varying for a column of type integer" },
      },
      {
        "MERGE INTO s USING t ON s.id = t.id WHEN MATCHED THEN UPDATE SET name = t.id",
        { "integer for a column of type character varying" },
      },
      -- each time it runs, what several expressions share once
      { "SELECT id FROM t WHERE name = 5 AND name = 6", { "character varying = integer" } },
    }
    for _, c in ipairs(cases) do
      assert.same(c[2], flags(db, c[1]), c[1])
    end
    db:close()
  end)

  it("gives no warning for types that do, or that are not known", function()
    local db = typed()
    for _, sql in ipairs({
      "SELECT id FROM t WHERE id = r AND id < 1.5 AND name = 'a' AND b = TRUE AND b IS TRUE",
      "SELECT id FROM t WHERE d = DATE '2026-01-01' AND ts > CURRENT_TIMESTAMP",
      "SELECT id FROM t WHERE name = CAST(5 AS varchar(9)) AND CAST(name AS integer) = 5",
      "SELECT d + INTERVAL '1' DAY, ts - INTERVAL '1' HOUR, ids * 2, 2 * ids, ids / 2 FROM t",
      "SELECT (ts - ts) DAY TO SECOND, iy + iy, -ids, x || X'00', name || 'a' FROM t",
      "SELECT CAST(d AS timestamp), CAST(ts AS date), CAST(b AS varchar(5)) FROM t",
      "SELECT f(id), g(d), g(ts) FROM t",
      "SELECT id FROM t UNION SELECT r FROM t",
      "SELECT coalesce(id, 1.5), nullif(name, 'a'), abs(ids), octet_length(x) FROM t",
      "SELECT ARRAY(SELECT id FROM t) = ARRAY[5] FROM t",
      "SELECT u + 1, u || 'a', upper(u) FROM t WHERE u = 5 AND u = 'a' AND u",
      "SELECT id FROM t WHERE id = ? AND name = ? AND name IS NULL AND id = NULL",
      "INSERT INTO s VALUES (1.0, NULL)",
      "INSERT INTO s (id) SELECT r FROM t",
    }) do
      assert.same({}, flags(db, sql), sql)
    end
    db:close()
  end)

  it("flags a definition when it is made, not when it is used", function()
    local db = typed()
    local compared = { "character varying = integer" }
    local stored = { "integer for a column of type character varying" }
    for _, c in ipairs({
      { "CREATE VIEW v AS SELECT id FROM t WHERE name = 5", compared },
      {
        "CREATE FUNCTION same (a integer) RETURNS boolean RETURN a = '5'",
        { "integer = character" },
      },
      {
        "CREATE FUNCTION text_of (a integer) RETURNS varchar(9) RETURN a",
        { "integer for a result of type character varying" },
      },
      { "CREATE PROCEDURE p () BEGIN ATOMIC UPDATE s SET name = id; END", stored },
      { "CREATE TRIGGER r AFTER INSERT ON s FOR EACH ROW UPDATE t SET name = id", stored },
      { "CREATE TABLE c (a integer DEFAULT 'x')", { "character for a column of type integer" } },
      { "CREATE TABLE e (a varchar(9), CHECK (a = 5))", compared },
      { "CREATE TABLE k (a integer, g varchar(9) GENERATED ALWAYS AS (a + 1))", stored },
      {
        "ALTER TABLE k ADD COLUMN h varchar(9) DEFAULT 1",
        { "integer for a column of type character varying" },
      },
      -- of what was there nothing is said again
      { "ALTER TABLE e ADD COLUMN z integer", {} },
      { "SELECT id FROM v", {} },
      { "SELECT same(5), text_of(5) FROM t", {} },
      { "CALL p()", {} },
      { "INSERT INTO s VALUES (1, 'a')", {} },
      { "INSERT INTO e (a) VALUES ('a')", {} },
      { "INSERT INTO k (a) VALUES (1)", {} },
      { "DROP VIEW v", {} },
      -- one that does not plan yet is made as without flagging
      { "CREATE VIEW w AS SELECT a FROM later WHERE a = 'x'", {} },
      { "CREATE TABLE later (a integer)", {} },
      { "SELECT a FROM w", {} },
    }) do
      local sql = c[1]
      assert.same(c[2], flags(db, sql), sql)
    end
    assert.equal(0, #db:events())
    db:close()
  end)

  it("flags a prepared statement when it is planned, and what dynamic SQL runs", function()
    local db = typed()
    local st = assert(db:prepare("SELECT id FROM t WHERE name = 5"))
    st:rows()()
    assert.same(
      { { kind = "warning", message = "non-standard SQL: character varying = integer" } },
      db:events()
    )
    db:exec("PREPARE q FROM ?", { "SELECT id FROM t WHERE name = 5" })
    assert.same({}, db:events())
    assert.same({ "character varying = integer" }, flags(db, "EXECUTE q"))
    db:close()
  end)

  it("says nothing when it is off", function()
    local db = typed({})
    assert.same({}, flags(db, "SELECT id FROM t WHERE name = 5"))
    assert.same({}, flags(db, "CREATE VIEW v AS SELECT id FROM t WHERE name = 5"))
    db:close()
  end)

  -- The records of spec/standard/ that run, and what is flagged of their types: PostgreSQL's
  -- laxer rules, and none of the standard's SQL.
  it("flags nothing of the standard's tests but what the standard does not have", function()
    local check, sqltest = require("spec.standardcheck"), require("spec.sqltest")
    local TYPES = { "integer", "bigint", "numeric", "character", "text", "date", "time" }
    TYPES[#TYPES + 1], TYPES[#TYPES + 2] = "timestamp", "boolean"
    local got = {}
    for _, path in ipairs(check.files()) do
      local file = assert(io.open(path, "rb"))
      local records = sqltest.parse(file:read("*a"))
      file:close()
      local db, feature
      for _, r in ipairs(records) do
        if not db or r.feature and r.feature ~= feature then
          if db then
            db:close()
          end
          db, feature = assert(flatql.open(":memory:", { flagging = true })), r.feature
        end
        pcall(function()
          for _ in db:rows(r.sql) do
          end
        end)
        for _, ev in ipairs(db:events()) do
          local label = ev.message:match("^non%-standard SQL: (.*)")
          for _, t in ipairs(label and r.kind ~= "error" and TYPES or {}) do
            if label:find("%f[%w]" .. t .. "%f[%W]") then
              got[feature] = got[feature] or {}
              got[feature][label] = true
            end
          end
        end
      end
      db:close()
    end
    local list = {}
    for id, labels in pairs(got) do
      for label in pairs(labels) do
        list[#list + 1] = id .. " " .. label
      end
    end
    table.sort(list)
    assert.same({
      "E011-03 character for a column of type numeric",
      "F051-06 date + integer",
      "F052 timestamp - timestamp",
      "F054 date < timestamp",
      "F054 date = timestamp",
      "T211 character varying || integer",
      "T211 character || integer",
      "T211 integer || character",
      "T212 character varying || bigint",
      "T212 character varying || integer",
      "T212 character || bigint",
      "T212 character || integer",
      "T212 integer || character",
      "T214 character varying || bigint",
      "T214 character varying || integer",
      "T214 character || integer",
      "T214 integer || character",
      "T215 character varying || bigint",
      "T215 character varying || integer",
      "T215 character || bigint",
      "T215 character || integer",
      "T215 integer || character",
      "T216 character || integer",
      "T218 character || integer",
    }, list)
  end)
end)
