-- Rows: several values with names in one column. In the table's file each is a JSON object.

CREATE TABLE customers (
  id INTEGER PRIMARY KEY,
  name VARCHAR(20),
  address ROW(street VARCHAR(30), city VARCHAR(20), zip CHAR(5))
);

INSERT INTO customers VALUES
  (1, 'Ana', ROW('Main St 1', 'Bonn', '53111')),
  (2, 'Ben', ('Elm St 7', 'Mainz', NULL)),
  (3, 'Cleo', NULL);

-- A field after the column's name, with its table's or not.
SELECT name, address.city, customers.address.zip AS zip FROM customers ORDER BY id;
-- name | city  | zip
-- Ana  | Bonn  | 53111
-- Ben  | Mainz | NULL
-- Cleo | NULL  | NULL

-- One field changed, the others kept; a NULL row becomes a row.
UPDATE customers SET address.zip = '55116' WHERE address.city = 'Mainz';
UPDATE customers SET address.city = 'Trier' WHERE id = 3;
SELECT id, address FROM customers ORDER BY id;
-- id | address
-- 1  | {"street":"Main St 1","city":"Bonn","zip":"53111"}
-- 2  | {"street":"Elm St 7","city":"Mainz","zip":"55116"}
-- 3  | {"street":null,"city":"Trier","zip":null}

-- Rows compare field by field; IS NOT NULL asks every field.
SELECT name FROM customers WHERE address = ('Main St 1', 'Bonn', '53111');
-- name
-- Ana
SELECT name, address IS NOT NULL AS complete FROM customers ORDER BY id;
-- name | complete
-- Ana  | 1
-- Ben  | 1
-- Cleo | 0

-- A row with other fields' names, and a subquery of two columns, which is a row.
SELECT CAST(address AS ROW(line1 TEXT, town TEXT, code TEXT)).town FROM customers WHERE id = 1;
-- town
-- Bonn
SELECT (SELECT MIN(id) AS first, MAX(id) AS last FROM customers) AS ids;
-- ids
-- {"first":1,"last":3}

-- A query's rows as one value, and back.
SELECT CARDINALITY(TABLE(SELECT name, address FROM customers)) AS n;
-- n
-- 3
SELECT c.name, c.town FROM UNNEST(TABLE(SELECT name, customers.address.city FROM customers))
  AS c (name, town) WHERE c.town = 'Bonn';
-- name | town
-- Ana  | Bonn

-- All fields as columns, under other names.
SELECT id, customers.address.* AS (line1, town, code) FROM customers ORDER BY id;
-- id | line1     | town  | code
-- 1  | Main St 1 | Bonn  | 53111
-- 2  | Elm St 7  | Mainz | 55116
-- 3  | NULL      | Trier | NULL
