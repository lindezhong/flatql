-- PARTITION BY beside an outer join: each shop gets every month, sold in it or not.

CREATE TABLE months (month INTEGER PRIMARY KEY, name TEXT);
CREATE TABLE sales (shop TEXT, month INTEGER, amount INTEGER);
INSERT INTO months VALUES (1, 'Jan'), (2, 'Feb'), (3, 'Mar');
INSERT INTO sales VALUES ('north', 1, 10), ('north', 3, 30), ('south', 2, 20);

-- A RIGHT JOIN alone fills in the months of one shop.
SELECT s.shop, m.name, s.amount
  FROM sales s RIGHT JOIN months m ON s.month = m.month AND s.shop = 'north'
  ORDER BY m.month;
-- shop  | name | amount
-- north | Jan  | 10
-- NULL  | Feb  | NULL
-- north | Mar  | 30

SELECT s.shop, m.name, coalesce(s.amount, 0) AS amount,
       sum(s.amount) OVER (PARTITION BY s.shop ORDER BY m.month) AS so_far
  FROM sales s PARTITION BY (shop) RIGHT JOIN months m ON s.month = m.month
  ORDER BY s.shop, m.month;
-- shop  | name | amount | so_far
-- north | Jan  | 10     | 10
-- north | Feb  | 0      | 10
-- north | Mar  | 30     | 40
-- south | Jan  | 0      | NULL
-- south | Feb  | 20     | 20
-- south | Mar  | 0      | 20

-- The same with the tables the other way round.
SELECT m.name, s.shop, s.amount
  FROM months m LEFT JOIN sales s PARTITION BY (shop) USING (month)
  WHERE s.amount IS NULL ORDER BY s.shop, m.month;
-- name | shop  | amount
-- Feb  | north | NULL
-- Jan  | south | NULL
-- Mar  | south | NULL

SELECT s.shop FROM sales s PARTITION BY (shop) JOIN months m ON s.month = m.month;
-- error: a table with PARTITION BY before a join needs a RIGHT or FULL JOIN
