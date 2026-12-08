-- Several databases: CREATE / DROP DATABASE, ATTACH / DETACH, one transaction over all.

-- CREATE DATABASE makes a subdirectory (archive/) and records it in flatql.databases.

CREATE DATABASE archive;
CREATE TABLE archive.orders (id INTEGER PRIMARY KEY, year INTEGER, customer TEXT, amount INTEGER);

-- Moving rows from one database to another is one transaction: both files change, or
-- neither does.

BEGIN;
INSERT INTO archive.orders SELECT * FROM orders WHERE year < 2020;
DELETE FROM orders WHERE year < 2020;
COMMIT;

SELECT 'main' AS db, count(*) AS n FROM orders UNION ALL SELECT 'archive', count(*) FROM archive.orders;
-- db      | n
-- main    | 1
-- archive | 2

-- ATTACH opens another database under a name: a directory, one file, or :memory:.
-- ATTACH '/data/2018' AS old; ATTACH 'people.csv' AS people; work the same way.

ATTACH DATABASE ':memory:' AS scratch;
CREATE TABLE scratch.totals (customer TEXT PRIMARY KEY, total INTEGER);
INSERT INTO scratch.totals
  SELECT customer, sum(amount) FROM (SELECT * FROM orders UNION ALL SELECT * FROM archive.orders)
  GROUP BY customer;

SELECT name, kind, origin FROM flatql.database_list WHERE name NOT IN ('temp', 'flatql');
-- name    | kind   | origin
-- main    | dir    | main
-- archive | dir    | create
-- scratch | memory | attach

SELECT * FROM scratch.totals ORDER BY total DESC;
-- customer | total
-- ann      | 195
-- bob      | 40

-- Unqualified names look in temp and the current database only (not in every attached
-- one, as SQLite does): USE makes another current.

USE scratch;
SELECT customer FROM totals WHERE total > 100;
-- customer
-- ann

DETACH scratch;
SELECT name FROM flatql.database_list WHERE is_current;
-- name
-- main

-- DROP DATABASE drops its tables and removes the directory; it refuses one holding a file
-- that is not a table's. Like CREATE DATABASE, it waits for COMMIT, and ROLLBACK undoes it.

BEGIN;
DROP DATABASE archive;
ROLLBACK;
SELECT count(*) AS n FROM archive.orders;
-- n
-- 2
