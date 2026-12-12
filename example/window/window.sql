-- Window functions: a value for each row from the rows of its partition.

-- Rankings in each region: ties share a rank.
SELECT region, day, amount,
       rank() OVER w AS rank, dense_rank() OVER w AS dense, row_number() OVER w AS n
FROM sales
WINDOW w AS (PARTITION BY region ORDER BY amount DESC)
ORDER BY region, n;
-- region | day        | amount | rank | dense | n
-- north  | 2026-03-03 | 150    | 1    | 1     | 1
-- north  | 2026-03-05 | 130    | 2    | 2     | 2
-- north  | 2026-03-01 | 120    | 3    | 3     | 3
-- north  | 2026-03-02 | 90     | 4    | 4     | 4
-- north  | 2026-03-04 | 90     | 4    | 4     | 5
-- south  | 2026-03-04 | 110    | 1    | 1     | 1
-- south  | 2026-03-01 | 80     | 2    | 2     | 2
-- south  | 2026-03-02 | 80     | 2    | 2     | 3
-- south  | 2026-03-05 | 70     | 4    | 3     | 4
-- south  | 2026-03-03 | 60     | 5    | 4     | 5

-- A running total and a three-day moving average per region (its frame slides: each row
-- adds a day and takes out the one three days before).
SELECT region, day, amount,
       sum(amount) OVER (PARTITION BY region ORDER BY day) AS total,
       round(avg(amount) OVER (PARTITION BY region ORDER BY day
                               ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 1) AS avg3
FROM sales
WHERE region = 'north'
ORDER BY day;
-- region | day        | amount | total | avg3
-- north  | 2026-03-01 | 120    | 120   | 120.0
-- north  | 2026-03-02 | 90     | 210   | 105.0
-- north  | 2026-03-03 | 150    | 360   | 120.0
-- north  | 2026-03-04 | 90     | 450   | 110.0
-- north  | 2026-03-05 | 130    | 580   | 123.3

-- The change from the day before, and the share of the region's sales.
SELECT region, day, amount,
       amount - lag(amount) OVER (PARTITION BY region ORDER BY day) AS change,
       round(100.0 * amount / sum(amount) OVER (PARTITION BY region), 1) AS pct
FROM sales
WHERE region = 'south'
ORDER BY day;
-- region | day        | amount | change | pct
-- south  | 2026-03-01 | 80     | NULL   | 20.0
-- south  | 2026-03-02 | 80     | 0      | 20.0
-- south  | 2026-03-03 | 60     | -20    | 15.0
-- south  | 2026-03-04 | 110    | 50     | 27.5
-- south  | 2026-03-05 | 70     | -40    | 17.5

-- Over groups: each day's total and its rank among the days.
SELECT day, sum(amount) AS total, rank() OVER (ORDER BY sum(amount) DESC) AS rank
FROM sales
GROUP BY day
ORDER BY day;
-- day        | total | rank
-- 2026-03-01 | 200   | 2
-- 2026-03-02 | 170   | 5
-- 2026-03-03 | 210   | 1
-- 2026-03-04 | 200   | 2
-- 2026-03-05 | 200   | 2

-- RANGE frames go by value: the sales within 30 of each amount.
SELECT day, amount,
       count(*) OVER (ORDER BY amount RANGE BETWEEN 30 PRECEDING AND 30 FOLLOWING) AS near
FROM sales
WHERE region = 'north'
ORDER BY amount, day;
-- day        | amount | near
-- 2026-03-02 | 90     | 3
-- 2026-03-04 | 90     | 3
-- 2026-03-01 | 120    | 5
-- 2026-03-05 | 130    | 3
-- 2026-03-03 | 150    | 3

-- FILTER: an aggregate of only some rows, plain or as a window function.
SELECT region, count(*) AS days, count(*) FILTER (WHERE amount >= 100) AS big_days
FROM sales
GROUP BY region
ORDER BY region;
-- region | days | big_days
-- north  | 5    | 3
-- south  | 5    | 1
