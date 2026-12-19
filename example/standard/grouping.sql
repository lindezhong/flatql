-- Grouping sets: subtotals and totals in one query, ROLLUP, CUBE and grouping().

-- The total time of each team on each course, each team's total, and the grand total.
SELECT team, course, sum(seconds) AS total, grouping(team, course) AS level
FROM runs
GROUP BY ROLLUP (team, course)
ORDER BY level, team, course;
-- team  | course | total | level
-- blue  | hill   | 3440  | 0
-- blue  | park   | 1490  | 0
-- green | park   | 1600  | 0
-- red   | hill   | 1655  | 0
-- red   | park   | 3000  | 0
-- blue  | NULL   | 4930  | 1
-- green | NULL   | 1600  | 1
-- red   | NULL   | 4655  | 1
-- NULL  | NULL   | 11185 | 3

-- Runs counted by team, by course, and in all: the NULLs of a level labelled.
SELECT CASE WHEN grouping(team) = 1 THEN '(all)' ELSE team END AS team,
       CASE WHEN grouping(course) = 1 THEN '(all)' ELSE course END AS course,
       count(*) AS runs
FROM runs
GROUP BY GROUPING SETS ((team), (course), ())
ORDER BY grouping(team), grouping(course), team, course;
-- team  | course | runs
-- blue  | (all)  | 3
-- green | (all)  | 1
-- red   | (all)  | 3
-- (all) | hill   | 3
-- (all) | park   | 4
-- (all) | (all)  | 7

-- The best time by team and course, by team, by course and in all (CUBE), where more
-- than one run counts.
SELECT team, course, min(seconds) AS best
FROM runs
GROUP BY CUBE (team, course)
HAVING count(*) > 1
ORDER BY grouping(team, course), team, course;
-- team | course | best
-- blue | hill   | 1720
-- red  | park   | 1490
-- blue | NULL   | 1490
-- red  | NULL   | 1490
-- NULL | hill   | 1655
-- NULL | park   | 1490
-- NULL | NULL   | 1490
