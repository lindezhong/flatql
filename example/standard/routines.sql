-- Functions and procedures (CREATE FUNCTION, CREATE PROCEDURE), their arguments by name.

CREATE TABLE orders (id INTEGER PRIMARY KEY, customer TEXT, total REAL);

CREATE FUNCTION with_tax (amount REAL, rate REAL DEFAULT 0.2) RETURNS REAL
  DETERMINISTIC RETURN amount * (1 + rate);

-- name => value, in any order; what is left out takes its default.
SELECT with_tax(100) AS usual, with_tax(rate => 0.5, amount => 100) AS high;
-- usual | high
-- 120.0 | 150.0

-- A procedure writes; its OUT and INOUT parameters are the row its CALL gives.
CREATE PROCEDURE add_order (who TEXT, OUT order_id INTEGER, INOUT amount REAL DEFAULT 10)
  BEGIN ATOMIC
    INSERT INTO orders (customer, total) VALUES (who, with_tax(amount))
      RETURNING id, total;
  END;

CALL add_order('ana', NULL);
-- order_id | amount
-- 1        | 12.0

CALL add_order(amount => 50, who => 'ben', order_id => NULL);
-- order_id | amount
-- 2        | 60.0

CALL add_order('cho');
-- error: wrong number of arguments to procedure add_order()

-- A body of one statement needs no BEGIN ATOMIC.
CREATE PROCEDURE discount (percent REAL)
  UPDATE orders SET total = total * (100 - percent) / 100;

CALL discount(50);

-- GET DIAGNOSTICS: what the statement before it did.
CREATE PROCEDURE drop_small (below REAL, OUT gone INTEGER, OUT what TEXT)
  BEGIN ATOMIC
    DELETE FROM orders WHERE total < below;
    GET DIAGNOSTICS gone = ROW_COUNT, what = COMMAND_FUNCTION;
  END;

CALL drop_small(5, NULL, NULL);
-- gone | what
-- 0    | DELETE WHERE

SELECT * FROM orders;
-- id | customer | total
-- 1  | ana      | 6.0
-- 2  | ben      | 30.0

-- A procedure may make tables, and use them.
CREATE PROCEDURE month_report (least REAL)
  BEGIN ATOMIC
    DROP TABLE IF EXISTS report;
    CREATE TABLE report AS SELECT customer, total FROM orders WHERE total >= least;
    ALTER TABLE report ADD COLUMN checked BOOLEAN DEFAULT FALSE;
  END;

CALL month_report(20);
SELECT * FROM report;
-- customer | total | checked
-- ben      | 30.0  | false

-- Variables, SET, WHILE and IF: how many years until an amount has doubled.
CREATE PROCEDURE doubled (rate REAL, OUT years INTEGER, OUT slow BOOLEAN)
  BEGIN ATOMIC
    DECLARE amount REAL DEFAULT 1;
    DECLARE n INTEGER DEFAULT 0;
    WHILE amount < 2 DO
      SET amount = amount * (1 + rate);
      SET n = n + 1;
    END WHILE;
    SET years = n;
    IF n > 20 THEN SET slow = TRUE; ELSE SET slow = FALSE; END IF;
  END;

CALL doubled(0.05, NULL, NULL);
-- years | slow
-- 15    | false
CALL doubled(0.02, NULL, NULL);
-- years | slow
-- 36    | true

-- A function that returns a table, called in FROM, for each row of the table before it.
CREATE FUNCTION orders_over (least REAL) RETURNS TABLE (who TEXT, total REAL)
  RETURN TABLE (SELECT customer, total FROM orders WHERE total > least);

SELECT * FROM TABLE (orders_over(10)) AS o;
-- who | total
-- ben | 30.0
SELECT level, count(o.who) AS orders FROM (VALUES (1), (10), (50)) AS l (level)
LEFT JOIN orders_over(level) AS o ON TRUE GROUP BY level ORDER BY level;
-- level | orders
-- 1     | 2
-- 10    | 1
-- 50    | 0

-- SQL paths: the databases a function named without one is looked for in.
CREATE SCHEMA lib CREATE FUNCTION twice (x INTEGER) RETURNS INTEGER RETURN x * 2;

SELECT lib.twice(4) AS qualified FROM (VALUES (1)) AS one (n);
-- qualified
-- 8
SET PATH 'main, lib';
SELECT twice(5) AS by_path, CURRENT_PATH AS path FROM (VALUES (1)) AS one (n);
-- by_path | path
-- 10      | "flatql"."main","flatql"."lib"

-- Functions of one name, told apart by the types of their arguments.
SET PATH 'main';
CREATE FUNCTION kind (n INTEGER) RETURNS TEXT RETURN 'a number';
CREATE FUNCTION kind (d DATE) RETURNS TEXT RETURN 'a day';

SELECT kind(1) AS one, kind(DATE '2026-03-01') AS other FROM (VALUES (1)) AS t (n);
-- one      | other
-- a number | a day
DROP FUNCTION kind (DATE);

-- What a body uses is not dropped under it: an error, or with CASCADE the function goes too.
CREATE TABLE visits (day DATE);
CREATE FUNCTION visits_on (d DATE) RETURNS INTEGER READS SQL DATA
  RETURN (SELECT count(*) FROM visits WHERE day = d);
DROP TABLE visits;
-- error: cannot drop table visits because other objects depend on it
DROP TABLE visits CASCADE;
