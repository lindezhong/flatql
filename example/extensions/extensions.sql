-- An extension (textkit/, in the search path the examples are run with:
-- extension_path = { "example/extensions" }) adds a file format, a function, an
-- aggregate, a table-valued function, a collation, a data type and an index type.
-- doc/extensions.md tells how to write one.

-- Which extensions the search path has, and which are enabled: none yet.
SELECT name, default_version, comment FROM flatql.available_extensions;
-- name    | default_version | comment
-- textkit | 1.0             | plain-text notes as a table, and text helpers

-- todo.txt is not a table until an extension gives flatql its format.
SELECT * FROM todo;
-- error: no such table: todo

-- CREATE EXTENSION declares it in .flatql/extensions.json: whoever opens this
-- database with textkit in the search path gets it, without asking.
CREATE EXTENSION textkit;

SELECT extname, extversion, scope, state FROM flatql.extension_status;
-- extname | extversion | scope    | state
-- textkit | 1.0        | declared | enabled

-- Each line that is not blank nor a comment is a row.
SELECT line FROM todo;
-- line
-- buy milk
-- call Ana about the trip
-- item 10: review the parser
-- item 2: write the docs
-- item 1: plan 0.2.0

SELECT name, format, format_level FROM flatql.table_list WHERE schema = 'main' ORDER BY name;
-- name  | format | format_level
-- hours | json   | cst
-- todo  | txt    | cst

-- COLLATE natural orders the numbers in text as numbers.
SELECT line FROM todo WHERE line LIKE 'item%' ORDER BY line COLLATE natural;
-- line
-- item 1: plan 0.2.0
-- item 2: write the docs
-- item 10: review the parser

SELECT line FROM todo WHERE line LIKE 'item%' ORDER BY line;
-- line
-- item 10: review the parser
-- item 1: plan 0.2.0
-- item 2: write the docs

-- A function.
SELECT slugify(line) AS slug FROM todo WHERE line LIKE 'call%';
-- slug
-- call-ana-about-the-trip

-- A table-valued function: a row for each word of a line; the words of more than one.
SELECT w.word, count(*) AS n FROM todo t, words(t.line) w
GROUP BY w.word HAVING n > 1 ORDER BY w.word;
-- word | n
-- 0    | 2
-- 2    | 2
-- item | 3
-- the  | 3

-- An aggregate: the geometric mean of each one's hours.
SELECT who, round(geomean(hours), 3) AS geomean, sum(hours) AS total FROM hours GROUP BY who;
-- who | geomean | total
-- ana | 3.873   | 8.0
-- ben | 1.732   | 3.5

-- An extension's aggregate is a window function too: here a running geometric mean.
SELECT who, hours, round(geomean(hours) OVER (PARTITION BY who ORDER BY hours), 3) AS so_far
FROM hours ORDER BY who, hours;
-- who | hours | so_far
-- ana | 3.0   | 3.0
-- ana | 5.0   | 3.873
-- ben | 1.5   | 1.5
-- ben | 2.0   | 1.732

-- A data type: a semver column holds versions, TEXT in the file, compared by their
-- numbers. Values are checked and made canonical (the v and leading zeros dropped).
CREATE TABLE releases (name TEXT, version semver);
INSERT INTO releases VALUES ('first', 'v0.9.0'), ('fix', '0.10.1'), ('big', '0.010.0');

SELECT name, version FROM releases ORDER BY version;
-- name  | version
-- first | 0.9.0
-- big   | 0.10.0
-- fix   | 0.10.1

SELECT name FROM releases WHERE version > 'v0.9.0' ORDER BY name;
-- name
-- big
-- fix

INSERT INTO releases VALUES ('next', 'soon');
-- error: cannot store soon in semver column releases.version: semver: not a version: soon

-- An index type: USING trigram keeps each line's three-letter pieces, so LIKE '%...%'
-- reads only the lines that have them (and checks those against the LIKE). A table is
-- indexed once declared: CREATE TABLE adopts todo.txt as it is.
CREATE TABLE todo (line TEXT) USING txt;
CREATE INDEX todo_words ON todo USING trigram (line);

SELECT line FROM todo WHERE line LIKE '%the trip%';
-- line
-- call Ana about the trip

-- Writes go back line by line: the comments and the blank line stay where they are.
UPDATE todo SET line = 'buy oat milk' WHERE line = 'buy milk';
DELETE FROM todo WHERE line LIKE 'item 1:%';
INSERT INTO todo VALUES ('item 3: release');

SELECT count(*) AS lines FROM todo;
-- lines
-- 5

-- What a line cannot be, the format refuses.
INSERT INTO todo VALUES ('# not a task');
-- error: format txt: a line cannot be blank nor start with "#": "# not a task"

-- A table that uses an extension keeps it from being dropped.
CREATE TABLE tags (name TEXT COLLATE natural);
DROP EXTENSION textkit;
-- error: cannot drop extension textkit because table releases, table todo, table tags depend on it
