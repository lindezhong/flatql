-- The parser: statements as S-expressions against golden files (spec/golden/parser/),
-- errors with their place, and what later phases bring refused with UNSUPPORTED.
local P = require("flatql.parser")
local helpers = require("spec.helpers")

local function dump_all(sqls)
  local out = {}
  for _, sql in ipairs(sqls) do
    out[#out + 1] = "-- " .. sql:gsub("\n", " ")
    for _, s in ipairs(P.parse(sql)) do
      out[#out + 1] = P.dump(s)
    end
  end
  return table.concat(out, "\n") .. "\n"
end

local function err(sql)
  local ok, e = pcall(P.parse, sql)
  assert(not ok, "parsed: " .. sql)
  ---@cast e flatql.Error
  return ("%s %d:%d %s"):format(e.code, e.line or 0, e.col or 0, e.message)
end

describe("parser", function()
  it("parses expressions with SQLite's precedence (golden)", function()
    helpers.golden(
      "parser/expressions",
      dump_all({
        "SELECT 1 + 2 * 3 - 4 / 5 % 6",
        "SELECT a OR b AND NOT c = d",
        "SELECT NOT a = b, -a * b, - - 1, +x",
        "SELECT a || b || c, a < b = c > d",
        "SELECT a IS b, a IS NOT b, a IS DISTINCT FROM b, a IS NOT DISTINCT FROM b",
        "SELECT a ISNULL, a NOTNULL, a NOT NULL, a IS NULL, a IS NOT NULL",
        "SELECT a BETWEEN 1 AND 2 AND b, a NOT BETWEEN b + 1 AND c * 2",
        "SELECT a IN (1, 2), a NOT IN (), a IN ('x')",
        "SELECT a LIKE 'x%', a NOT GLOB '*' , a LIKE b ESCAPE '\\', a REGEXP b",
        'SELECT a COLLATE nocase = b, x COLLATE "rtrim"',
        "SELECT count(*), count(DISTINCT a), max(a, b, 3), f()",
        "SELECT 42, 4_2, 1.5, .5, 1e3, 0x10, 9007199254740991, 9007199254740992, 'it''s', x'00ff', NULL",
        "SELECT ?, ?, ?5, ?, :a, @b, :a, $c",
        'SELECT t.a, main.t.a, "q", "t"."a", [b], `c`',
        "SELECT replace, key, left.x FROM t", -- %fallback and JOIN_KW names
        "SELECT CASE a WHEN 1 THEN 'x' WHEN 2 THEN 'y' ELSE 'z' END, CASE WHEN a > 1 THEN b END",
        "SELECT CAST(a AS TEXT), CAST(1 + 2 AS DECIMAL(10, 2)), CAST(x AS DOUBLE PRECISION) || 'a'",
        "SELECT (a, b) = (1, 2), (a, b) IN ((1, 2), (3, 4)), ((1, 2)) < (3, 4)",
        "SELECT group_concat(a, ',' ORDER BY b DESC, c), count(DISTINCT a ORDER BY a)",
        "SELECT CURRENT_DATE, current_time, CURRENT_TIMESTAMP",
        "SELECT a -> '$.x', a ->> 'y' || 'z', a -> 'b' ->> 0, a || b -> c",
        "SELECT a = ANY (SELECT b FROM t), a <> ALL (VALUES (1)), (a, b) >= SOME (SELECT 1, 2) AND c",
        "SELECT substring(s FROM 2 FOR 3), substring(s FOR 2), substring(s, 2), position(a || 'x' IN b), overlay(s PLACING 'x' FROM 2 FOR 1)",
        "SELECT trim(LEADING 'x' FROM s), trim(FROM s), trim(BOTH s), trim(TRAILING s, 'y'), trim(leading), trim(s)",
        "SELECT a SIMILAR TO 'x%' AND b, a NOT SIMILAR TO b ESCAPE '#', similar = 1",
      })
    )
  end)

  it("parses statements (golden)", function()
    helpers.golden(
      "parser/statements",
      dump_all({
        "SELECT * FROM t",
        "SELECT DISTINCT t.*, a AS x, b y, c 'z' FROM main.notes AS n WHERE x > 1 GROUP BY a, b HAVING count(*) > 1 ORDER BY 1, a DESC, b ASC NULLS FIRST LIMIT 10 OFFSET 5",
        "SELECT a FROM t LIMIT 10, 5",
        "SELECT 1; ;; SELECT 2;",
        "INSERT INTO t VALUES (1, 'a'), (2, 'b')",
        "INSERT INTO sales.t (a, b) SELECT a, b FROM u WHERE a > 0",
        "INSERT INTO t DEFAULT VALUES",
        "UPDATE t SET a = a + 1, b = 'x' WHERE id = ?",
        "UPDATE main.t AS x SET a = 1",
        "DELETE FROM t WHERE a IS NULL",
        "INSERT INTO t DEFAULT VALUES RETURNING *, a + 1 AS b, c d",
        "UPDATE t SET a = 1 WHERE b RETURNING t.*",
        "DELETE FROM t RETURNING a",
        "INSERT OR IGNORE INTO t VALUES (1)",
        "REPLACE INTO main.t (a) SELECT 1",
        "UPDATE OR ROLLBACK t SET a = 1",
        "INSERT INTO t AS x (a) VALUES (1) ON CONFLICT (a, b COLLATE nocase DESC) WHERE a > 0 DO UPDATE SET n = excluded.n + x.n WHERE n < 5 ON CONFLICT DO NOTHING RETURNING *",
        "UPDATE t AS x SET a = u.a FROM u JOIN v USING (k) WHERE u.k = x.k RETURNING a ORDER BY u.a DESC LIMIT 2 OFFSET 1",
        "DELETE FROM t WHERE a > 0 ORDER BY b LIMIT 1, 2",
        "DELETE FROM t",
        "MERGE INTO main.t AS x USING s ON x.id = s.id WHEN MATCHED AND s.n > 0 THEN UPDATE SET n = s.n, (a, b) = (1, 2) WHEN MATCHED THEN DELETE WHEN NOT MATCHED BY SOURCE THEN DO NOTHING WHEN NOT MATCHED BY TARGET THEN INSERT (id, n) VALUES (s.id, s.n) WHEN NOT MATCHED THEN INSERT DEFAULT VALUES RETURNING merge_action(), x.*",
        "TRUNCATE t; TRUNCATE TABLE ONLY main.t *, u RESTART IDENTITY CASCADE; TRUNCATE t CONTINUE IDENTITY RESTRICT",
        "ALTER TABLE t ALTER COLUMN a SET DEFAULT -1; ALTER TABLE t ALTER a SET DEFAULT 1 + b; ALTER TABLE t ALTER a DROP DEFAULT; ALTER TABLE t ALTER a TYPE INTEGER; ALTER TABLE main.t ALTER COLUMN a SET DATA TYPE DECIMAL(10, 2) COLLATE nocase USING a * 2",
        "COMMENT ON TABLE main.t IS 'it''s'; COMMENT ON COLUMN t.a IS NULL; COMMENT ON COLUMN db.t.a IS ''; COMMENT ON VIEW v IS 'v'; COMMENT ON INDEX i IS 'i'; COMMENT ON TRIGGER tr ON main.t IS 'tr'; COMMENT ON FOREIGN TABLE f IS 'f'; COMMENT ON SERVER s IS 's'; COMMENT ON FOREIGN DATA WRAPPER w IS 'w'",
        "CREATE TABLE t (id int GENERATED BY DEFAULT AS IDENTITY (START 5 SEQUENCE NAME s2) PRIMARY KEY, b bigint GENERATED ALWAYS AS IDENTITY, c serial); INSERT INTO t (b) OVERRIDING SYSTEM VALUE VALUES (1); INSERT INTO t OVERRIDING USER VALUE SELECT 1, 2, 3",
        "ALTER TABLE t ALTER id ADD GENERATED ALWAYS AS IDENTITY (INCREMENT 2); ALTER TABLE t ALTER id SET GENERATED BY DEFAULT SET INCREMENT 3 RESTART WITH 9; ALTER TABLE t ALTER COLUMN id RESTART; ALTER TABLE t ALTER id DROP IDENTITY IF EXISTS; ALTER TABLE t ALTER id DROP IDENTITY; CREATE SEQUENCE s RESTART 4",
        "CREATE DOMAIN d AS int COLLATE nocase DEFAULT (1 + 1) CONSTRAINT nn NOT NULL CHECK (VALUE > 0); CREATE DOMAIN db.e text NULL; DROP DOMAIN IF EXISTS d, db.e CASCADE; DROP DOMAIN d RESTRICT; COMMENT ON DOMAIN d IS 'c'; SELECT CAST(x AS d)",
        "CREATE TYPE usd AS decimal(10, 2) FINAL CAST (SOURCE AS DISTINCT) WITH to_usd CAST (DISTINCT AS SOURCE) WITH amount; CREATE TYPE db.len AS integer; DROP TYPE usd; DROP TYPE db.len CASCADE; CREATE TABLE t (a db.len); SELECT CAST(x AS db.len)",
        "CREATE TYPE db.addr AS (street text COLLATE nocase, zip integer DEFAULT 7) INSTANTIABLE NOT FINAL; CREATE TYPE s UNDER addr NOT INSTANTIABLE NOT FINAL; SELECT NEW db.addr().zip(5).street, a.zip(), t.a.b.zip(x + 1).street(), (a).zip(1), l[1].zip() FROM t; UPDATE t SET a.zip = 5",
        "CREATE TYPE s UNDER db.addr AS (n int) FINAL; SELECT TREAT(a AS db.s).n(), a IS OF (s), a IS NOT OF (ONLY s, db.addr), a.SPECIFICTYPE, a.SPECIFICTYPE(), treat(1) FROM t",
        "CREATE TYPE p AS (n int) NOT FINAL METHOD m (a int, b text) RETURNS int SPECIFIC s SELF AS RESULT LANGUAGE SQL DETERMINISTIC RETURNS NULL ON NULL INPUT, STATIC METHOD o () RETURNS p, OVERRIDING METHOD v () RETURNS text, CONSTRUCTOR METHOD p (n int) RETURNS p SELF AS RESULT; SELECT NEW p(1).m(2, 'x'), db.p::o().n, p::o, (a AS p).m(1), f(a AS db.p, 2), a :: int FROM t",
        "CREATE METHOD m (a int) RETURNS int FOR db.p RETURN SELF.n + a; CREATE OR REPLACE STATIC METHOD o () FOR p BEGIN ATOMIC RETURN 1; END; CREATE SPECIFIC METHOD db.s RETURN 1; DROP METHOD m (int) FOR p CASCADE; DROP STATIC METHOD IF EXISTS o FOR db.p; DROP SPECIFIC METHOD s; CREATE CAST (p AS int) WITH METHOD m () FOR p; CREATE CAST (p AS text) WITH SPECIFIC METHOD s; SELECT method, static, constructor FROM t",
        "CREATE TABLE t OF db.a; CREATE TEMP TABLE IF NOT EXISTS t OF a (b WITH OPTIONS DEFAULT 1 NOT NULL, UNIQUE (b), c CHECK (c > 0)) USING csv; SELECT a FROM ONLY (db.t) AS x, only, ONLY u JOIN only ON 1; UPDATE ONLY (t) SET a = 1; DELETE FROM ONLY (t) WHERE a = 1; MERGE INTO ONLY (t) USING ONLY (u) ON 1 WHEN MATCHED THEN DELETE; TRUNCATE ONLY (t), u *",
        "ALTER TYPE db.a ADD ATTRIBUTE b varchar(5) DEFAULT 'x' COLLATE nocase CASCADE; ALTER TYPE a DROP ATTRIBUTE IF EXISTS b RESTRICT, ALTER ATTRIBUTE c SET DATA TYPE integer; ALTER TYPE a RENAME ATTRIBUTE b TO c; ALTER TYPE a RENAME TO b; ALTER TYPE a ADD OVERRIDING METHOD m (x integer) RETURNS integer; ALTER TYPE a DROP STATIC METHOD m (integer) RESTRICT; ALTER TYPE a DROP SPECIFIC METHOD m",
        "CREATE ORDERING FOR db.addr EQUALS ONLY BY STATE; CREATE ORDERING FOR a EQUALS ONLY BY STATE db.s; CREATE ORDERING FOR a ORDER FULL BY MAP WITH FUNCTION db.f (a); CREATE ORDERING FOR a ORDER FULL BY RELATIVE WITH SPECIFIC FUNCTION f; CREATE ORDERING FOR a EQUALS ONLY BY MAP WITH METHOD m () FOR a; DROP ORDERING FOR db.a RESTRICT; DROP ORDERING FOR a CASCADE; SELECT ordering, state, map, relative FROM t",
        "CREATE TRANSFORM FOR db.a g (TO SQL WITH FUNCTION f (integer), FROM SQL WITH SPECIFIC FUNCTION db.h) i (FROM SQL WITH METHOD m () FOR a); ALTER TRANSFORMS FOR a g (ADD (TO SQL WITH FUNCTION f), DROP (FROM SQL, TO SQL CASCADE)); DROP TRANSFORM g FOR a RESTRICT; DROP TRANSFORMS ALL FOR db.a CASCADE; SET DEFAULT TRANSFORM GROUP 'g'; SET TRANSFORM GROUP FOR TYPE db.a 'g'; SELECT CURRENT_DEFAULT_TRANSFORM_GROUP, CURRENT_TRANSFORM_GROUP_FOR_TYPE db.a AS x",
        "CREATE CAST (usd AS decimal(10, 2)) WITH SPECIFIC FUNCTION f AS ASSIGNMENT; CREATE CAST (integer AS db.len) WITH FUNCTION db.f (integer); DROP CAST (usd AS double precision); DROP CAST IF EXISTS (usd AS db.len) CASCADE; SELECT CAST(x AS usd)",
        "CREATE COLLATION c FOR sql_text FROM nocase; CREATE COLLATION IF NOT EXISTS db.c FROM db.b PAD SPACE; CREATE COLLATION c FROM rtrim NO PAD; DROP COLLATION c; DROP COLLATION IF EXISTS c, db.c CASCADE; SELECT a COLLATE db.c FROM t; CREATE TABLE t (a text COLLATE db.c)",
        "CREATE ASSERTION a CHECK (EXISTS (SELECT 1 FROM t)); CREATE ASSERTION db.b CHECK (1 = 1) INITIALLY DEFERRED; CREATE ASSERTION c CHECK (1 = 1) INITIALLY IMMEDIATE DEFERRABLE; DROP ASSERTION db.b CASCADE; DROP ASSERTION c RESTRICT",
        "ALTER DOMAIN d SET DEFAULT 1; ALTER DOMAIN d DROP DEFAULT; ALTER DOMAIN d SET NOT NULL; ALTER DOMAIN d DROP NOT NULL; ALTER DOMAIN d ADD CONSTRAINT c CHECK (VALUE < 9) NOT VALID; ALTER DOMAIN d ADD NOT NULL; ALTER DOMAIN d DROP CONSTRAINT IF EXISTS c CASCADE; ALTER DOMAIN d RENAME CONSTRAINT c TO e; ALTER DOMAIN d VALIDATE CONSTRAINT c; ALTER DOMAIN d RENAME TO e",
        "SELECT flatql.s.t.a, s.t.*, flatql.s.t.* FROM flatql.s.t; SET SCHEMA 'x'; SET CATALOG CURRENT_CATALOG; SET NAMES ?; SET COLLATION 'c' FOR utf8, sql_text; SET NO COLLATION; SELECT COLLATION FOR (a), a IS NFD NORMALIZED, NORMALIZE(a, NFC, 3) FROM t; DROP SCHEMA flatql.s",
        "SELECT DATE '2024-01-31', TIME(3) WITHOUT TIME ZONE '08:00', TIMESTAMP WITHOUT TIME ZONE '2024-01-31', TIMESTAMPTZ 'x', INTERVAL '1' DAY, INTERVAL '1:30' MINUTE TO SECOND(2), INTERVAL '100' DAY(3), INTERVAL '1' SECOND(3, 2), (a - b) DAY(3) TO HOUR, (a) MONTH, INTERVAL '1' YEAR TO MONTH, date, time FROM t; CREATE TABLE t (a TIMESTAMP(3) WITH TIME ZONE, b time without time zone, c interval); SELECT CAST(x AS timestamp(6) with time zone)",
        "SELECT EXTRACT(YEAR FROM d), EXTRACT('epoch' FROM t), EXTRACT(\"Day\" FROM t), extract(a, b), x AT TIME ZONE 'UTC' || y, x AT LOCAL, x at FROM t",
        "CREATE MATERIALIZED VIEW IF NOT EXISTS db.m (a, b) USING csv WITH (header = true) AS SELECT x, y FROM t WITH NO DATA; CREATE MATERIALIZED VIEW m AS SELECT 1 FROM t WITH DATA; CREATE MATERIALIZED VIEW m AS SELECT 1 FROM t WITH; REFRESH MATERIALIZED VIEW CONCURRENTLY db.m WITH NO DATA; REFRESH MATERIALIZED VIEW m WITH DATA; DROP MATERIALIZED VIEW IF EXISTS m, db.n CASCADE; ALTER MATERIALIZED VIEW IF EXISTS m RENAME TO n; ALTER MATERIALIZED VIEW m RENAME COLUMN a TO b; COMMENT ON MATERIALIZED VIEW m IS 'm'",
        "CREATE SEQUENCE s; CREATE TEMP SEQUENCE IF NOT EXISTS main.s AS integer INCREMENT BY -2 MINVALUE -10 NO MAXVALUE START WITH 3 CACHE 5 NO CYCLE OWNED BY t.c; CREATE SEQUENCE s INCREMENT 1 MAXVALUE 9 START 1 CYCLE OWNED BY NONE; ALTER SEQUENCE IF EXISTS db.s RESTART WITH 5 NO MINVALUE; ALTER SEQUENCE s RESTART; ALTER SEQUENCE s RENAME TO r; DROP SEQUENCE IF EXISTS s, db.r CASCADE; DROP SEQUENCE s RESTRICT; COMMENT ON SEQUENCE s IS 's'",
        "WITH c AS (SELECT 1 AS k) MERGE INTO t USING (SELECT k FROM c) AS v (id) ON t.id = v.id WHEN MATCHED THEN DO NOTHING; MERGE INTO t g USING generate_series(1, 2) ON true WHEN NOT MATCHED THEN INSERT VALUES (value)",
        [[CREATE TABLE IF NOT EXISTS notes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT NOT NULL,
            done BOOLEAN DEFAULT false,
            score REAL DEFAULT -1.5,
            price DECIMAL(10, 2) DEFAULT (0 + 1),
            tag VARCHAR(20) COLLATE nocase UNIQUE,
            CONSTRAINT k UNIQUE (title, tag DESC)
          ) USING csv WITH (delimiter = ';', header = 1)]],
        "CREATE TEMP TABLE t (a, b DOUBLE PRECISION, PRIMARY KEY (a, b))",
        "CREATE TABLE s.t (x) STRICT",
        "ANALYZE",
        "ANALYZE main.t",
        "CREATE FOREIGN DATA WRAPPER w HANDLER h VALIDATOR v OPTIONS (a 'x', \"B\" '1')",
        "CREATE FOREIGN DATA WRAPPER w NO HANDLER NO VALIDATOR",
        "ALTER FOREIGN DATA WRAPPER w NO VALIDATOR OPTIONS (ADD a 'x', SET b '2', DROP c, drop 'v')",
        "ALTER FOREIGN DATA WRAPPER w RENAME TO w2; DROP FOREIGN DATA WRAPPER IF EXISTS w, w2 CASCADE",
        "CREATE SERVER IF NOT EXISTS s TYPE 't' VERSION '1' FOREIGN DATA WRAPPER w OPTIONS (path 'db')",
        "ALTER SERVER s VERSION NULL OPTIONS (SET path 'x'); ALTER SERVER s RENAME TO s2",
        "DROP SERVER s RESTRICT",
        "CREATE USER MAPPING IF NOT EXISTS FOR PUBLIC SERVER s OPTIONS (u 'x')",
        "ALTER USER MAPPING FOR CURRENT_USER SERVER s OPTIONS (DROP u)",
        "DROP USER MAPPING IF EXISTS FOR bob SERVER s",
        "CREATE FOREIGN TABLE IF NOT EXISTS s.t (a INTEGER OPTIONS (column_name 'A') NOT NULL, b TEXT DEFAULT 'x', CHECK (a > 0)) SERVER srv OPTIONS (table_name 'x')",
        "ALTER FOREIGN TABLE IF EXISTS t OPTIONS (ADD x 'y', DROP z); ALTER FOREIGN TABLE t ALTER COLUMN a OPTIONS (SET column_name 'b')",
        "CREATE PROCEDURE p (a int, OUT b text, INOUT int DEFAULT 1) BEGIN ATOMIC SELECT a, $2; END; CALL p(1, c => 2, b => NULL); SELECT f(1, x => 2)",
        "CREATE PROCEDURE p (a int) INSERT INTO t VALUES (a); CREATE PROCEDURE q (OUT b int) LANGUAGE SQL SELECT 1",
        "CREATE PROCEDURE p (OUT a int) BEGIN ATOMIC DECLARE b, c int DEFAULT 2; DECLARE d int ARRAY; SET b = c + 1; SET d[b] = 3; SET p.a = b; END",
        "CREATE PROCEDURE p () BEGIN ATOMIC WHILE a < 3 DO SET a = a + 1; IF a = 2 THEN SELECT 1; ELSEIF b THEN SELECT 2; SELECT 3; ELSE CALL p(); END IF; END WHILE; END",
        "CREATE PROCEDURE p (OUT a int, OUT b text) BEGIN ATOMIC GET DIAGNOSTICS a = NUMBER, p.b = MORE; GET CURRENT DIAGNOSTICS CONDITION 1 b = MESSAGE_TEXT; GET DIAGNOSTICS b = ALL; GET DIAGNOSTICS b = ALL STATEMENT; GET DIAGNOSTICS b = ALL CONDITION; GET DIAGNOSTICS b = ALL CONDITION a; END",
        "CREATE PROCEDURE p (OUT a int, OUT b text) BEGIN ATOMIC DECLARE c SCROLL CURSOR FOR SELECT x, y FROM t; OPEN c; FETCH LAST FROM c INTO a, p.b; CLOSE c; END",
        "CREATE PROCEDURE q () BEGIN ATOMIC DECLARE c SCROLL CURSOR FOR SELECT x FROM t FOR UPDATE OF x, y; DECLARE d SENSITIVE CURSOR FOR SELECT x FROM t; END",
        "CREATE PROCEDURE r () DYNAMIC RESULT SETS 2 BEGIN ATOMIC DECLARE c CURSOR WITH RETURN WITH HOLD FOR SELECT x FROM t; ALLOCATE d CURSOR FOR PROCEDURE s.q; ALLOCATE e FOR PROCEDURE SPECIFIC PROCEDURE q1; END",
        "PREPARE p FROM 'SELECT ?'",
        "PREPARE GLOBAL 'p' FROM 'SELECT ' || '1'",
        "PREPARE p (integer, text) AS SELECT a FROM t WHERE a = $2",
        "EXECUTE p USING 1, 'x'",
        "EXECUTE LOCAL ?",
        "EXECUTE p (1, 2)",
        "EXECUTE IMMEDIATE 'DROP TABLE t'",
        "DEALLOCATE PREPARE 'p'",
        "PREPARE p ATTRIBUTES 'SCROLL' FROM 'SELECT 1'",
        "DECLARE c SCROLL CURSOR WITH HOLD FOR p",
        "ALLOCATE GLOBAL 'c' INSENSITIVE NO SCROLL CURSOR WITHOUT HOLD WITH RETURN FOR LOCAL 'p'",
        "OPEN 'c' USING 1, 'x'",
        "FETCH PRIOR FROM GLOBAL ?",
        "CLOSE 'c'",
        "ALLOCATE SQL DESCRIPTOR GLOBAL 'd' WITH MAX 5",
        "DEALLOCATE DESCRIPTOR d",
        "DEALLOCATE descriptor",
        "GET DESCRIPTOR d n = COUNT, p.k = KEY_TYPE",
        "GET SQL DESCRIPTOR 'd' VALUE 1 n = NAME",
        "SET DESCRIPTOR d COUNT = 2",
        "SET DESCRIPTOR d VALUE ? TYPE = 4, DATA = ?",
        "DESCRIBE p USING DESCRIPTOR d",
        "DESCRIBE INPUT 'p' USING SQL DESCRIPTOR 'd' WITH NESTING",
        "DESCRIBE CURSOR c STRUCTURE USING DESCRIPTOR d WITHOUT NESTING",
        "EXECUTE p INTO DESCRIPTOR d USING DESCRIPTOR e",
        "OPEN c USING SQL DESCRIPTOR d",
        "FETCH c INTO DESCRIPTOR d",
        "EXECUTE p INTO x, q.y, z[2] USING 1, ?",
        "DELETE FROM t WHERE CURRENT OF GLOBAL 'c'",
        "DEALLOCATE ALL",
        "CREATE PROCEDURE s () NEW SAVEPOINT LEVEL SQL SECURITY DEFINER BEGIN ATOMIC SAVEPOINT a; CREATE TABLE z (a int); ROLLBACK TO a; RELEASE a; END",
        "SET TIME ZONE INTERVAL '+02:00' HOUR TO MINUTE; SET TIME ZONE LOCAL; SET TIME ZONE -3",
        "SET PATH 'a, b'; CREATE SCHEMA s PATH a, flatql.b CREATE FUNCTION f () RETURNS int RETURN g(); SELECT a.f(1, x => 2), flatql.a.f(), c.d.size() FROM a.g(1)",
        "CREATE FUNCTION f (n int) RETURNS TABLE (a int, b varchar(5)) RETURN TABLE (SELECT x, y FROM t)",
        "SELECT a FROM TABLE (f(1)) AS t (a, b), g(n => t.a)",
        "CREATE TABLE t (a UNIQUE NULLS NOT DISTINCT, b UNIQUE NULLS DISTINCT, UNIQUE NULLS NOT DISTINCT (a, b)); CREATE UNIQUE INDEX i ON t (a) NULLS NOT DISTINCT WHERE a > 0; ALTER TABLE t ADD UNIQUE NULLS NOT DISTINCT (a); SELECT UNIQUE NULLS NOT DISTINCT (SELECT 1)",
        "ALTER TABLE t ADD PRIMARY KEY (a, b DESC); ALTER TABLE t ADD CONSTRAINT u UNIQUE (a) DEFERRABLE INITIALLY DEFERRED; ALTER TABLE t ADD CONSTRAINT f FOREIGN KEY (a) REFERENCES p (b); ALTER TABLE t DROP CONSTRAINT u CASCADE",
        "CREATE TABLE t (a CHECK (a > 0) NOT ENFORCED REFERENCES p ENFORCED); "
          .. "ALTER TABLE t ADD FOREIGN KEY (a) REFERENCES p NOT ENFORCED; "
          .. "ALTER TABLE t ALTER CONSTRAINT c NOT ENFORCED; "
          .. "ALTER TABLE t ALTER CONSTRAINT c ENFORCED",
        "ALTER FOREIGN TABLE t ADD COLUMN d TEXT OPTIONS (column_name 'D'); ALTER TABLE t OPTIONS (x 'y')",
        "DROP FOREIGN TABLE IF EXISTS t, s.u CASCADE",
        'IMPORT FOREIGN SCHEMA main FROM SERVER s INTO local; IMPORT FOREIGN SCHEMA "Remote" LIMIT TO (a, "B") FROM SERVER s INTO main OPTIONS (import_default \'true\')',
        "IMPORT FOREIGN SCHEMA r EXCEPT (x) FROM SERVER s INTO l",
        "EXPLAIN QUERY PLAN SELECT * FROM t WHERE a = 1",
        "EXPLAIN QUERY PLAN WITH c AS (SELECT 1) DELETE FROM t WHERE a IN c",
        "CREATE TABLE t (a INTEGER, b, PRIMARY KEY (a, b)) STRICT, WITHOUT ROWID",
        "SELECT * FROM t, LATERAL (SELECT t.a) AS s (x) LEFT JOIN LATERAL json_each(t.b) j ON true",
        "SELECT * FROM generate_series(1, 3) WITH ORDINALITY AS g (v, n), lateral, lateral l",
        "DROP TABLE t",
        "DROP TABLE IF EXISTS sales.t",
        "USE sales",
        "CREATE DATABASE sales; CREATE DATABASE IF NOT EXISTS 'x y'",
        "DROP DATABASE sales; DROP DATABASE IF EXISTS x",
        "ATTACH DATABASE '/data/a' AS a; ATTACH ? AS \"b c\"; DETACH a; DETACH DATABASE b",
        "SELECT * FROM a, b ON a.x = b.x JOIN c USING (x, y) CROSS JOIN d AS dd",
        "SELECT * FROM a AS x LEFT JOIN b y ON x.k = y.k NATURAL RIGHT OUTER JOIN c",
        "SELECT * FROM FINAL TABLE (INSERT INTO t (a) VALUES (1)) AS n (x); SELECT 1 FROM OLD TABLE (DELETE FROM t WHERE a = 1)",
        "SELECT * FROM z, a AS x PARTITION BY (x.p, q) FULL JOIN b PARTITION BY (r) ON x.k = b.k LEFT JOIN c PARTITION BY (d) USING (e)",
        "SELECT * FROM a FULL JOIN b, c INNER JOIN d ON 1 LEFT OUTER JOIN e USING (k)",
        "SELECT (SELECT max(x) FROM u WHERE u.k = t.k), EXISTS (SELECT 1), NOT EXISTS (SELECT 2)",
        "SELECT * FROM t WHERE a IN (SELECT b FROM u) AND (a, b) NOT IN v AND c IN main.w",
        "SELECT * FROM (SELECT 1 AS a) AS s, (VALUES (1, 2), (3, 4)) v",
        "SELECT * FROM (SELECT 1, 2) AS s (a, b), t AS x (c) JOIN json_each(?) j (k, v) ON 1",
        "SELECT a FROM t UNION ALL SELECT b FROM u INTERSECT VALUES (1) EXCEPT SELECT 2",
        "SELECT a FROM t UNION SELECT b FROM u ORDER BY 1 DESC LIMIT 3",
        "SELECT a, b, grouping(a, b) FROM t GROUP BY ROLLUP (a, (b, c)), CUBE (d), GROUPING SETS (a, (), (b), ROLLUP (e))",
        "SELECT 1 FROM t GROUP BY DISTINCT (), GROUPING SETS (a, a); SELECT 1 FROM t GROUP BY rollup, cube",
        "SELECT a FROM t INTERSECT ALL SELECT b FROM u EXCEPT ALL VALUES (1) UNION DISTINCT SELECT 2 EXCEPT DISTINCT SELECT 3",
        "SELECT a FROM t ORDER BY a OFFSET 2 ROWS FETCH NEXT 3 ROWS ONLY",
        "SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY a), MEDIAN() within group (order by b + 1) FILTER (WHERE c) OVER w FROM t",
        "SELECT a FROM t ORDER BY a FETCH FIRST ROW WITH TIES OFFSET 1 ROW",
        "SELECT a FROM t offset LIMIT ALL OFFSET 1; SELECT 1 offset; SELECT 1 OFFSET 2",
        "VALUES (1, 'a'), (2, 'b')",
        "CREATE TABLE t (a INT CONSTRAINT pos CHECK (a > 0) CHECK ( a < 10 ), b, CHECK (a < b))",
        "CREATE TEMP VIEW IF NOT EXISTS v (x, y) AS SELECT a, b FROM t UNION SELECT 1, 2",
        "CREATE VIEW s.v AS VALUES (1)",
        "DROP VIEW v",
        "DROP VIEW IF EXISTS s.v",
        "BEGIN",
        "BEGIN IMMEDIATE TRANSACTION ISOLATION LEVEL READ COMMITTED",
        "BEGIN EXCLUSIVE; BEGIN DEFERRED ISOLATION LEVEL SERIALIZABLE",
        "COMMIT; END TRANSACTION; ROLLBACK; ROLLBACK TRANSACTION",
        "SAVEPOINT a; RELEASE a; RELEASE SAVEPOINT b; ROLLBACK TO a; ROLLBACK TRANSACTION TO SAVEPOINT b",
        "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ",
        "START TRANSACTION DIAGNOSTICS SIZE 3, READ ONLY; SET SESSION CHARACTERISTICS AS TRANSACTION DIAGNOSTICS SIZE 5",
        "SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL READ UNCOMMITTED",
        "PRAGMA table_list; PRAGMA main.table_info(t); PRAGMA table_info('t')",
        "PRAGMA busy_timeout = -5; PRAGMA foreign_keys = off; PRAGMA isolation_level = 'read committed'",
        "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 5) SELECT n FROM c",
        "WITH a AS MATERIALIZED (SELECT 1), b(x, y) AS NOT MATERIALIZED (VALUES (1, 2)) SELECT * FROM a, b",
        "SELECT (WITH x AS (SELECT 1) SELECT * FROM x), EXISTS (WITH y AS (SELECT 2) SELECT * FROM y)",
        "SELECT * FROM (WITH x AS (SELECT 1) SELECT * FROM x) WHERE 1 IN (WITH y AS (SELECT 1) SELECT * FROM y)",
        "WITH x AS (SELECT 1) INSERT INTO t SELECT * FROM x; INSERT INTO t WITH x AS (SELECT 2) SELECT * FROM x",
        "WITH x AS (SELECT 1) UPDATE t SET a = (SELECT * FROM x); WITH x AS (SELECT 1) DELETE FROM t WHERE a IN x",
        "SELECT row_number() OVER (), sum(a) FILTER (WHERE a > 1) OVER w, count(*) FILTER (WHERE b) FROM t WINDOW w AS (PARTITION BY b ORDER BY a DESC NULLS LAST)",
        "SELECT sum(a) OVER (w ROWS BETWEEN 2 PRECEDING AND CURRENT ROW EXCLUDE TIES), avg(a) OVER (ORDER BY a RANGE 1.5 PRECEDING) FROM t WINDOW w AS (ORDER BY a)",
        "SELECT sum(a - value_of(a AT CURRENT_ROW - 1, 0) + row_number(frame_row)) OVER (ORDER BY a) FROM t",
        "SELECT first_value(a) OVER (GROUPS BETWEEN UNBOUNDED PRECEDING AND 1 FOLLOWING EXCLUDE NO OTHERS), lag(a) OVER (ORDER BY a ROWS UNBOUNDED PRECEDING EXCLUDE CURRENT ROW), last_value(a) OVER (ORDER BY a GROUPS 1 PRECEDING EXCLUDE GROUP) FROM t",
        "SELECT window, over, filter FROM t AS window WHERE over = filter",
        "SELECT * FROM t AS q MATCH_RECOGNIZE (PARTITION BY a, q.b ORDER BY c DESC NULLS LAST MEASURES match_number() AS n, prev(last(x.c, 1), 2) AS p, count(x.*) AS k ONE ROW PER MATCH AFTER MATCH SKIP TO FIRST y PATTERN (^ x?? (y | z{2,3}?)+ PERMUTE(x, y z){,4} () x{5}$) SUBSET u = (x, y) DEFINE x AS c > ?, y AS TRUE) AS m (d, e) JOIN s ON TRUE",
        "SELECT * FROM t MATCH_RECOGNIZE (MEASURES FINAL last(x.c) AS l, RUNNING count(*) AS n ALL ROWS PER MATCH OMIT EMPTY MATCHES PATTERN (x {- y+ -}) DEFINE x AS TRUE)",
        "SELECT * FROM TABLE (f(t => TABLE (s.emp) AS e (a, b) PARTITION BY (a, e.b) ORDER BY (b DESC NULLS LAST, a), n => 1)) AS x (c), g(TABLE (SELECT 1) PARTITION BY (), h(1) ORDER BY k, TABLE (h(2)) PRUNE WHEN EMPTY, TABLE (t) prune PARTITION BY a KEEP WHEN EMPTY ORDER BY a, h(3) KEEP WHEN EMPTY, DESCRIPTOR (a, bc double precision, d numeric(3, 1) ARRAY), CAST (NULL AS DESCRIPTOR) COPARTITION (a, s.b), (c, d, e))",
        "CREATE FUNCTION f (t TABLE, u TABLE NO PASS THROUGH WITH ROW SEMANTICS, v TABLE PASS THROUGH WITH SET SEMANTICS PRUNE ON EMPTY, d DESCRIPTOR DEFAULT DESCRIPTOR (a, b integer), n integer DEFAULT 1) RETURNS TABLE PRIVATE DATA (k integer DEFAULT 0, s varchar(9)) DESCRIBE WITH PROCEDURE lib.p1 (integer, text) START WITH SPECIFIC PROCEDURE p2 FULFILL WITH PROCEDURE p3 FINISH WITH ROUTINE p4",
        "CREATE FUNCTION f (d DESCRIPTOR DEFAULT NULL) RETURNS ONLY PASS THROUGH FULFILL WITH PROCEDURE p",
        "CREATE PROCEDURE p (a varchar(9), b varchar(9), n integer, INOUT status char(5)) BEGIN ATOMIC FETCH FROM PTF a INTO DESCRIPTOR PTF b; COPY PTF a TO PTF b; COPY d VALUE n (NAME, TYPE) TO PTF b VALUE 2; COPY PTF p.a VALUE 1 (DATA) TO PTF 'x' VALUE p.n; SET DESCRIPTOR PTF b VALUE 1 NAME = 'x', TYPE = 4; GET DESCRIPTOR PTF b n = COUNT; GET DESCRIPTOR ptf n = COUNT; PIPE ROW PTF b; END",
        "SELECT m OVER w, m OVER (w MEASURES first(x.a) AS m ROWS BETWEEN CURRENT ROW AND 2 FOLLOWING PATTERN (x+) DEFINE x AS TRUE), a over FROM t WINDOW w AS (ORDER BY a MEASURES last(a) AS m ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING AFTER MATCH SKIP TO x SEEK PATTERN (x y) DEFINE y AS TRUE)",
        "SELECT match_recognize.a FROM t match_recognize (a, b), u AS match_recognize",
      })
    )
  end)

  it("keeps each statement's text and its number of parameters", function()
    local s = P.parse("select ?, :a; delete from t where x = ?3")
    assert.are.equal("select ?, :a", s[1].sql)
    assert.are.equal(2, s[1].nparams)
    assert.are.equal("delete from t where x = ?3", s[2].sql)
    assert.are.equal(3, s[2].nparams)
    -- A first argument read again as an ordinary call's (substring, trim, position, overlay
    -- try the standard's forms first) keeps its parameters' numbers.
    local q = P.parse("select substring(?, 2), trim(:a, ?), ?, :a")[1]
    assert.are.equal(4, q.nparams)
    assert.are.same({ 1, 3 }, { q.columns[1].expr.args[1].index, q.columns[2].expr.args[2].index })
    assert.are.equal(2, q.columns[4].expr.index)
  end)

  it("says where the syntax is wrong", function()
    assert.are.equal('SYNTAX 1:10 near "t": syntax error', err("SELECT * t; FORM"))
    assert.are.equal('SYNTAX 1:15 near "t": syntax error', err("SELECT a FORM t"))
    assert.are.equal("SYNTAX 1:9 incomplete input", err("SELECT ("))
    assert.are.equal('SYNTAX 1:8 near "t": syntax error', err("DELETE t\nWHERE x"))
    assert.are.equal(
      "SYNTAX 1:8 hex literal too big: 0x20000000000000",
      err("SELECT 0x20000000000000")
    )
    assert.are.equal("RANGE 1:8 variable number must be between ?1 and ?32766", err("SELECT ?0"))
    assert.are.equal("ERROR 1:17 unknown join type: LEFT b", err("SELECT * FROM a LEFT b JOIN c"))
    assert.are.equal(
      "ERROR 1:15 sum() is not an ordered-set aggregate",
      err("SELECT sum(1) WITHIN GROUP (ORDER BY a)")
    )
    assert.are.equal(
      "ERROR 1:29 DISTINCT not allowed on ordered-set aggregate median()",
      err("SELECT median(DISTINCT 0.5) WITHIN GROUP (ORDER BY a)")
    )
    assert.are.equal(
      'SYNTAX 1:29 near "WITHIN": syntax error',
      err("SELECT median(a ORDER BY a) WITHIN GROUP (ORDER BY a)")
    )
    assert.are.equal(
      "ERROR 1:16 all VALUES must have the same number of terms",
      err("VALUES (1, 2), (3)")
    )
    assert.are.equal(
      "ERROR 1:21 ORDER BY clause should come after UNION ALL not before",
      err("SELECT 1 ORDER BY 1 UNION ALL SELECT 2")
    )
    assert.are.equal(
      "ERROR 1:18 LIMIT clause should come after EXCEPT not before",
      err("SELECT 1 LIMIT 1 EXCEPT SELECT 2")
    )
    assert.are.equal('SYNTAX 1:12 near "ORDER": syntax error', err("VALUES (2) ORDER BY 1"))
    -- IMPORT FOREIGN SCHEMA: the server and the local schema are required (gram.y).
    assert.are.equal(
      'SYNTAX 1:30 near "s": syntax error',
      err("IMPORT FOREIGN SCHEMA r FROM s INTO l")
    )
    assert.are.equal(
      "SYNTAX 1:43 incomplete input",
      err("IMPORT FOREIGN SCHEMA r FROM SERVER s INTO")
    )
    assert.are.equal(
      'SYNTAX 1:35 near ")": syntax error',
      err("IMPORT FOREIGN SCHEMA r LIMIT TO () FROM SERVER s INTO l")
    )
    assert.are.equal(
      "ERROR 1:26 too many grouping sets present (maximum 4096)",
      err("SELECT 1 FROM t GROUP BY CUBE (a, b, c, d, e, f, g, h, i, j, k, l, m)")
    )
    assert.are.equal(
      "ERROR 1:17 WITH TIES cannot be specified without ORDER BY clause",
      err("SELECT a FROM t FETCH FIRST 2 ROWS WITH TIES")
    )
    assert.are.equal(
      'SYNTAX 1:25 near "FETCH": syntax error',
      err("SELECT a FROM t LIMIT 1 FETCH FIRST 1 ROW ONLY")
    )
    assert.are.equal(
      'SYNTAX 1:43 near "ROW": syntax error',
      err("DELETE FROM t ORDER BY a LIMIT 1 OFFSET 1 ROW")
    )
    assert.are.equal(
      "ERROR 1:1 parameters are not allowed in views",
      err("CREATE VIEW v AS SELECT ?")
    )
    assert.are.equal("ERROR 1:17 unknown join type: outer", err("SELECT * FROM a outer JOIN b"))
    assert.are.equal(
      "ERROR 1:17 a NATURAL join may not have an ON or USING clause",
      err("SELECT * FROM a NATURAL JOIN b ON 1")
    )
    assert.are.equal("ERROR 1:17 a JOIN clause is required before ON", err("SELECT * FROM a ON 1"))
    assert.are.equal(
      "ERROR 1:23 duplicate WITH table name: X",
      err("WITH x AS (SELECT 1), X AS (SELECT 2) SELECT 3")
    )
    assert.are.equal(
      'SYNTAX 1:22 near "DROP": syntax error',
      err("WITH x AS (SELECT 1) DROP TABLE t")
    )
    assert.are.equal(
      "ERROR 1:32 unsupported frame specification",
      err("SELECT sum(a) OVER (ORDER BY a ROWS BETWEEN CURRENT ROW AND 1 PRECEDING) FROM t")
    )
    assert.are.equal(
      "ERROR 1:8 ORDER BY may not be used with non-aggregate sum()",
      err("SELECT sum(a ORDER BY a) OVER () FROM t")
    )
    assert.are.equal(
      'SYNTAX 1:60 near "PRECEDING": syntax error',
      err("SELECT sum(a) OVER (ROWS BETWEEN 1 PRECEDING AND UNBOUNDED PRECEDING) FROM t")
    )
    assert.are.equal(
      'ERROR 1:34 table "t" has more than one primary key',
      err("CREATE TABLE t (a PRIMARY KEY, b PRIMARY KEY)")
    )
    -- parse.y upsert: none after DEFAULT VALUES, one without a target ends the list, and
    -- INSERT ... SELECT ... FROM t ON CONFLICT reads ON as a join's
    assert.are.equal(
      'SYNTAX 1:30 near "ON": syntax error',
      err("INSERT INTO t DEFAULT VALUES ON CONFLICT DO NOTHING")
    )
    assert.are.equal(
      'SYNTAX 1:49 near "ON": syntax error',
      err("INSERT INTO t VALUES (1) ON CONFLICT DO NOTHING ON CONFLICT (a) DO NOTHING")
    )
    assert.are.equal(
      'SYNTAX 1:43 near "DO": syntax error',
      err("INSERT INTO t SELECT a FROM u ON CONFLICT DO NOTHING")
    )
    assert.are.equal('SYNTAX 1:11 near "FOO": syntax error', err("INSERT OR FOO INTO t VALUES (1)"))
    assert.are.equal('SYNTAX 1:12 near "SCHEMA": syntax error', err("COMMENT ON SCHEMA s IS 'x'"))
    assert.are.equal('SYNTAX 1:23 near "1": syntax error', err("COMMENT ON TABLE t IS 1"))
    assert.are.equal('SYNTAX 1:23 near "IS": syntax error', err("COMMENT ON TRIGGER tr IS 'x'"))
    assert.are.equal(
      "ERROR 1:31 conflicting or redundant options",
      err("CREATE SEQUENCE s INCREMENT 1 INCREMENT 2")
    )
    assert.are.equal(
      'ERROR 1:29 invalid input syntax for type bigint: "1.5"',
      err("CREATE SEQUENCE s INCREMENT 1.5")
    )
    assert.are.equal(
      'ERROR 1:29 value "9007199254740992" is out of range for type bigint',
      err("CREATE SEQUENCE s INCREMENT 9007199254740992")
    )
    assert.are.equal(
      "ERROR 1:31 multiple default expressions",
      err("CREATE DOMAIN d int DEFAULT 1 CONSTRAINT x DEFAULT 2")
    )
    assert.are.equal(
      "ERROR 1:30 specifying constraint deferrability not supported for domains",
      err("CREATE DOMAIN d int NOT NULL NOT DEFERRABLE")
    )
    assert.are.equal(
      "SYNTAX 1:32 constraint declared INITIALLY DEFERRED must be DEFERRABLE",
      err("CREATE ASSERTION a CHECK (1=1) INITIALLY DEFERRED NOT DEFERRABLE")
    )
    assert.are.equal(
      "ERROR 1:21 specifying GENERATED not supported for domains",
      err("CREATE DOMAIN d int GENERATED ALWAYS AS (1)")
    )
    assert.are.equal(
      "ERROR 1:29 NOT NULL constraints cannot be marked NOT VALID",
      err("ALTER DOMAIN d ADD NOT NULL NOT VALID")
    )
    assert.are.equal('SYNTAX 1:13 near "DOMAIN": syntax error', err("CREATE TEMP DOMAIN d int"))
    assert.are.equal('SYNTAX 1:29 near "DAY": syntax error', err("SELECT INTERVAL '1' HOUR TO DAY"))
    assert.are.equal(
      'SYNTAX 1:28 near "MONTH": syntax error',
      err("SELECT INTERVAL '1' DAY TO MONTH")
    )
    assert.are.equal(
      "ERROR 1:1 materialized views may not be defined using bound parameters",
      err("CREATE MATERIALIZED VIEW m AS SELECT ?")
    )
    assert.are.equal(
      'SYNTAX 1:13 near "MATERIALIZED": syntax error',
      err("CREATE TEMP MATERIALIZED VIEW m AS SELECT 1")
    )
    assert.are.equal(
      "UNSUPPORTED 1:27 ALTER MATERIALIZED VIEW other than RENAME is not supported",
      err("ALTER MATERIALIZED VIEW m SET TABLESPACE x")
    )
    assert.are.equal(
      "ERROR 1:19 invalid sequence option SEQUENCE NAME",
      err("CREATE SEQUENCE s SEQUENCE NAME t")
    )
    assert.are.equal(
      'ERROR 1:52 multiple identity specifications for column "a" of table "t"',
      err("CREATE TABLE t (a int GENERATED ALWAYS AS IDENTITY GENERATED BY DEFAULT AS IDENTITY)")
    )
    assert.are.equal(
      'ERROR 1:52 both default and identity specified for column "a" of table "t"',
      err("CREATE TABLE t (a int GENERATED ALWAYS AS IDENTITY DEFAULT 1)")
    )
    assert.are.equal(
      'ERROR 1:30 both identity and generation expression specified for column "a" of table "t"',
      err("CREATE TABLE t (a int AS (1) GENERATED ALWAYS AS IDENTITY)")
    )
    assert.are.equal(
      'ERROR 1:27 sequence option "as" not supported here',
      err("ALTER TABLE t ALTER a SET AS integer")
    )
    assert.are.equal(
      'SYNTAX 1:20 near "EXPLAIN": syntax error',
      err("EXPLAIN QUERY PLAN EXPLAIN QUERY PLAN SELECT 1")
    )
    assert.are.equal('SYNTAX 1:15 near "SELECT": syntax error', err("EXPLAIN QUERY SELECT 1"))
    -- gram.y generic_option_arg: a string constant only.
    assert.are.equal(
      'SYNTAX 1:51 near "1": syntax error',
      err("CREATE SERVER s FOREIGN DATA WRAPPER w OPTIONS (a 1)")
    )
    assert.are.equal(
      'SYNTAX 1:13 near "SERVER": syntax error',
      err("CREATE TEMP SERVER s FOREIGN DATA WRAPPER w")
    )
    assert.are.equal(
      'SYNTAX 1:29 near "ON": syntax error',
      err("CREATE TABLE t (a CHECK (a) ON CONFLICT IGNORE)")
    )
  end)

  it("refuses what it does not support", function()
    local cases = {
      {
        "CREATE VIRTUAL TABLE t USING fts5 (a)",
        "virtual tables is not supported",
      },
      { "EXPLAIN SELECT 1", "EXPLAIN without QUERY PLAN is not supported" },
      {
        "ALTER FOREIGN DATA WRAPPER w CONNECTION f",
        "CONNECTION of a foreign-data wrapper is not supported",
      },
      { "ALTER SERVER s OWNER TO bob", "OWNER TO of a server is not supported" },
    }
    for _, c in ipairs(cases) do
      local ok, e = pcall(P.parse, c[1])
      assert(not ok, c[1])
      ---@cast e flatql.Error
      assert.are.equal("UNSUPPORTED", e.code, c[1])
      assert.are.equal(c[2], e.message, c[1])
    end
  end)
end)
