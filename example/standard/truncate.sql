-- TRUNCATE: every row of tables out at once, without DELETE's triggers; a table another
-- one's foreign key names goes with it, or CASCADE takes those too.

CREATE TABLE races (id INTEGER PRIMARY KEY AUTOINCREMENT, course TEXT);
CREATE TABLE results (race INTEGER REFERENCES races(id), runner TEXT, seconds INTEGER);
INSERT INTO races (course) VALUES ('park'), ('hill');
INSERT INTO results SELECT 1, runner, seconds FROM runs WHERE course = 'park';

-- results names races: races alone cannot go.
TRUNCATE races;
-- error: cannot truncate a table referenced in a foreign key constraint

TRUNCATE races CASCADE;
SELECT (SELECT count(*) FROM races) AS races, (SELECT count(*) FROM results) AS results;
-- races | results
-- 0     | 0

-- The ids go on (CONTINUE IDENTITY), or start again at 1 with RESTART IDENTITY.
INSERT INTO races (course) VALUES ('track');
SELECT * FROM races;
-- id | course
-- 3  | track

TRUNCATE results, races RESTART IDENTITY;
INSERT INTO races (course) VALUES ('road');
SELECT * FROM races;
-- id | course
-- 1  | road
