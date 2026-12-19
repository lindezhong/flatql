-- Foreign keys: a row's key must be a row's of its parent table. flatql checks them unless
-- told not to (PRAGMA foreign_keys = off); SQLite only after PRAGMA foreign_keys = on.

CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT);

CREATE TABLE orders (
  id INTEGER PRIMARY KEY,
  customer_id INTEGER REFERENCES customers ON DELETE CASCADE,
  note TEXT
);

-- A line's order is set to NULL when the order goes; an index finds an order's lines.
CREATE TABLE lines (
  order_id INTEGER REFERENCES orders ON DELETE SET NULL ON UPDATE CASCADE,
  item TEXT
);

CREATE INDEX lines_order ON lines (order_id);

INSERT INTO customers VALUES (1, 'ada'), (2, 'grace');

INSERT INTO orders VALUES (10, 1, 'books'), (11, 2, 'tea'), (12, 2, 'cups');

INSERT INTO lines VALUES (10, 'a novel'), (11, 'green tea'), (12, 'two cups');

-- An order of a customer that does not exist.
INSERT INTO orders VALUES (13, 3, 'nothing');
-- error: FOREIGN KEY constraint failed

-- A new key for an order: its lines follow (ON UPDATE CASCADE).
UPDATE orders SET id = 20 WHERE id = 10;

SELECT order_id, item FROM lines ORDER BY item;
-- order_id | item
-- 20       | a novel
-- 11       | green tea
-- 12       | two cups

-- grace goes, and her orders with her (ON DELETE CASCADE); their lines keep no order
-- (ON DELETE SET NULL).
DELETE FROM customers WHERE name = 'grace';

SELECT id, note FROM orders;
-- id | note
-- 20 | books

SELECT order_id, item FROM lines ORDER BY item;
-- order_id | item
-- 20       | a novel
-- NULL     | green tea
-- NULL     | two cups

-- A deferred key is checked at COMMIT: a line may come before its order.
CREATE TABLE notes (
  order_id INTEGER REFERENCES orders DEFERRABLE INITIALLY DEFERRED,
  text TEXT
);

BEGIN;

INSERT INTO notes VALUES (30, 'gift wrap');

INSERT INTO orders VALUES (30, 1, 'a gift');

COMMIT;

SELECT o.note, n.text FROM notes n JOIN orders o ON o.id = n.order_id;
-- note   | text
-- a gift | gift wrap

-- The keys of a table, and the rows left without a parent while the checks were off.
PRAGMA foreign_key_list(lines);
-- id | seq | table  | from     | to   | on_update | on_delete | match
-- 0  | 0   | orders | order_id | NULL | CASCADE   | SET NULL  | NONE

PRAGMA foreign_keys = off;

INSERT INTO lines VALUES (99, 'lost');

PRAGMA foreign_keys = on;

PRAGMA foreign_key_check;
-- table | rowid | parent | fkid
-- lines | 4     | orders | 0
