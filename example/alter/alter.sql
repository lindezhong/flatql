-- ALTER TABLE: a table's name or a column's, changed in its data file and wherever SQL
-- (views, CHECKs, indexes) names it.

CREATE TABLE orders (id INTEGER PRIMARY KEY, amount INTEGER CHECK (amount > 0), who TEXT);

INSERT INTO orders (amount, who) VALUES (120, 'ada'), (40, 'grace'), (300, 'ada');

CREATE VIEW big_orders AS SELECT id, amount FROM orders WHERE amount > 100;

CREATE INDEX orders_who ON orders (lower(who));

-- The view, the CHECK and the index follow the new names.
ALTER TABLE orders RENAME COLUMN amount TO total;

ALTER TABLE orders RENAME TO sales;

SELECT * FROM big_orders;
-- id | total
-- 1  | 120
-- 3  | 300

SELECT sql FROM flatql.tables WHERE name = 'big_orders';
-- sql
-- CREATE VIEW big_orders AS SELECT id, total FROM sales WHERE total > 100

SELECT name, sql FROM flatql.constraints;
-- name | sql
-- NULL | total > 0

INSERT INTO sales (total, who) VALUES (0, 'linus');
-- error: CHECK constraint failed: total > 0

-- A change a view could not follow fails, and changes nothing.
CREATE VIEW per_who AS SELECT who, n FROM (SELECT who, count(*) AS n FROM sales GROUP BY who);

ALTER TABLE sales RENAME COLUMN who TO customer;
-- error: error in view per_who after rename: no such column: who

-- A new column: the rows have its DEFAULT (a JSON file is left as it is: a missing key
-- reads as the DEFAULT; a CSV file's lines get the field).
ALTER TABLE sales ADD COLUMN status TEXT NOT NULL DEFAULT 'open';

SELECT id, total, status FROM sales;
-- id | total | status
-- 1  | 120   | open
-- 2  | 40    | open
-- 3  | 300   | open

-- A column goes from every record; one a view or an index names cannot.
ALTER TABLE sales DROP COLUMN who;
-- error: error in view per_who after drop column: no such column: who

DROP VIEW per_who;

DROP INDEX orders_who;

ALTER TABLE sales DROP COLUMN who;

SELECT * FROM sales;
-- id | total | status
-- 1  | 120   | open
-- 2  | 40    | open
-- 3  | 300   | open

-- Constraints: a CHECK the rows must pass, dropped by its name; NOT NULL set and dropped.
ALTER TABLE sales ADD CONSTRAINT small CHECK (total < 1000);

ALTER TABLE sales ADD CHECK (total < 200);
-- error: constraint failed

INSERT INTO sales (total) VALUES (5000);
-- error: CHECK constraint failed: small

ALTER TABLE sales DROP CONSTRAINT small;

-- A key: the rows must have it.
ALTER TABLE sales ADD CONSTRAINT once UNIQUE (total);

INSERT INTO sales (total) VALUES (120);
-- error: UNIQUE constraint failed: sales.total

ALTER TABLE sales DROP CONSTRAINT once;

ALTER TABLE sales ALTER COLUMN status DROP NOT NULL;

INSERT INTO sales (total, status) VALUES (5000, NULL);

SELECT * FROM sales WHERE status IS NULL;
-- id | total | status
-- 4  | 5000  | NULL

-- A column's DEFAULT changed for the rows to come; its type changed with every row
-- converted, or computed by USING from the row as it was. A view that names the column
-- keeps it from changing type, as in PostgreSQL.
ALTER TABLE sales ALTER COLUMN status SET DEFAULT 'new';

INSERT INTO sales (total) VALUES (60);

ALTER TABLE sales ALTER COLUMN total TYPE REAL USING total / 100.0;
-- error: cannot alter type of a column used by a view or rule

DROP VIEW big_orders;

ALTER TABLE sales ALTER COLUMN total TYPE REAL USING total / 100.0;

SELECT id, total, typeof(total) AS type, status FROM sales;
-- id | total | type | status
-- 1  | 1.2   | real | open
-- 2  | 0.4   | real | open
-- 3  | 3.0   | real | open
-- 4  | 50.0  | real | NULL
-- 5  | 0.6   | real | new

ALTER TABLE sales ALTER COLUMN status TYPE INTEGER;
-- error: default for column "status" cannot be cast automatically to type INTEGER
