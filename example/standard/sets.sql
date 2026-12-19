-- INTERSECT ALL and EXCEPT ALL: set operations that count rows.

-- The runs of each course that the blue team can pair with a red team's run.
SELECT course FROM runs WHERE team = 'blue'
INTERSECT ALL
SELECT course FROM runs WHERE team = 'red';
-- course
-- hill
-- park

-- The runs of each course, less as many as the red team ran.
SELECT course FROM runs
EXCEPT ALL
SELECT course FROM runs WHERE team = 'red';
-- course
-- hill
-- hill
-- park
-- park

-- Without ALL, each row once: the courses the green team did not run.
SELECT course FROM runs EXCEPT SELECT course FROM runs WHERE team = 'green';
-- course
-- hill
