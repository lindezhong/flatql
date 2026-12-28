-- An Excel workbook is a database, its sheets are the tables: db/shop.xlsx is shop, beside
-- main's customers.json. flatql.open("db/shop.xlsx") opens it alone: its tables are main's then.

SELECT name, kind, origin FROM flatql.database_list WHERE name = 'shop';
-- name | kind | origin
-- shop | file | subdir

-- The first row with values names the columns; the types are inferred from the cells: a number
-- whose cell has a date's format is a DATE. A formula has the value Excel saved (total).

SELECT * FROM shop.orders;
-- id | product | day        | quantity | paid  | total
-- 1  | 1       | 2026-03-02 | 4        | true  | 14.0
-- 2  | 3       | 2026-03-02 | 1        | true  | 42.9
-- 3  | 2       | 2026-03-05 | 6        | false | 48.0
-- 4  | 1       | 2026-03-09 | 2        | false | 7.0

SELECT typeof(id), typeof(day), typeof(paid), typeof(total) FROM shop.orders LIMIT 1;
-- typeof(id) | typeof(day) | typeof(paid) | typeof(total)
-- integer    | date        | boolean      | real

-- Sheets join as any tables do, with those of other files too.

SELECT c.customer, p.name, o.quantity, o.day + 14 AS due
FROM shop.orders o JOIN shop.products p ON p.id = o.product
JOIN main.customers c ON c.order_id = o.id
WHERE NOT o.paid ORDER BY o.id;
-- customer | name | quantity | due
-- Ana      | cup  | 6        | 2026-03-19
-- Cid      | tea  | 2        | 2026-03-23

-- A sheet that is no table (readme: notes) is not listed; a query of it says why it is none.

SELECT name, ncol, format FROM flatql.table_list WHERE schema = 'shop';
-- name     | ncol | format
-- orders   | 6    | xlsx
-- products | 3    | xlsx

SELECT * FROM shop.readme;
-- error: sheet readme is no table: B3 has a value, but B1 names no column

-- INSERT adds a row under the last, UPDATE changes the cell; the workbook and another file are
-- written by one commit.

BEGIN;

INSERT INTO shop.orders (id, product, day, quantity, paid) VALUES (5, 3, '2026-03-12', 1, false);

INSERT INTO main.customers VALUES (5, 'Dan');

UPDATE shop.products SET price = 45 WHERE name = 'kettle';

COMMIT;

SELECT o.id, c.customer, p.name, p.price, o.day
FROM shop.orders o JOIN shop.products p ON p.id = o.product
JOIN main.customers c ON c.order_id = o.id
WHERE p.name = 'kettle' ORDER BY o.id;
-- id | customer | name   | price | day
-- 2  | Ben      | kettle | 45.0  | 2026-03-02
-- 5  | Dan      | kettle | 45.0  | 2026-03-12

-- A formula stays: a query sees the value Excel gave it, until Excel computes it again.

UPDATE shop.orders SET total = 0 WHERE id = 2;
-- error: cannot update total: cell F3 of sheet orders has a formula

-- DELETE takes the sheet's row out, as Excel does: the rows below move up, and formulas on every
-- sheet follow them. The formula in F3 is now in F2.

DELETE FROM shop.orders WHERE id = 1;

UPDATE shop.orders SET total = 0 WHERE id = 2;
-- error: cannot update total: cell F2 of sheet orders has a formula

-- What a column is may be in the sheet, as SQL in the note of the cell that names it, as $schema
-- is in a JSON file. A sheet that is there already gets notes when it is asked for: C1 has
-- "DECIMAL(8,2) CHECK (price > 0)", and "-- in EUR" on a line below.

CREATE TABLE shop.products (
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL UNIQUE,
  price DECIMAL(8,2) CHECK (price > 0)
) WITH (schema = 'self');

COMMENT ON COLUMN shop.products.price IS 'in EUR';

SELECT * FROM shop.products;
-- id | name   | price
-- 1  | tea    | 3.50
-- 2  | cup    | 8.00
-- 3  | kettle | 45.00

UPDATE shop.products SET price = 0 WHERE id = 1;
-- error: CHECK constraint failed: price > 0

-- Whoever gets db/shop.xlsx alone has the table with its types and constraints.

PRAGMA integrity_check;
-- integrity_check
-- ok

-- A renamed sheet or column is renamed in every formula. A new column goes beside the last; a
-- dropped one takes its cells out of the sheet, the note with them.

ALTER TABLE shop.products RENAME TO goods;

ALTER TABLE shop.goods ADD COLUMN stock INTEGER DEFAULT 10;

SELECT * FROM shop.goods;
-- id | name   | price | stock
-- 1  | tea    | 3.50  | 10
-- 2  | cup    | 8.00  | 10
-- 3  | kettle | 45.00 | 10

-- CREATE DATABASE ... USING xlsx makes a workbook, db/report.xlsx, and CREATE TABLE a sheet in it,
-- with its notes and with formats for its cells.

CREATE DATABASE report USING xlsx;

CREATE TABLE report.sold (product TEXT PRIMARY KEY, quantity INTEGER NOT NULL, first DATE);

INSERT INTO report.sold
SELECT p.name, sum(o.quantity), min(o.day)
FROM shop.orders o JOIN shop.goods p ON p.id = o.product GROUP BY p.name;

SELECT * FROM report.sold ORDER BY product;
-- product | quantity | first
-- cup     | 6        | 2026-03-05
-- kettle  | 2        | 2026-03-02
-- tea     | 2        | 2026-03-09

-- DROP DATABASE removes the workbook, unless it has a sheet that is no table.

DROP DATABASE shop;
-- error: cannot drop database shop: its workbook has the sheet readme, which is no table

DROP DATABASE report;
