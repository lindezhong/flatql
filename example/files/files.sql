-- Tables are files: notes.json (JSON with comments), prices.csv and team.yaml in db/. Their
-- columns and types are inferred from the data (no CREATE TABLE needed).

SELECT name, format, ncol, type_source FROM flatql.table_list WHERE schema = 'main';
-- name   | format | ncol | type_source
-- notes  | json   | 4    | inferred
-- prices | csv    | 3    | inferred
-- team   | yaml   | 3    | inferred

-- JSON: numbers, booleans and nested values (JSON) as written; a missing key is NULL.

SELECT id, title, done, tags, typeof(tags) FROM notes;
-- id | title          | done  | tags             | typeof(tags)
-- 1  | buy milk       | false | ["home"]         | json
-- 2  | write the docs | true  | ["work", "docs"] | json
-- 3  | call Ana       | false | NULL             | null

-- CSV: an empty field is NULL; a quoted field may hold commas.

SELECT item, price, stock, typeof(price) FROM prices ORDER BY price;
-- item         | price | stock | typeof(price)
-- apple        | 0.5   | 120   | real
-- pear         | 0.75  | NULL  | real
-- melon, large | 3.2   | 4     | real

-- YAML: nested blocks and flow sequences are JSON values.

SELECT name, role, skills FROM team;
-- name | role | skills
-- Ana  | lead | ["sql", "lua"]
-- Ben  | dev  | ["csv"]

-- Changes rewrite only the values that changed: notes.json keeps its comments, the
-- trailing "// finished" included; a new row is added in the file's style.

UPDATE notes SET done = TRUE WHERE id = 1;
INSERT INTO notes (id, title, done) VALUES (4, 'water the plants', false);
UPDATE prices SET stock = 80 WHERE item = 'pear';
INSERT INTO team (name, role, skills) VALUES ('Cleo', 'dev', '["yaml"]');

SELECT id, done FROM notes WHERE done;
-- id | done
-- 1  | true
-- 2  | true

SELECT item, stock FROM prices WHERE stock IS NOT NULL;
-- item         | stock
-- apple        | 120
-- pear         | 80
-- melon, large | 4

SELECT count(*) FROM team;
-- count(*)
-- 3

-- VACUUM writes each file anew in the canonical layout (JSON a record per line, YAML block
-- style, CSV quoted only where needed), as if every row had been inserted into an empty
-- file; comments stay, "// finished" moving to a line above its record. The rows are the
-- same. VACUUM INTO 'path' would write such a copy elsewhere.

VACUUM;

SELECT id, title, done FROM notes;
-- id | title            | done
-- 1  | buy milk         | true
-- 2  | write the docs   | true
-- 3  | call Ana         | false
-- 4  | water the plants | false
