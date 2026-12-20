-- A foreign table: rows its wrapper gives, read at each statement. textkit's lines_fdw (a
-- wrapper of the example extension, example/extensions/textkit/) reads them from the text
-- of the table's option `rows` and keeps what SQL writes for the session.

CREATE EXTENSION textkit;
CREATE FOREIGN DATA WRAPPER lines HANDLER lines_fdw_handler VALIDATOR lines_fdw_validator;
CREATE SERVER notes FOREIGN DATA WRAPPER lines;

-- Its columns as a table's; NOT NULL and CHECK say what the source holds (not checked
-- here), a DEFAULT and a generated column are computed here.
CREATE FOREIGN TABLE chores (
  task TEXT NOT NULL,
  minutes INTEGER,
  who TEXT DEFAULT 'me',
  hours AS (minutes / 60.0)
) SERVER notes OPTIONS (rows 'dishes|15|ann;laundry|90|bob;plants|5|ann');

-- Read as any table: the text '90' is an INTEGER here, as its column says.
SELECT task, minutes, who FROM chores WHERE who = 'ann' ORDER BY task;
-- task   | minutes | who
-- dishes | 15      | ann
-- plants | 5       | ann

-- Written through the wrapper (its insert, update and delete); RETURNING shows the row as
-- the wrapper keeps it.
INSERT INTO chores (task, minutes) VALUES ('bins', 30) RETURNING task, who, hours;
-- task | who | hours
-- bins | me  | 0.5

UPDATE chores SET minutes = minutes + 5 WHERE task = 'dishes';
DELETE FROM chores WHERE task = 'plants';

SELECT who, sum(minutes) AS minutes FROM chores GROUP BY who ORDER BY who;
-- who | minutes
-- ann | 20
-- bob | 90
-- me  | 30

-- Joined with a table of the database.
CREATE TABLE people (name TEXT PRIMARY KEY, city TEXT);
INSERT INTO people VALUES ('ann', 'Leeds'), ('bob', 'York');
SELECT p.city, c.task FROM chores AS c JOIN people AS p ON p.name = c.who ORDER BY c.task;
-- city  | task
-- Leeds | dishes
-- York  | laundry

-- The plan says which table is foreign, with the wrapper's own words.
EXPLAIN QUERY PLAN SELECT * FROM chores WHERE who = 'bob';
-- id | parent | notused | detail
-- 1  | 0      | 0       | SCAN chores FOREIGN TABLE (Lines: 3 rows)

SELECT name, type FROM flatql.table_list WHERE schema = 'main' ORDER BY name;
-- name   | type
-- chores | foreign
-- people | table

-- Keys are not taken, nor an index: the rows are the source's.
CREATE FOREIGN TABLE bad (id INTEGER PRIMARY KEY) SERVER notes;
-- error: primary key constraints are not supported on foreign tables

DROP FOREIGN TABLE chores;
