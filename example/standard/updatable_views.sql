-- Views of a join and of a UNION ALL that are written through (the standard's T111).

CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT, city TEXT);
CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER NOT NULL REFERENCES customers,
  amount INTEGER);
INSERT INTO customers VALUES (1, 'Ana', 'Oslo'), (2, 'Ben', 'Rome');
INSERT INTO orders VALUES (10, 1, 50), (11, 1, 70), (12, 2, 90);

-- An order is in one row of this view, a customer in several: the orders' columns are written.
CREATE VIEW sales AS
  SELECT o.id, o.amount, o.customer_id, c.name FROM orders o JOIN customers c ON c.id = o.customer_id
  WHERE o.amount < 100 WITH CHECK OPTION;
UPDATE sales SET amount = amount + 5 WHERE name = 'Ana' RETURNING id, amount, name;
-- id | amount | name
-- 10 | 55     | Ana
-- 11 | 75     | Ana
UPDATE sales SET name = 'Anna';
-- error: cannot update column "name" of view "sales": a row of table "customers" may be in several rows of the view, or its key not in it
UPDATE sales SET amount = 500 WHERE id = 12;
-- error: new row violates check option for view "sales"
DELETE FROM sales WHERE id = 11;
SELECT * FROM orders;
-- id | customer_id | amount
-- 10 | 1           | 55
-- 12 | 2           | 90

-- One row of each table a row of the view: every column is written, and rows are inserted.
CREATE TABLE notes (customer_id INTEGER PRIMARY KEY REFERENCES customers, note TEXT);
CREATE VIEW people AS
  SELECT id, name, city, customer_id, note FROM customers JOIN notes ON customer_id = id;
INSERT INTO people VALUES (3, 'Cy', 'Bonn', 3, 'new');
UPDATE people SET city = note, note = city WHERE id = 3;
SELECT * FROM customers;
-- id | name | city
-- 1  | Ana  | Oslo
-- 2  | Ben  | Rome
-- 3  | Cy   | new
SELECT * FROM notes;
-- customer_id | note
-- 3           | Bonn

-- UNION ALL: each row's own table is written.
CREATE TABLE archive (id INTEGER PRIMARY KEY, amount INTEGER);
INSERT INTO archive VALUES (1, 10), (2, 20);
CREATE VIEW every_order AS SELECT id, amount FROM orders UNION ALL SELECT id, amount FROM archive;
UPDATE every_order SET amount = amount * 2 WHERE id IN (2, 10);
SELECT * FROM every_order;
-- id | amount
-- 10 | 110
-- 12 | 90
-- 1  | 10
-- 2  | 40
