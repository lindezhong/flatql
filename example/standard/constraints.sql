-- NOT ENFORCED: a CHECK or a foreign key written down and not checked, until ALTER
-- CONSTRAINT enforces it.

CREATE TABLE sensors (id INTEGER PRIMARY KEY, place TEXT);
CREATE TABLE readings (
  sensor INTEGER REFERENCES sensors NOT ENFORCED,
  value REAL CONSTRAINT sane CHECK (value < 1000) NOT ENFORCED
);
INSERT INTO sensors VALUES (1, 'roof');
INSERT INTO readings VALUES (1, 21.5), (7, 9999);
SELECT constraint_name, constraint_type, enforced
  FROM information_schema.table_constraints WHERE table_name = 'readings';
-- constraint_name      | constraint_type | enforced
-- sane                 | CHECK           | NO
-- readings_sensor_fkey | FOREIGN KEY     | NO

ALTER TABLE readings ALTER CONSTRAINT sane ENFORCED;
-- error: constraint failed
DELETE FROM readings WHERE value >= 1000;
ALTER TABLE readings ALTER CONSTRAINT sane ENFORCED;
INSERT INTO readings VALUES (1, 5000);
-- error: CHECK constraint failed: sane
ALTER TABLE readings ALTER CONSTRAINT readings_sensor_fkey ENFORCED;
INSERT INTO readings VALUES (7, 20);
-- error: FOREIGN KEY constraint failed

-- A CHECK with a subquery holds when each statement ends, whichever table it wrote.
CREATE TABLE products (id INTEGER PRIMARY KEY, retired BOOLEAN);
CREATE TABLE lines (
  product INTEGER CHECK (product IN (SELECT id FROM products WHERE NOT retired)),
  amount INTEGER,
  CONSTRAINT stock CHECK ((SELECT sum(amount) FROM lines) <= 100)
);
INSERT INTO products VALUES (1, FALSE), (2, TRUE);
INSERT INTO lines VALUES (1, 60);
INSERT INTO lines VALUES (2, 1);
-- error: CHECK constraint failed: product IN (SELECT id FROM products WHERE NOT retired)
INSERT INTO lines VALUES (1, 50);
-- error: CHECK constraint failed: stock
UPDATE products SET retired = TRUE;
-- error: CHECK constraint failed: product IN (SELECT id FROM products WHERE NOT retired)

-- An assertion is a condition of the whole database; deferred, of the transaction.
CREATE ASSERTION sold CHECK (
  NOT EXISTS (SELECT 1 FROM products p WHERE id NOT IN (SELECT product FROM lines) AND NOT retired)
) INITIALLY DEFERRED;
INSERT INTO products VALUES (3, FALSE);
-- error: assertion "sold" violated
BEGIN;
INSERT INTO products VALUES (3, FALSE);
INSERT INTO lines VALUES (3, 5);
COMMIT;
DROP ASSERTION sold;

-- UNIQUE (VALUE): no row twice, whatever columns the table has.
CREATE TABLE visits (day DATE, room TEXT, UNIQUE (VALUE));
INSERT INTO visits VALUES (DATE '2026-01-05', 'A'), (DATE '2026-01-05', 'B');
INSERT INTO visits VALUES (DATE '2026-01-05', 'A');
-- error: UNIQUE constraint failed: visits.day, visits.room

-- MATCH PARTIAL: what is known of a key must be a parent row's; the reservation goes with the
-- last room that fits it.
CREATE TABLE rooms (floor INTEGER, number INTEGER, PRIMARY KEY (floor, number));
CREATE TABLE reservations (
  guest TEXT, floor INTEGER, number INTEGER,
  FOREIGN KEY (floor, number) REFERENCES rooms MATCH PARTIAL ON DELETE CASCADE
);
INSERT INTO rooms VALUES (1, 1), (1, 2), (2, 1);
INSERT INTO reservations VALUES ('Ann', 1, 2), ('Bo', 1, NULL);
INSERT INTO reservations VALUES ('Cy', 3, NULL);
-- error: FOREIGN KEY constraint failed
DELETE FROM rooms WHERE floor = 1 AND number = 2;
SELECT guest FROM reservations;
-- guest
-- Bo
DELETE FROM rooms WHERE floor = 1;
SELECT count(*) FROM reservations;
-- count(*)
-- 0
