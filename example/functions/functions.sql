-- The built-in functions and aggregates.

SELECT length('héllo'), upper('abc'), substr('flatql', 1, 4), replace('a-b-c', '-', '+');
-- length('héllo') | upper('abc') | substr('flatql', 1, 4) | replace('a-b-c', '-', '+')
-- 5               | ABC          | flat                   | a+b+c

SELECT trim('  x  '), instr('flatql', 'ql'), hex('ab'), char(102, 113), unicode('é');
-- trim('  x  ') | instr('flatql', 'ql') | hex('ab') | char(102, 113) | unicode('é')
-- x             | 5                     | 6162      | fq             | 233

SELECT abs(-3), round(2.5), round(1.005, 2), round(3.14159, 3), typeof(1.0), typeof(1e0);
-- abs(-3) | round(2.5) | round(1.005, 2) | round(3.14159, 3) | typeof(1.0) | typeof(1e0)
-- 3       | 3.0        | 1.0             | 3.142             | decimal     | real

SELECT min(3, 1, 2), max('a', 'B'), max('a', 'B' COLLATE nocase);
-- min(3, 1, 2) | max('a', 'B') | max('a', 'B' COLLATE nocase)
-- 1            | a             | B

SELECT 'abc' LIKE 'a%', 'ABC' LIKE 'a%', 'abc' GLOB 'a*', 'a_c' LIKE 'a\_c' ESCAPE '\';
-- 'abc' LIKE 'a%' | 'ABC' LIKE 'a%' | 'abc' GLOB 'a*' | 'a_c' LIKE 'a\_c' ESCAPE '\'
-- 1               | 0               | 1               | 1

CREATE TABLE sales (region TEXT, amount INTEGER);
INSERT INTO sales VALUES ('north', 10), ('north', 30), ('south', 5), ('south', NULL), ('west', 7);

SELECT region, count(*), count(amount), sum(amount), round(avg(amount), 1), group_concat(amount, '+')
FROM sales GROUP BY region;
-- region | count(*) | count(amount) | sum(amount) | round(avg(amount), 1) | group_concat(amount, '+')
-- north  | 2        | 2             | 40          | 20.0                  | 10+30
-- south  | 2        | 1             | 5           | 5.0                   | 5
-- west   | 1        | 1             | 7           | 7.0                   | 7

SELECT count(DISTINCT region), total(amount), max(amount) FROM sales;
-- count(DISTINCT region) | total(amount) | max(amount)
-- 3                      | 52.0          | 30

-- With one min() or max(), the other columns come from its row.

SELECT max(amount), region FROM sales;
-- max(amount) | region
-- 30          | north

-- Phase 2: CASE, CAST, iif, printf, concat_ws, an aggregate's ORDER BY.

SELECT region, CASE WHEN sum(amount) >= 20 THEN 'big' ELSE 'small' END AS size,
  printf('%6.2f', avg(amount)) AS average, group_concat(amount, '+' ORDER BY amount DESC) AS parts
FROM sales GROUP BY region;
-- region | size  | average | parts
-- north  | big   |  20.00  | 30+10
-- south  | small |   5.00  | 5
-- west   | small |   7.00  | 7

SELECT CAST(' 12 ' AS INTEGER), CAST(7 AS TEXT) || '!', iif(1 > 2, 'yes', 'no'),
  concat_ws('-', 'a', NULL, 'b'), quote('it''s');
-- CAST(' 12 ' AS INTEGER) | CAST(7 AS TEXT) || '!' | iif(1 > 2, 'yes', 'no') | concat_ws('-', 'a', NULL, 'b') | quote('it''s')
-- 12                      | 7!                     | no                      | a-b                            | 'it''s'

-- Dates: text in, text out; modifiers in order.

SELECT date('2024-01-31', '+1 month', 'floor'), datetime(1700000000, 'unixepoch'),
  strftime('%Y week %V', '2024-01-01'), date('2024-05-15', 'start of month', '-1 day');
-- date('2024-01-31', '+1 month', 'floor') | datetime(1700000000, 'unixepoch') | strftime('%Y week %V', '2024-01-01') | date('2024-05-15', 'start of month', '-1 day')
-- 2024-02-29                              | 2023-11-14 22:13:20               | 2024 week 01                         | 2024-04-30

-- JSON: paths, ->, ->>, building and editing.

SELECT '{"a": [1, 2, {"b": "x"}]}' -> '$.a[2]', '{"a": [1, 2, {"b": "x"}]}' ->> '$.a[2].b',
  '[10, 20, 30]' ->> -1, json_set('{"n": 1}', '$.n', 2, '$.tags', json_array('x', 'y'));
-- '{"a": [1, 2, {"b": "x"}]}' -> '$.a[2]' | '{"a": [1, 2, {"b": "x"}]}' ->> '$.a[2].b' | '[10, 20, 30]' ->> -1 | json_set('{"n": 1}', '$.n', 2, '$.tags', json_array('x', 'y'))
-- {"b":"x"}                               | x                                          | 30                    | {"n":2,"tags":["x","y"]}

-- jsonb_* are the json_* functions (flatql has no JSONB blobs).
SELECT jsonb_object('n', 1) AS made, jsonb_extract('{"a": [5]}', '$.a[0]') AS five;
-- made    | five
-- {"n":1} | 5

-- soundex: names that sound alike, as SQLite codes them.
SELECT soundex('Robert') AS robert, soundex('Rupert') AS rupert, soundex('Ashcraft') AS ashcraft;
-- robert | rupert | ashcraft
-- R163   | R163   | A226

SELECT region, json_group_array(amount ORDER BY amount) AS amounts FROM sales GROUP BY region;
-- region | amounts
-- north  | [10,30]
-- south  | [null,5]
-- west   | [7]
