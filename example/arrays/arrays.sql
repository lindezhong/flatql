-- Arrays: a list of values of one type in a column, numbered from 1. In the table's file it is a
-- JSON array.

CREATE TABLE recipes (
  id INTEGER PRIMARY KEY,
  name VARCHAR(30),
  tags VARCHAR(10) ARRAY[5],
  minutes INTEGER ARRAY
);

INSERT INTO recipes VALUES
  (1, 'bread', ARRAY['baking', 'vegan'], ARRAY[20, 90, 45]),
  (2, 'soup', ARRAY['quick', 'vegan'], ARRAY[10, 25]),
  (3, 'toast', ARRAY['quick'], ARRAY[5]),
  (4, 'water', NULL, ARRAY[]);

-- An element by its number, and how many there are.
SELECT name, tags[1] AS first_tag, CARDINALITY(minutes) AS steps
FROM recipes WHERE CARDINALITY(minutes) > 0 ORDER BY id;
-- name  | first_tag | steps
-- bread | baking    | 3
-- soup  | quick     | 2
-- toast | quick     | 1

-- A row for each element: UNNEST reads the column of the recipe before it in FROM.
SELECT r.name, m.step, m.minutes
FROM recipes AS r, UNNEST(r.minutes) WITH ORDINALITY AS m (minutes, step)
WHERE r.id < 3 ORDER BY r.id, m.step;
-- name  | step | minutes
-- bread | 1    | 20
-- bread | 2    | 90
-- bread | 3    | 45
-- soup  | 1    | 10
-- soup  | 2    | 25

-- The other way: a group's values as an array.
SELECT t.tag, ARRAY_AGG(r.name ORDER BY r.name) AS recipes
FROM recipes AS r, UNNEST(r.tags) AS t (tag)
GROUP BY t.tag ORDER BY t.tag;
-- tag    | recipes
-- baking | ["bread"]
-- quick  | ["soup","toast"]
-- vegan  | ["bread","soup"]

-- The recipes with a tag, and each one's time in all.
SELECT name, (SELECT sum(m) FROM UNNEST(minutes) AS u (m)) AS total
FROM recipes WHERE 'vegan' IN (SELECT t FROM UNNEST(tags) AS u (t)) ORDER BY id;
-- name  | total
-- bread | 155
-- soup  | 35

-- One element changed, one added at the end, arrays joined.
UPDATE recipes SET minutes[2] = 60 WHERE id = 1;
UPDATE recipes SET tags = tags || ARRAY['cheap'] WHERE id = 3;
SELECT name, tags, minutes FROM recipes WHERE id IN (1, 3) ORDER BY id;
-- name  | tags               | minutes
-- bread | ["baking","vegan"] | [20,60,45]
-- toast | ["quick","cheap"]  | [5]

-- An array of a query's rows.
SELECT ARRAY(SELECT name FROM recipes ORDER BY name DESC) AS names;
-- names
-- ["water","toast","soup","bread"]
