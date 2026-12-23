-- Nested window functions (the standard's T619): an aggregate's argument may read other rows.

CREATE TABLE trades (id INTEGER PRIMARY KEY, share TEXT, price INTEGER);
INSERT INTO trades VALUES (1, 'abc', 10), (2, 'abc', 14), (3, 'abc', 12), (4, 'xyz', 7),
  (5, 'xyz', 9);

-- How many trades of the share had a higher price than this one.
SELECT id, price,
  sum(CASE WHEN price > VALUE_OF(price AT CURRENT_ROW) THEN 1 ELSE 0 END)
    OVER (PARTITION BY share) AS higher
FROM trades ORDER BY id;
-- id | price | higher
-- 1  | 10    | 2
-- 2  | 14    | 0
-- 3  | 12    | 1
-- 4  | 7     | 1
-- 5  | 9     | 0

-- The sum of the changes from one trade to the next, up to this one.
SELECT id, price,
  sum(price - VALUE_OF(price AT FRAME_ROW - 1, price)) OVER (PARTITION BY share ORDER BY id) AS change
FROM trades;
-- id | price | change
-- 1  | 10    | 0
-- 2  | 14    | 4
-- 3  | 12    | 2
-- 4  | 7     | 0
-- 5  | 9     | 2

-- An average that weighs near trades more: by their distance from the current row.
SELECT id,
  sum(price * (3 - ROW_NUMBER(CURRENT_ROW) + ROW_NUMBER(FRAME_ROW))) OVER w AS weighed,
  sum(3 - ROW_NUMBER(CURRENT_ROW) + ROW_NUMBER(FRAME_ROW)) OVER w AS weights
FROM trades WINDOW w AS (PARTITION BY share ORDER BY id ROWS 2 PRECEDING);
-- id | weighed | weights
-- 1  | 30      | 3
-- 2  | 62      | 5
-- 3  | 74      | 6
-- 4  | 21      | 3
-- 5  | 41      | 5
