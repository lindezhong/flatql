-- Common table expressions: WITH names a query for the statement to read as a table.

WITH leads AS (SELECT name FROM staff WHERE role LIKE '%lead')
SELECT s.name, s.boss FROM staff s JOIN leads l ON s.boss = l.name ORDER BY s.name;
-- name   | boss
-- Edsger | Barbara
-- Ken    | Grace
-- Linus  | Grace

-- WITH RECURSIVE: the first SELECT starts the queue, the second runs for each row taken
-- from it. Here each person with their depth under the director.
WITH RECURSIVE chain(name, depth) AS (
  SELECT name, 0 FROM staff WHERE boss IS NULL
  UNION ALL
  SELECT s.name, c.depth + 1 FROM staff s JOIN chain c ON s.boss = c.name
)
SELECT name, depth FROM chain ORDER BY depth, name;
-- name    | depth
-- Ada     | 0
-- Barbara | 1
-- Grace   | 1
-- Edsger  | 2
-- Ken     | 2
-- Linus   | 2

-- The path from someone up to the top.
WITH RECURSIVE up(name, path) AS (
  SELECT name, name FROM staff WHERE name = 'Linus'
  UNION ALL
  SELECT s.boss, up.path || ' > ' || s.boss FROM up JOIN staff s ON s.name = up.name
  WHERE s.boss IS NOT NULL
)
SELECT path FROM up ORDER BY length(path) DESC LIMIT 1;
-- path
-- Linus > Grace > Ada

-- UNION never queues a row twice, so a walk of a graph with cycles ends.
WITH RECURSIVE reach(airport) AS (
  SELECT 'JFK'
  UNION
  SELECT f.dst FROM flights f JOIN reach r ON f.src = r.airport
)
SELECT group_concat(airport, ', ') AS reachable FROM (SELECT airport FROM reach ORDER BY 1);
-- reachable
-- CDG, JFK, LHR, NRT, SFO

-- A series of dates; a recursion without end stops at the LIMIT of the query reading it.
WITH RECURSIVE day(d) AS (SELECT date('2026-12-30') UNION ALL SELECT date(d, '+1 day') FROM day)
SELECT d, strftime('%w', d) AS weekday FROM day LIMIT 4;
-- d          | weekday
-- 2026-12-30 | 3
-- 2026-12-31 | 4
-- 2027-01-01 | 5
-- 2027-01-02 | 6
