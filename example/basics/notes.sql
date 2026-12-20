-- A table of notes: create it, add rows, query, change and remove them.

CREATE TABLE notes (
  id INTEGER PRIMARY KEY,      -- NULL takes the next number
  title TEXT NOT NULL,
  done BOOLEAN DEFAULT false,
  priority INTEGER DEFAULT 2
);

INSERT INTO notes (title) VALUES ('write the parser'), ('write the executor');
INSERT INTO notes (title, done, priority) VALUES ('write the lexer', TRUE, 1);

SELECT * FROM notes;
-- id | title              | done  | priority
-- 1  | write the parser   | false | 2
-- 2  | write the executor | false | 2
-- 3  | write the lexer    | true  | 1

-- Filter, sort, limit.

SELECT id, title FROM notes WHERE NOT done ORDER BY id;
-- id | title
-- 1  | write the parser
-- 2  | write the executor

SELECT title FROM notes ORDER BY priority, title DESC LIMIT 2;
-- title
-- write the lexer
-- write the parser

-- Aggregates, per group.

SELECT done, count(*) AS n, min(priority) AS top FROM notes GROUP BY done;
-- done  | n | top
-- false | 2 | 2
-- true  | 1 | 1

-- Change and remove rows.

UPDATE notes SET done = TRUE, priority = priority + 1 WHERE id = 1;

DELETE FROM notes WHERE done AND priority > 2;

SELECT id, title, done, priority FROM notes ORDER BY id;
-- id | title              | done  | priority
-- 2  | write the executor | false | 2
-- 3  | write the lexer    | true  | 1

-- A failed statement changes nothing: here the second row breaks the primary key.

INSERT INTO notes (id, title) VALUES (10, 'new'), (2, 'clash');
-- error: UNIQUE constraint failed: notes.id

SELECT count(*) FROM notes;
-- count(*)
-- 2

-- RETURNING: the rows a change made, as stored (with defaults and the new id) or removed.

INSERT INTO notes (title) VALUES ('write the docs') RETURNING id, done, priority;
-- id | done  | priority
-- 4  | false | 2

DELETE FROM notes WHERE done RETURNING title;
-- title
-- write the lexer

-- Conflicts: skip the rows in the way, or update them (UPSERT).

INSERT OR IGNORE INTO notes (id, title) VALUES (4, 'taken'), (5, 'write the tests');

INSERT INTO notes (id, title, priority) VALUES (5, 'write the tests', 1)
  ON CONFLICT (id) DO UPDATE SET priority = excluded.priority
  RETURNING id, title, priority;
-- id | title           | priority
-- 5  | write the tests | 1

-- A constraint may carry its own algorithm, for statements that name none.
CREATE TABLE tags (name TEXT UNIQUE ON CONFLICT IGNORE, note_id INTEGER);

INSERT INTO tags VALUES ('home', 1), ('work', 2), ('home', 3);

SELECT name, note_id FROM tags ORDER BY name;
-- name | note_id
-- home | 1
-- work | 2

-- WITHOUT ROWID: the primary key is the only key, and its columns are NOT NULL: every
-- row names its own (even an INTEGER PRIMARY KEY takes no number by itself).
CREATE TABLE note_links (note_id INTEGER, url TEXT, PRIMARY KEY (note_id, url)) WITHOUT ROWID;

INSERT INTO note_links VALUES (1, 'https://example.com/parser');

INSERT INTO note_links (url) VALUES ('https://example.com/orphan');
-- error: NOT NULL constraint failed: note_links.note_id

SELECT * FROM note_links;
-- note_id | url
-- 1       | https://example.com/parser
