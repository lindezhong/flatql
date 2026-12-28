-- A file with its table's schema: db/books.yaml has $schema and what is with it, JSON Schema in
-- YAML, before its rows. Its columns, keys, defaults and comments are the table's, though no
-- CREATE TABLE declared it.

SELECT name, type, "notnull", dflt_value, pk FROM pragma_table_info('books');
-- name  | type         | notnull | dflt_value | pk
-- isbn  | VARCHAR(13)  | 0       | NULL       | 1
-- title | TEXT         | 1       | NULL       | 0
-- price | decimal(6,2) | 0       | NULL       | 0
-- lent  | BOOLEAN      | 1       | false      | 0

SELECT name, type_source, obj_description('books') AS about FROM flatql.table_list
WHERE name = 'books';
-- name  | type_source | about
-- books | schema      | What is on the shelf

SELECT title, price, lent FROM books ORDER BY title;
-- title                      | price | lent
-- Programming in Lua         | NULL  | true
-- The C Programming Language | 52.50 | false

INSERT INTO books (isbn, title, price) VALUES ('9780201896831', 'Fundamental Algorithms', 79.9);

INSERT INTO books (isbn, title) VALUES ('9780201896831', 'the same key');
-- error: UNIQUE constraint failed: books.isbn

UPDATE books SET price = -1;
-- error: CHECK constraint failed: price >= 0

-- A new table's file says what the table is, too, and each change of the table is written
-- there; WITH (schema = 'none') makes a file of records alone.

CREATE TABLE loans (id INTEGER PRIMARY KEY, isbn VARCHAR(13) NOT NULL, since DATE);
CREATE TABLE plain (id INTEGER) WITH (schema = 'none');
INSERT INTO loans (isbn, since) VALUES ('9788590379867', '2026-12-01');
ALTER TABLE loans RENAME COLUMN since TO lent_on;
COMMENT ON COLUMN loans.lent_on IS 'the first day';

PRAGMA integrity_check;
-- integrity_check
-- ok
