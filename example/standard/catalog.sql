-- The standard's catalogs and schemas: a schema is a database of flatql's, and all of them
-- are in one catalog, flatql.

CREATE SCHEMA flatql.shop
  CREATE TABLE orders (id INTEGER PRIMARY KEY, amount DECIMAL(6, 2));
INSERT INTO flatql.shop.orders VALUES (1, 12.50), (2, 30);

SELECT flatql.shop.orders.amount FROM flatql.shop.orders ORDER BY id;
-- amount
-- 12.50
-- 30.00

-- The schema unqualified names are in.
SET SCHEMA 'shop';
SELECT CURRENT_CATALOG AS cat, CURRENT_SCHEMA AS sch, count(*) AS n FROM orders;
-- cat    | sch  | n
-- flatql | shop | 2

-- One that does not exist (yet) is taken: names are then in no schema.
SET SCHEMA 'later';
SELECT count(*) FROM orders;
-- error: no such table: orders
SELECT shop.orders.* FROM shop.orders WHERE id = 2;
-- id | amount
-- 2  | 30.00

SET SCHEMA 'main';
SET CATALOG 'elsewhere';
-- error: invalid catalog name: "elsewhere"
SELECT * FROM elsewhere.shop.orders;
-- error: cross-database references are not implemented: "elsewhere"
