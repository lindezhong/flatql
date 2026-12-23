-- Cursors: DECLARE, OPEN, FETCH, WHERE CURRENT OF, and FETCH ... INTO in a procedure.

CREATE TABLE tasks (id INTEGER PRIMARY KEY, name TEXT, done BOOLEAN DEFAULT FALSE);
INSERT INTO tasks (name) VALUES ('water plants'), ('call ana'), ('buy bread');

START TRANSACTION;
DECLARE todo SCROLL CURSOR FOR SELECT id, name FROM tasks WHERE NOT done ORDER BY name;
FETCH NEXT FROM todo;
-- id | name
-- 3  | buy bread
UPDATE tasks SET done = TRUE WHERE CURRENT OF todo;
CLOSE todo;

-- Opened again, the cursor has the rows there are now.
OPEN todo;
FETCH NEXT FROM todo;
-- id | name
-- 2  | call ana
FETCH LAST FROM todo;
-- id | name
-- 1  | water plants
COMMIT;

CREATE PROCEDURE next_task (OUT task TEXT)
  BEGIN ATOMIC
    DECLARE todo CURSOR FOR SELECT name FROM tasks WHERE NOT done ORDER BY id;
    OPEN todo;
    FETCH NEXT FROM todo INTO task;
    UPDATE tasks SET done = TRUE WHERE CURRENT OF todo;
    CLOSE todo;
  END;

CALL next_task(NULL);
-- task
-- water plants
CALL next_task(NULL);
-- task
-- call ana

-- SCROLL ... FOR UPDATE: a row written through the cursor is seen as it is now.
START TRANSACTION;
DECLARE names SCROLL CURSOR FOR SELECT id, name FROM tasks ORDER BY id FOR UPDATE OF name;
FETCH LAST FROM names;
-- id | name
-- 3  | buy bread
UPDATE tasks SET name = 'buy rye bread' WHERE CURRENT OF names;
FETCH RELATIVE 0 FROM names;
-- id | name
-- 3  | buy rye bread
COMMIT;

-- SENSITIVE: what is written while it is open is seen.
START TRANSACTION;
DECLARE live SENSITIVE CURSOR FOR SELECT name FROM tasks ORDER BY name;
FETCH NEXT FROM live;
-- name
-- buy rye bread
INSERT INTO tasks (name) VALUES ('call ben');
FETCH NEXT FROM live;
-- name
-- call ana
COMMIT;

-- Result sets: the cursors WITH RETURN a procedure leaves open.
CREATE PROCEDURE overview () DYNAMIC RESULT SETS 2
  BEGIN ATOMIC
    DECLARE open_ones CURSOR WITH RETURN FOR SELECT name FROM tasks WHERE NOT done ORDER BY name;
    DECLARE total CURSOR WITH RETURN FOR SELECT count(*) AS tasks FROM tasks;
    OPEN open_ones;
    OPEN total;
  END;

START TRANSACTION;
CALL overview();
ALLOCATE r CURSOR FOR PROCEDURE overview;
FETCH ALL FROM r;
-- name
-- call ben
CLOSE r;
FETCH NEXT FROM r;
-- tasks
-- 4
COMMIT;
