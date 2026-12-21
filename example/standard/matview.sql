-- Materialized views: a query's rows kept in a file of the database, as a table's, until
-- REFRESH runs the query again (PostgreSQL's CREATE MATERIALIZED VIEW).

CREATE MATERIALIZED VIEW best (course, seconds) AS
  SELECT course, min(seconds) FROM runs GROUP BY course;
SELECT * FROM best ORDER BY course;
-- course | seconds
-- hill   | 1655
-- park   | 1490

-- The rows stay as they were made: a new run changes nothing until REFRESH.
INSERT INTO runs VALUES ('eve', 'red', 'park', 1450);
SELECT seconds FROM best WHERE course = 'park';
-- seconds
-- 1490
REFRESH MATERIALIZED VIEW best;
SELECT seconds FROM best WHERE course = 'park';
-- seconds
-- 1450

-- Only REFRESH writes it.
DELETE FROM best;
-- error: cannot change materialized view "best"

-- WITH NO DATA: made empty, and not read until a REFRESH fills it.
CREATE MATERIALIZED VIEW teams AS
  SELECT team, count(*) AS runs FROM runs GROUP BY team WITH NO DATA;
SELECT * FROM teams;
-- error: materialized view "teams" has not been populated
REFRESH MATERIALIZED VIEW teams;
SELECT * FROM teams ORDER BY team;
-- team  | runs
-- blue  | 3
-- green | 1
-- red   | 4

-- flatql.tables keeps its query, the file its rows.
SELECT name, type, sql, populated FROM flatql.tables WHERE type = 'matview';
-- name  | type    | sql                                                                                                      | populated
-- best  | matview | CREATE MATERIALIZED VIEW best (course, seconds) AS SELECT course, min(seconds) FROM runs GROUP BY course | true
-- teams | matview | CREATE MATERIALIZED VIEW teams (team, runs) AS SELECT team, count(*) AS runs FROM runs GROUP BY team     | true
SELECT name, type, file IS NOT NULL AS has_file FROM flatql.table_list WHERE type = 'matview';
-- name  | type    | has_file
-- best  | matview | 1
-- teams | matview | 1
