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

-- The options, as PostgreSQL's; flatql.sequence_list shows them with the last value.
CREATE SEQUENCE lane AS smallint MINVALUE 1 MAXVALUE 3 CYCLE;
SELECT nextval('lane'), nextval('lane'), nextval('lane'), nextval('lane');
-- nextval('lane') | nextval('lane') | nextval('lane') | nextval('lane')
-- 1               | 2               | 3               | 1
SELECT name, data_type, min_value, max_value, cycle, last_value FROM flatql.sequence_list;
-- name | data_type | min_value | max_value        | cycle | last_value
-- bib  | bigint    | 1         | 9007199254740991 | false | 201
-- lane | smallint  | 1         | 3                | true  | 1

-- OWNED BY ties a sequence to a column: dropped with its table.
ALTER SEQUENCE bib OWNED BY entrants.bib;
DROP TABLE entrants;
SELECT name FROM flatql.sequence_list;
-- name
-- lane
