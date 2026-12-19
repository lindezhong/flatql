-- The standard's OFFSET and FETCH FIRST, in place of LIMIT.

-- The three fastest runs.
SELECT runner, seconds FROM runs ORDER BY seconds FETCH FIRST 3 ROWS ONLY;
-- runner | seconds
-- ben    | 1490
-- cho    | 1490
-- ana    | 1510

-- The next page of two, after the first three.
SELECT runner, seconds FROM runs ORDER BY seconds OFFSET 3 ROWS FETCH NEXT 2 ROWS ONLY;
-- runner | seconds
-- gus    | 1600
-- eli    | 1655

-- The fastest run, and every run as fast: ties are not cut off.
SELECT runner, seconds FROM runs ORDER BY seconds FETCH FIRST 1 ROW WITH TIES;
-- runner | seconds
-- ben    | 1490
-- cho    | 1490

-- The slowest run on the hill course, with those that tie with it.
SELECT runner, course, seconds FROM runs WHERE course = 'hill'
ORDER BY seconds DESC FETCH FIRST ROW WITH TIES;
-- runner | course | seconds
-- dev    | hill   | 1720
-- fay    | hill   | 1720
