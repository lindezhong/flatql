-- MERGE: one statement that updates, inserts and deletes by how two tables match. Here a
-- table of best times takes this week's results: a faster run replaces a best, a new
-- runner gets one, and a runner who stopped (no run this week, best over 1700) leaves.

CREATE TABLE best (runner TEXT PRIMARY KEY, seconds INTEGER);
INSERT INTO best VALUES ('ana', 1480), ('ben', 1500), ('dev', 1750), ('yan', 1620), ('zoe', 1800);

MERGE INTO best b
USING (SELECT runner, min(seconds) AS seconds FROM runs GROUP BY runner) AS r
ON b.runner = r.runner
WHEN MATCHED AND r.seconds < b.seconds THEN UPDATE SET seconds = r.seconds
WHEN NOT MATCHED THEN INSERT VALUES (r.runner, r.seconds)
WHEN NOT MATCHED BY SOURCE AND b.seconds > 1700 THEN DELETE
RETURNING merge_action() AS action, b.runner, b.seconds;
-- action | runner | seconds
-- UPDATE | ben    | 1490
-- UPDATE | dev    | 1720
-- DELETE | zoe    | 1800
-- INSERT | cho    | 1490
-- INSERT | eli    | 1655
-- INSERT | fay    | 1720
-- INSERT | gus    | 1600

-- The pairs no clause fits are left: ana's best stands, and yan's (1700 or under).
SELECT * FROM best ORDER BY runner;
-- runner | seconds
-- ana    | 1480
-- ben    | 1490
-- cho    | 1490
-- dev    | 1720
-- eli    | 1655
-- fay    | 1720
-- gus    | 1600
-- yan    | 1620

-- A runner who appears twice in the source would be changed twice: an error, and nothing
-- changes.
MERGE INTO best b
USING (VALUES ('ana', 1400), ('ana', 1390)) AS r (runner, seconds)
ON b.runner = r.runner
WHEN MATCHED THEN UPDATE SET seconds = r.seconds;
-- error: MERGE command cannot affect row a second time
