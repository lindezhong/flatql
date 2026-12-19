-- Naming a FROM term's columns: AS alias (names).

-- Each runner against the best time on their course: the subquery's columns named where
-- it is used.
SELECT r.runner, r.course, r.seconds - b.best AS behind
FROM runs AS r
JOIN (SELECT course, min(seconds) FROM runs GROUP BY course) AS b (course, best)
  USING (course)
ORDER BY r.course, behind, r.runner;
-- runner | course | behind
-- eli    | hill   | 0
-- dev    | hill   | 65
-- fay    | hill   | 65
-- ben    | park   | 0
-- cho    | park   | 0
-- ana    | park   | 20
-- gus    | park   | 110

-- A table of targets written in place, its columns named.
SELECT t.course, t.goal, count(*) AS made
FROM runs JOIN (VALUES ('park', 1500), ('hill', 1700)) AS t (course, goal)
  ON runs.course = t.course AND runs.seconds <= t.goal
GROUP BY t.course
ORDER BY t.course;
-- course | goal | made
-- hill   | 1700 | 1
-- park   | 1500 | 2
