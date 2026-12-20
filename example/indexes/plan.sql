-- EXPLAIN QUERY PLAN: how a statement would read its tables, without running it. Each line
-- has an id and the id of the line it is part of (0 at the top); the command line draws
-- them as a tree (`.eqp on` shows each statement's before its result).

CREATE TABLE orders (id INTEGER PRIMARY KEY, customer TEXT, total REAL, placed TEXT);
CREATE TABLE customers (name TEXT PRIMARY KEY, city TEXT);

INSERT INTO orders (customer, total, placed) VALUES
  ('ada', 30, '2026-01-04'), ('grace', 12.5, '2026-01-05'), ('ada', 7, '2026-02-01');
INSERT INTO customers VALUES ('ada', 'London'), ('grace', 'New York');

-- No index on customer yet: every row is read.
EXPLAIN QUERY PLAN SELECT total FROM orders WHERE customer = 'ada';
-- id | parent | notused | detail
-- 1  | 0      | 0       | SCAN orders

CREATE INDEX orders_customer ON orders (customer, placed);

-- Now the index gives the rows of one customer, and a range of its dates; the rowid is
-- found directly.
EXPLAIN QUERY PLAN SELECT total FROM orders WHERE customer = 'ada' AND placed >= '2026-02';
-- id | parent | notused | detail
-- 1  | 0      | 0       | SEARCH orders USING INDEX orders_customer (customer=? AND placed>?)

EXPLAIN QUERY PLAN SELECT * FROM orders WHERE id = 2;
-- id | parent | notused | detail
-- 1  | 0      | 0       | SEARCH orders USING INTEGER PRIMARY KEY (rowid=?)

-- A sort (no index has city), and a subquery run for each row (it reads the row of the
-- query around it), through the index.
EXPLAIN QUERY PLAN
SELECT name, (SELECT sum(total) FROM orders WHERE customer = name) AS spent
FROM customers ORDER BY city;
-- id | parent | notused | detail
-- 1  | 0      | 0       | SCAN customers
-- 2  | 0      | 0       | CORRELATED SCALAR SUBQUERY 1
-- 3  | 2      | 0       | SEARCH orders USING INDEX orders_customer (customer=?)
-- 4  | 0      | 0       | USE TEMP B-TREE FOR ORDER BY

-- A join: the table of fewer rows is read first, the other through an index on the
-- column compared.
EXPLAIN QUERY PLAN
SELECT city, total FROM orders JOIN customers ON customers.name = orders.customer;
-- id | parent | notused | detail
-- 1  | 0      | 0       | SCAN customers
-- 2  | 0      | 0       | SEARCH orders USING INDEX orders_customer (customer=?)

-- Nothing ran: the orders are as they were.
SELECT count(*) AS n FROM orders;
-- n
-- 3
