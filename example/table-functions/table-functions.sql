-- Table-valued functions: functions in FROM that give rows. json_each gives a row for each
-- element of a JSON array or object, json_tree for every value within it, and
-- generate_series a row for each integer of a range.

CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT, tags JSON);

INSERT INTO notes VALUES
  (1, 'write the parser', '["work", "lua"]'),
  (2, 'buy milk', '["home"]'),
  (3, 'plan the trip', '["home", "travel"]');

-- A note's tags as rows: json_each reads the column of the note before it in FROM.
SELECT n.title, t.value AS tag FROM notes n, json_each(n.tags) t ORDER BY n.id, t.key;
-- title            | tag
-- write the parser | work
-- write the parser | lua
-- buy milk         | home
-- plan the trip    | home
-- plan the trip    | travel

-- How many notes each tag has.
SELECT t.value AS tag, count(*) AS notes FROM notes n, json_each(n.tags) t
GROUP BY t.value ORDER BY notes DESC, tag;
-- tag    | notes
-- home   | 2
-- lua    | 1
-- travel | 1
-- work   | 1

-- The notes with a tag, json_each in a subquery reading the note's column.
SELECT title FROM notes WHERE 'home' IN (SELECT value FROM json_each(tags)) ORDER BY id;
-- title
-- buy milk
-- plan the trip

-- Every value of a document, with its path.
SELECT fullkey, type, atom FROM json_tree('{"trip": {"days": 3, "to": ["Rome", "Pisa"]}}');
-- fullkey         | type    | atom
-- $               | object  | NULL
-- $.trip          | object  | NULL
-- $.trip.days     | integer | 3
-- $.trip.to       | array   | NULL
-- $.trip.to[0]    | text    | Rome
-- $.trip.to[1]    | text    | Pisa

-- A week of dates.
SELECT value AS day, date('2026-12-21', '+' || value || ' days') AS date
FROM generate_series(0, 6, 2);
-- day | date
-- 0   | 2026-12-21
-- 2   | 2026-12-23
-- 4   | 2026-12-25
-- 6   | 2026-12-27

-- Without a stop: a LIMIT, or a bound on value in WHERE, ends it (a condition it cannot
-- read a bound from, value * value < 20, would go on to 4294967295).
SELECT value, value * value AS square FROM generate_series(1) WHERE value <= 4;
-- value | square
-- 1     | 1
-- 2     | 4
-- 3     | 9
-- 4     | 16
