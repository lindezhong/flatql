-- Sequences: counters that hand out each value once, as PostgreSQL's. nextval is
-- committed at once: a ROLLBACK does not take its value back.

CREATE SEQUENCE bib START WITH 100;
CREATE TABLE entrants (bib INTEGER DEFAULT (nextval('bib')), name TEXT);
INSERT INTO entrants (name) VALUES ('Ana'), ('Ben');
SELECT bib, name FROM entrants;
-- bib | name
-- 100 | Ana
-- 101 | Ben

-- A rolled back INSERT leaves a gap: 102 is gone.
BEGIN;
INSERT INTO entrants (name) VALUES ('Cy');
ROLLBACK;
INSERT INTO entrants (name) VALUES ('Dee');
SELECT bib, name FROM entrants;
-- bib | name
-- 100 | Ana
-- 101 | Ben
-- 103 | Dee

-- currval: this connection's last value; setval moves the sequence.
SELECT currval('bib') AS last, setval('bib', 200) AS set_to, nextval('bib') AS next;
-- last | set_to | next
-- 103  | 200    | 201

-- The standard's NEXT VALUE FOR gives a row one value, however often it stands there.
SELECT NEXT VALUE FOR bib AS a, NEXT VALUE FOR bib AS b, column1 AS name FROM (VALUES ('Eve'), ('Flo'));
-- a   | b   | name
-- 202 | 202 | Eve
-- 203 | 203 | Flo

-- The options, as PostgreSQL's; flatql.sequence_list shows them with the last value.
CREATE SEQUENCE lane AS smallint MINVALUE 1 MAXVALUE 3 CYCLE;
SELECT nextval('lane'), nextval('lane'), nextval('lane'), nextval('lane');
-- nextval('lane') | nextval('lane') | nextval('lane') | nextval('lane')
-- 1               | 2               | 3               | 1
SELECT name, data_type, min_value, max_value, cycle, last_value FROM flatql.sequence_list;
-- name | data_type | min_value | max_value        | cycle | last_value
-- bib  | bigint    | 1         | 9007199254740991 | false | 203
-- lane | smallint  | 1         | 3                | true  | 1

-- OWNED BY ties a sequence to a column: dropped with its table.
ALTER SEQUENCE bib OWNED BY entrants.bib;
DROP TABLE entrants;
SELECT name FROM flatql.sequence_list;
-- name
-- lane

-- An identity column has a sequence of its own. GENERATED ALWAYS takes no value unless
-- OVERRIDING SYSTEM VALUE; BY DEFAULT takes one.
CREATE TABLE heats (id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY, lane INTEGER);
INSERT INTO heats (lane) VALUES (4), (5);
INSERT INTO heats VALUES (10, 6);
-- error: cannot insert a non-DEFAULT value into column "id"
INSERT INTO heats OVERRIDING SYSTEM VALUE VALUES (10, 6);
SELECT id, lane FROM heats;
-- id | lane
-- 1  | 4
-- 2  | 5
-- 10 | 6

-- SERIAL: PostgreSQL's shorthand for a column whose DEFAULT is its sequence's nextval.
CREATE TABLE clubs (id serial PRIMARY KEY, name TEXT);
INSERT INTO clubs (name) VALUES ('Harriers'), ('Striders');
SELECT id, name FROM clubs;
-- id | name
-- 1  | Harriers
-- 2  | Striders
SELECT name, owned_by FROM flatql.sequence_list;
-- name         | owned_by
-- clubs_id_seq | clubs.id
-- heats_id_seq | heats.id
-- lane         | NULL

-- TRUNCATE ... RESTART IDENTITY starts them again.
TRUNCATE heats, clubs RESTART IDENTITY;
INSERT INTO clubs (name) VALUES ('Pacers');
SELECT id, name FROM clubs;
-- id | name
-- 1  | Pacers
