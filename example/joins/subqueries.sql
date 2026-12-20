-- Subqueries and compound queries on the same files.

-- A correlated subquery: computed for each customer.
SELECT name, (SELECT count(*) FROM orders o WHERE o.customer_id = c.id) AS orders
FROM customers c ORDER BY name;
-- name  | orders
-- Ada   | 2
-- Grace | 1
-- Linus | 0

-- IN and EXISTS.
SELECT product FROM products WHERE product NOT IN (SELECT product FROM orders);
-- product
-- jam

SELECT name FROM customers c
WHERE EXISTS (SELECT 1 FROM orders o WHERE o.customer_id = c.id AND o.qty >= 5);
-- name
-- Grace

-- A subquery of two columns is a row value: each customer's latest order, as a pair.
SELECT c.name, o.product, o.qty FROM customers c JOIN orders o ON o.customer_id = c.id
WHERE (o.customer_id, o.id) = (SELECT customer_id, max(id) FROM orders
                               WHERE customer_id = c.id GROUP BY customer_id)
ORDER BY c.name;
-- name  | product | qty
-- Ada   | cake    | 1
-- Grace | tea     | 5

-- An aggregate of only the outer query's columns is the outer query's: count(c.id)
-- counts the customers, and the outer query gives one row.
SELECT (SELECT count(c.id) FROM products) AS customers FROM customers c;
-- customers
-- 3

-- A subquery in FROM is a table.
SELECT s.product, s.items, s.items * p.price AS total
FROM (SELECT product, sum(qty) AS items FROM orders GROUP BY product) AS s
JOIN products p USING (product) ORDER BY total DESC;
-- product | items | total
-- tea     | 7     | 24.5
-- cake    | 4     | 17.0

-- UNION removes equal rows (and sorts); UNION ALL keeps them; VALUES makes rows.
SELECT city FROM customers UNION SELECT 'London' UNION ALL VALUES ('Paris');
-- city
-- Helsinki
-- London
-- New York
-- Paris
