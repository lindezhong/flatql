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
