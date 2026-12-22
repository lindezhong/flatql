-- SQLite's PRAGMAs that list a schema read the flatql database, and each that gives rows
-- is also a table-valued function, pragma_<name>(arg, schema), to join and filter.

CREATE TABLE tasks (
  id INTEGER PRIMARY KEY,
  title TEXT NOT NULL,
  owner TEXT COLLATE NOCASE,
  points INTEGER CHECK (points > 0),
  UNIQUE (owner, title)
);
CREATE INDEX tasks_points ON tasks (points DESC);

PRAGMA index_list(tasks);
-- seq | name                     | unique | origin | partial
-- 0   | tasks_points             | 0      | c      | 0
-- 1   | flatql_autoindex_tasks_2 | 1      | u      | 0
-- 2   | flatql_autoindex_tasks_1 | 1      | pk     | 0

PRAGMA index_xinfo(flatql_autoindex_tasks_2);
-- seqno | cid | name  | desc | coll   | key
-- 0     | 2   | owner | 0    | NOCASE | 1
-- 1     | 1   | title | 0    | BINARY | 1

-- A table's columns with the indexes they are in.

SELECT c.name, group_concat(l.name, ', ') AS indexes
FROM pragma_table_info('tasks') AS c
LEFT JOIN pragma_index_list('tasks') AS l
  ON c.name IN (SELECT name FROM pragma_index_info(l.name))
GROUP BY c.cid ORDER BY c.cid;
-- name   | indexes
-- id     | flatql_autoindex_tasks_1
-- title  | flatql_autoindex_tasks_2
-- owner  | flatql_autoindex_tasks_2
-- points | tasks_points

-- A file's rows are checked against its table's types and keys when they are read;
-- integrity_check also checks the NOT NULLs, CHECKs and lengths (VARCHAR(80)), which a file
-- edited by hand may break, and lists the files that fail to read. people.csv is inferred: it
-- declares none.

INSERT INTO tasks (title, owner, points) VALUES ('write', 'ann', 3);

PRAGMA integrity_check;
-- integrity_check
-- ok

-- user_version: a number for the application's own use (its schema's version, say), kept
-- in .flatql/settings.json.

PRAGMA user_version = 2;

PRAGMA user_version;
-- user_version
-- 2

SELECT name FROM pragma_function_list WHERE name LIKE 'json_a%' GROUP BY name;
-- name
-- json_array
-- json_array_insert
-- json_array_length
-- json_arrayagg
