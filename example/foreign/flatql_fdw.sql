-- flatql_fdw: another flatql database's tables as foreign tables, as postgres_fdw reaches
-- another PostgreSQL, without the network. A server's path names that database (a
-- directory or a file, relative to this one's); without a path the server is this
-- database itself, as here: its database warehouse (a subdirectory) plays the other one.
-- Writes go through the remote table, its constraints and triggers acting there, and its
-- database commits with this one, atomically.

CREATE FOREIGN DATA WRAPPER flatql_fdw HANDLER flatql_fdw_handler VALIDATOR flatql_fdw_validator;
CREATE SERVER here FOREIGN DATA WRAPPER flatql_fdw;

CREATE DATABASE warehouse;
CREATE TABLE warehouse.stock (sku TEXT PRIMARY KEY, qty INTEGER NOT NULL CHECK (qty >= 0));
INSERT INTO warehouse.stock VALUES ('bolt', 40), ('nut', 3);
CREATE TABLE warehouse.moves (sku TEXT, delta INTEGER);
CREATE TRIGGER warehouse.moved AFTER UPDATE OF qty ON stock
BEGIN
  INSERT INTO moves VALUES (NEW.sku, NEW.qty - OLD.qty);
END;

-- IMPORT FOREIGN SCHEMA writes a CREATE FOREIGN TABLE for each table and view there.
IMPORT FOREIGN SCHEMA warehouse FROM SERVER here INTO main;
SELECT name, type FROM flatql.table_list WHERE schema = 'main' ORDER BY name;
-- name  | type
-- moves | foreign
-- stock | foreign

SELECT ftoptions FROM flatql.tables WHERE name = 'stock' AND schema = 'main';
-- ftoptions
-- {"schema_name": "warehouse", "table_name": "stock"}

-- An order and the stock it takes, in one transaction: the remote CHECK refuses, and the
-- order goes with it.
CREATE TABLE orders (sku TEXT, n INTEGER);
BEGIN;
INSERT INTO orders VALUES ('nut', 5);
UPDATE stock SET qty = qty - 5 WHERE sku = 'nut';
-- error: CHECK constraint failed: qty >= 0
ROLLBACK;
SELECT count(*) AS orders FROM orders;
-- orders
-- 0

BEGIN;
INSERT INTO orders VALUES ('bolt', 15);
UPDATE stock SET qty = qty - 15 WHERE sku = 'bolt';
COMMIT;

-- The remote trigger fired there.
SELECT s.sku, s.qty, m.delta FROM stock AS s JOIN moves AS m USING (sku);
-- sku  | qty | delta
-- bolt | 25  | -15

EXPLAIN QUERY PLAN SELECT * FROM stock WHERE qty > 10;
-- id | parent | notused | detail
-- 1  | 0      | 0       | SCAN stock FOREIGN TABLE (Remote Table: warehouse.stock)

-- updatable 'false' (the server's or a table's) makes one read-only.
ALTER FOREIGN TABLE moves OPTIONS (ADD updatable 'false');
DELETE FROM moves;
-- error: cannot delete from foreign table "moves"
