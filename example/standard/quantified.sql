-- Comparing with every row of a subquery: ANY (or SOME) and ALL.

-- The park runs faster than every hill run.
SELECT runner, seconds FROM runs
WHERE course = 'park' AND seconds < ALL (SELECT seconds FROM runs WHERE course = 'hill')
ORDER BY seconds, runner;
-- runner | seconds
-- ben    | 1490
-- cho    | 1490
-- ana    | 1510
-- gus    | 1600

-- The runs slower than at least one run of the green team.
SELECT runner, seconds FROM runs
WHERE seconds > ANY (SELECT seconds FROM runs WHERE team = 'green')
ORDER BY seconds, runner;
-- runner | seconds
-- eli    | 1655
-- dev    | 1720
-- fay    | 1720

-- Each team's runs that are its best on their course (a correlated subquery).
SELECT team, runner, course, seconds FROM runs AS r
WHERE seconds <= ALL (SELECT seconds FROM runs WHERE team = r.team AND course = r.course)
ORDER BY team, course, runner;
-- team  | runner | course | seconds
-- blue  | dev    | hill   | 1720
-- blue  | fay    | hill   | 1720
-- blue  | ben    | park   | 1490
-- green | gus    | park   | 1600
-- red   | eli    | hill   | 1655
-- red   | cho    | park   | 1490
