-- LATERAL: a subquery in FROM that reads the terms before it, made again for each of their
-- rows; WITH ORDINALITY: a function's rows numbered.

-- Each team's two fastest runs: a "top n per group" without window functions.
SELECT t.team, f.runner, f.seconds
FROM (SELECT DISTINCT team FROM runs) AS t,
  LATERAL (SELECT runner, seconds FROM runs WHERE runs.team = t.team
           ORDER BY seconds LIMIT 2) AS f
ORDER BY t.team, f.seconds, f.runner;
-- team  | runner | seconds
-- blue  | ben    | 1490
-- blue  | dev    | 1720
-- green | gus    | 1600
-- red   | cho    | 1490
-- red   | ana    | 1510

-- LEFT JOIN LATERAL ... ON true keeps a row the subquery gives none for: no one in gold
-- has run yet.
SELECT t.team, f.runner
FROM (VALUES ('red'), ('blue'), ('gold')) AS t (team)
LEFT JOIN LATERAL (SELECT runner FROM runs WHERE runs.team = t.team
                   ORDER BY seconds LIMIT 1) AS f ON true;
-- team | runner
-- red  | cho
-- blue | ben
-- gold | NULL

-- One term's values used by the next: minutes, then the pace per km of a 5 km run.
SELECT runner, m.minutes, p.pace
FROM runs,
  LATERAL (SELECT round(seconds / 60.0, 1) AS minutes) AS m,
  LATERAL (SELECT round(m.minutes / 5, 2) AS pace) AS p
WHERE course = 'park'
ORDER BY p.pace;
-- runner | minutes | pace
-- ben    | 24.8    | 4.96
-- cho    | 24.8    | 4.96
-- ana    | 25.2    | 5.04
-- gus    | 26.7    | 5.34

-- Without LATERAL a subquery does not see the terms before it.
SELECT * FROM runs, (SELECT runs.runner) AS s;
-- error: no such column: runs.runner

-- WITH ORDINALITY: the places in a list kept as a column.
SELECT o.ordinality AS place, o.value AS runner
FROM json_each('["cho", "ben", "ana"]') WITH ORDINALITY AS o
ORDER BY place;
-- place | runner
-- 1     | cho
-- 2     | ben
-- 3     | ana
