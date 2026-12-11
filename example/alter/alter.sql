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
