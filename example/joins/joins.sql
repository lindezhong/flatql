-- Joins across files: customers.json, orders.csv and products.yaml.

-- INNER JOIN: the orders with their customer; USING joins on a column of the same name.
SELECT c.name, o.product, o.qty * p.price AS total
FROM customers c JOIN orders o ON o.customer_id = c.id JOIN products p USING (product)
ORDER BY c.name, o.product;
-- name  | product | total
-- Ada   | cake    | 4.25
-- Ada   | tea     | 7.0
-- Grace | tea     | 17.5

-- LEFT JOIN: every customer, NULL where there is no order.
SELECT c.name, count(o.id) AS orders, sum(o.qty) AS items
FROM customers c LEFT JOIN orders o ON o.customer_id = c.id
GROUP BY c.name ORDER BY c.name;
-- name  | orders | items
-- Ada   | 2      | 3
-- Grace | 1      | 5
-- Linus | 0      | NULL

-- FULL JOIN: customers without orders and orders without a customer.
SELECT c.name, o.id AS order_id FROM customers c FULL JOIN orders o ON o.customer_id = c.id
WHERE c.id IS NULL OR o.id IS NULL;
-- name  | order_id
-- Linus | NULL
-- NULL  | 4

-- NATURAL JOIN joins on every column of the same name; * shows it once.
SELECT * FROM orders NATURAL JOIN products ORDER BY id;
-- id | customer_id | product | qty | price
-- 1  | 1           | tea     | 2   | 3.5
-- 2  | 1           | cake    | 1   | 4.25
-- 3  | 2           | tea     | 5   | 3.5
-- 4  | 4           | cake    | 3   | 4.25
