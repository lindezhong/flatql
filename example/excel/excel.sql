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
