-- A view, and a table with CHECK constraints.

-- A view is a query with a name: recorded in .flatql/, read like a table.
CREATE VIEW spending AS
SELECT c.name, sum(o.qty * p.price) AS total
FROM customers c JOIN orders o ON o.customer_id = c.id JOIN products p USING (product)
GROUP BY c.name;

SELECT * FROM spending WHERE total > 15 ORDER BY total DESC;
-- name  | total
-- Grace | 17.5

SELECT name, type FROM flatql.tables WHERE type = 'view';
-- name     | type
-- spending | view

-- A view is read-only.
INSERT INTO spending VALUES ('Linus', 0);
-- error: cannot modify spending because it is a view

-- CHECK: every row INSERT or UPDATE writes must not make it false.
CREATE TABLE ratings (
  customer_id INTEGER,
  stars INTEGER CONSTRAINT stars_range CHECK (stars BETWEEN 1 AND 5),
  CHECK (customer_id IS NOT NULL)
);

INSERT INTO ratings VALUES (1, 5), (2, 4);

INSERT INTO ratings VALUES (3, 6);
-- error: CHECK constraint failed: stars_range

INSERT INTO ratings VALUES (NULL, 3);
-- error: CHECK constraint failed: customer_id IS NOT NULL

SELECT tbl_name, name, sql FROM flatql.constraints;
-- tbl_name | name        | sql
-- ratings  | stars_range | stars BETWEEN 1 AND 5
-- ratings  | NULL        | customer_id IS NOT NULL
