-- A directory is a database (main); each subdirectory is one more: db/sales/ is sales,
-- db/logs/ is logs. temp holds TEMP tables, flatql the metadata.

SELECT seq, name, kind, origin, is_current FROM flatql.database_list;
-- seq | name   | kind | origin  | is_current
-- 0   | main   | dir  | main    | true
-- 1   | temp   | temp | builtin | false
-- 2   | flatql | dir  | builtin | false
-- 3   | logs   | dir  | subdir  | false
-- 4   | sales  | dir  | subdir  | false

-- A name without a database is looked up in temp, then the current database (main).

SELECT title FROM notes;
-- title
-- plan the week

-- Another database's tables by qualified name.

SELECT customer, sum(total) FROM sales.orders GROUP BY customer ORDER BY customer;
-- customer | sum(total)
-- ana      | 37.0
-- ben      | 12.5

SELECT count(*) FROM logs.access;
-- count(*)
-- 2

-- USE makes another database the current one.

USE sales;

SELECT id, city FROM customers ORDER BY id;
-- id  | city
-- ana | Lisbon
-- ben | Porto

SELECT name FROM flatql.database_list WHERE is_current;
-- name
-- sales

-- CREATE TABLE makes the table in the current database: its file is db/sales/refunds.json.

CREATE TABLE refunds (order_id INTEGER, amount REAL);
INSERT INTO refunds VALUES (2, 2.5);

SELECT schema, name, format FROM flatql.table_list WHERE name = 'refunds';
-- schema | name    | format
-- sales  | refunds | json

USE main;

SELECT sum(amount) FROM sales.refunds;
-- sum(amount)
-- 2.5
