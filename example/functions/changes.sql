-- changes(), total_changes() and last_insert_rowid(): what the last statements changed.

CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT, done BOOLEAN DEFAULT false);
CREATE TABLE history (id INTEGER PRIMARY KEY, note INTEGER, what TEXT);
CREATE TRIGGER noted AFTER INSERT ON notes BEGIN
  INSERT INTO history (note, what) VALUES (new.id, 'added');
END;

INSERT INTO notes (title) VALUES ('buy milk'), ('call home'), ('write report');

-- 3 notes; the trigger's 3 history rows count in total_changes() only; the last note's id.
SELECT changes(), total_changes(), last_insert_rowid();
-- changes() | total_changes() | last_insert_rowid()
-- 3         | 6               | 3

-- The new note's row, by its id.
INSERT INTO notes (title) VALUES ('water plants');
SELECT * FROM notes WHERE id = last_insert_rowid();
-- id | title        | done
-- 4  | water plants | false

UPDATE notes SET done = true WHERE id <= 2;
SELECT changes();
-- changes()
-- 2

DELETE FROM notes WHERE done;
SELECT changes(), total_changes();
-- changes() | total_changes()
-- 2         | 12

-- sqlite_version() is flatql's own version (three numbers), not SQLite's.
SELECT typeof(sqlite_version()), sqlite_version() GLOB '[0-9]*.[0-9]*.[0-9]*';
-- typeof(sqlite_version()) | sqlite_version() GLOB '[0-9]*.[0-9]*.[0-9]*'
-- text                     | 1

-- sqlite_source_id() names flatql; sqlite_compileoption_used() answers for the options of
-- SQLite's build that flatql behaves as.
SELECT sqlite_source_id() = 'flatql ' || sqlite_version() AS ours,
  sqlite_compileoption_used('ENABLE_UPDATE_DELETE_LIMIT') AS delete_limit,
  sqlite_compileoption_used('SQLITE_ENABLE_FTS5') AS fts5;
-- ours | delete_limit | fts5
-- 1    | 1            | 0
