-- Row patterns (0.13.0, doc/sql.md#row-pattern-recognition): MATCH_RECOGNIZE finds runs of rows as
-- a regular expression finds text. Run it with
--   flatql < example/standard/row_pattern.sql

CREATE TABLE ticker (symbol TEXT, day INTEGER, price INTEGER);
INSERT INTO ticker VALUES
  ('XYZ', 1, 50), ('XYZ', 2, 60), ('XYZ', 3, 49), ('XYZ', 4, 40), ('XYZ', 5, 35), ('XYZ', 6, 45),
  ('XYZ', 7, 44), ('XYZ', 8, 52), ('ABC', 1, 7), ('ABC', 2, 5), ('ABC', 3, 8);

-- Falling prices, then rising ones: where each V starts, its lowest price and its last.
SELECT * FROM ticker MATCH_RECOGNIZE (
  PARTITION BY symbol ORDER BY day
  MEASURES match_number() AS n, a.day AS day, a.price AS start, last(b.price) AS low,
           last(c.price) AS high
  ONE ROW PER MATCH
  AFTER MATCH SKIP TO LAST c          -- a V may start at the end of another
  PATTERN (a b+ c+)
  DEFINE b AS b.price < prev(b.price), c AS c.price > prev(c.price)
) AS v;
-- symbol | n | day | start | low | high
-- ABC    | 1 | 1   | 7     | 5   | 8
-- XYZ    | 1 | 2   | 60    | 35  | 45
-- XYZ    | 2 | 6   | 45    | 44  | 52

-- The longest run of days whose prices add up to no more than 100.
SELECT * FROM ticker MATCH_RECOGNIZE (
  PARTITION BY symbol ORDER BY day
  MEASURES first(day) AS day, count(*) AS days, sum(price) AS total
  PATTERN (a+)
  DEFINE a AS sum(a.price) <= 100
) ORDER BY days DESC, total DESC LIMIT 1;
-- symbol | day | days | total
-- ABC    | 1   | 3    | 20

-- Every day, with the number of the fall it is in and how long that is; no fall: NULL.
SELECT day, price, n, days FROM ticker MATCH_RECOGNIZE (
  PARTITION BY symbol ORDER BY day
  MEASURES match_number() AS n, FINAL count(*) AS days
  ALL ROWS PER MATCH WITH UNMATCHED ROWS
  PATTERN (a b+)
  DEFINE b AS b.price < prev(b.price)
) WHERE symbol = 'ABC';
-- day | price | n    | days
-- 1   | 7     | 1    | 2
-- 2   | 5     | 1    | 2
-- 3   | 8     | NULL | NULL

-- In a window: at the first day of each fall, its lowest price and how many days it has.
SELECT symbol, day, low OVER w AS low, count(*) OVER w AS days FROM ticker
WHERE symbol = 'XYZ'
WINDOW w AS (
  ORDER BY day
  MEASURES last(b.price) AS low
  ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING
  PATTERN (a b+) DEFINE b AS b.price < prev(b.price)
) ORDER BY day LIMIT 3;
-- symbol | day | low  | days
-- XYZ    | 1   | NULL | 0
-- XYZ    | 2   | 35   | 4
-- XYZ    | 3   | NULL | 0
