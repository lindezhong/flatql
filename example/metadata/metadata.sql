-- The flatql database: what tables there are and how they are declared. CREATE TABLE
-- writes rows to its system tables, kept in db/.flatql/ as JSON files; tables nobody
-- declared (people.csv here) are inferred and listed by table_list only.

CREATE TABLE tasks (
  id INTEGER PRIMARY KEY,
  title TEXT NOT NULL,
  owner TEXT COLLATE NOCASE,
  done BOOLEAN DEFAULT false,
  UNIQUE (owner, title)
) USING yaml;

SELECT schema, name, type, format FROM flatql.tables;
-- schema | name  | type  | format
-- main   | tasks | table | yaml

SELECT cid, name, type, "notnull", dflt_value, pk, collation FROM flatql.columns
WHERE tbl_name = 'tasks';
-- cid | name  | type    | notnull | dflt_value | pk | collation
-- 0   | id    | INTEGER | false   | NULL       | 1  | NULL
-- 1   | title | TEXT    | true    | NULL       | 0  | NULL
-- 2   | owner | TEXT    | false   | NULL       | 0  | NOCASE
-- 3   | done  | BOOLEAN | false   | false      | 0  | NULL

SELECT name, "unique", origin FROM flatql.indexes WHERE tbl_name = 'tasks';
-- name                     | unique | origin
-- flatql_autoindex_tasks_1 | true   | pk
-- flatql_autoindex_tasks_2 | true   | u

SELECT index_name, seqno, name, coll FROM flatql.index_columns WHERE tbl_name = 'tasks';
-- index_name               | seqno | name  | coll
-- flatql_autoindex_tasks_1 | 0     | id    | BINARY
-- flatql_autoindex_tasks_2 | 0     | owner | NOCASE
-- flatql_autoindex_tasks_2 | 1     | title | BINARY

-- CREATE INDEX adds rows of its own (origin c): an ordered index by default, here on an
-- expression, and a partial one.

CREATE INDEX tasks_title ON tasks (lower(title));
CREATE INDEX tasks_open ON tasks USING hash (owner) WHERE NOT done;

SELECT name, "unique", origin, type, where_sql FROM flatql.indexes
WHERE tbl_name = 'tasks' AND origin = 'c';
-- name        | unique | origin | type    | where_sql
-- tasks_title | false  | c      | ordered | NULL
-- tasks_open  | false  | c      | hash    | NOT done

SELECT index_name, cid, name, expr FROM flatql.index_columns
WHERE tbl_name = 'tasks' AND index_name LIKE 'tasks_%';
-- index_name  | cid | name  | expr
-- tasks_title | -2  | NULL  | lower(title)
-- tasks_open  | 2   | owner | NULL

-- table_list is computed: every table, declared or inferred.

SELECT schema, name, type, ncol, format, type_source FROM flatql.table_list
WHERE schema <> 'flatql';
-- schema | name   | type  | ncol | format | type_source
-- main   | people | table | 2    | csv    | inferred
-- main   | tasks  | table | 4    | yaml   | declared

-- SQL writes the system tables (but settings, databases, extensions, backups and SQL/MED's,
-- which have their statements): a change does what the DDL with that effect does. A column
-- renamed is ALTER TABLE ... RENAME COLUMN; its type changed, the rows are converted.

INSERT INTO tasks (title, owner) VALUES ('write', 'ann'), ('read', 'bob');

UPDATE flatql.columns SET name = 'who', collation = NULL
WHERE tbl_name = 'tasks' AND name = 'owner';

SELECT title, who FROM tasks ORDER BY id;
-- title | who
-- write | ann
-- read  | bob

UPDATE flatql.columns SET type = 'INTEGER' WHERE tbl_name = 'tasks' AND name = 'title';
-- error: cannot store TEXT value in INTEGER column tasks.title

-- The computed tables stay read-only.

DELETE FROM flatql.table_list;
-- error: table flatql.table_list may not be modified
