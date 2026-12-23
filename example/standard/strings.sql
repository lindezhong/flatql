-- The standard's string forms, PostgreSQL's meaning: SUBSTRING ... FROM ... FOR, TRIM ...
-- FROM, POSITION ... IN, OVERLAY ... PLACING; and SIMILAR TO, a pattern with | and
-- repetition that LIKE has not.

SELECT runner,
  substring(runner FROM 1 FOR 1) AS initial,
  position('a' IN runner) AS first_a,
  overlay(runner PLACING '**' FROM 2) AS hidden
FROM runs WHERE course = 'park' ORDER BY runner;
-- runner | initial | first_a | hidden
-- ana    | a       | 1       | a**
-- ben    | b       | 0       | b**
-- cho    | c       | 0       | c**
-- gus    | g       | 0       | g**

-- From a place before the first character: what exists of the range (substr counts a
-- negative start from the end).
SELECT substring('marathon' FROM -2 FOR 5) AS standard, substr('marathon', -2, 5) AS sqlite;
-- standard | sqlite
-- ma       | on

SELECT trim(LEADING '0' FROM '000123') AS number, trim(BOTH '*' FROM '**gold**') AS medal;
-- number | medal
-- 123    | gold

-- Runners whose name is a consonant, a vowel and a consonant, or begins with "ch".
SELECT runner FROM runs
WHERE runner SIMILAR TO '[b-df-hj-np-tv-z][aeiou][b-df-hj-np-tv-z]|ch%'
ORDER BY runner;
-- runner
-- ben
-- cho
-- dev
-- fay
-- gus

-- Times written m:ss: SIMILAR TO checks the whole text.
SELECT t, t SIMILAR TO '[0-9]{1,2}:[0-5][0-9]' AS valid
FROM (VALUES ('25:10'), ('7:05'), ('25:1'), ('x25:10')) AS v (t);
-- t      | valid
-- 25:10  | 1
-- 7:05   | 1
-- 25:1   | 0
-- x25:10 | 0

-- SUBSTRING ... SIMILAR: the part of the text between the pattern's two #".
SELECT t, SUBSTRING(t SIMILAR '%:#"[0-9]+#"' ESCAPE '#') AS seconds
FROM (VALUES ('25:10'), ('7:05'), ('late')) AS v (t);
-- t     | seconds
-- 25:10 | 10
-- 7:05  | 05
-- late  | NULL

-- LIKE_REGEX: a regular expression that matches a part of the text; the flag i: either case.
SELECT code, code LIKE_REGEX '^ab-\d+' FLAG 'i' AS ours, code LIKE_REGEX '\p{Lu}$' AS capital
FROM (VALUES ('AB-12'), ('ab-7X'), ('xab-1')) AS v (code);
-- code  | ours | capital
-- AB-12 | 1    | 0
-- ab-7X | 1    | 1
-- xab-1 | 0    | 0

-- The functions of regular expressions: how many, where, what, and in its place.
SELECT OCCURRENCES_REGEX('\d+' IN t) AS numbers, POSITION_REGEX('\d+' IN t OCCURRENCE 2) AS second,
  SUBSTRING_REGEX('(\d+)km' IN t GROUP 1) AS km, TRANSLATE_REGEX('(\d+)(km|m)' IN t WITH '$1 $2') AS t
FROM (VALUES ('12km in 58m'), ('5km')) AS v (t);
-- numbers | second | km | t
-- 2       | 9      | 12 | 12 km in 58 m
-- 1       | 0      | 5  | 5 km

-- A long string in parts, one to a line.
SELECT 'Every runner starts '
       'at the bridge.' AS notice;
-- notice
-- Every runner starts at the bridge.
