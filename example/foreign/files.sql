-- file_fdw: a file read as a table, as PostgreSQL's file_fdw reads one, in any flatql
-- format. readings.log is CSV a logger appends to; its extension is no format's, so the
-- database does not take it for one of its tables. The table reads it at each statement.

CREATE FOREIGN DATA WRAPPER file_fdw HANDLER file_fdw_handler VALIDATOR file_fdw_validator;
CREATE SERVER logs FOREIGN DATA WRAPPER file_fdw;

-- A relative name is the database's directory's; format names the format (else the
-- file's extension does), and the format's own options follow (csv's delimiter).
CREATE FOREIGN TABLE readings (at TEXT, sensor TEXT, celsius REAL)
  SERVER logs OPTIONS (filename 'readings.log', format 'csv');

-- The file's columns are matched by name; values take the columns' types.
SELECT sensor, count(*) AS n, round(avg(celsius), 2) AS mean, max(celsius) AS top
FROM readings GROUP BY sensor ORDER BY sensor;
-- sensor  | n | mean  | top
-- garage  | 2 | 8.38  | 9.5
-- kitchen | 3 | 20.25 | 21.0

-- Joined, kept, summed as a table: a table of the database keeps what is read.
CREATE TABLE daily AS
  SELECT substr(at, 1, 10) AS day, sensor, min(celsius) AS low, max(celsius) AS high
  FROM readings GROUP BY 1, 2;
SELECT * FROM daily ORDER BY sensor;
-- day        | sensor  | low   | high
-- 2026-01-05 | garage  | 7.25  | 9.5
-- 2026-01-05 | kitchen | 19.5  | 21.0

EXPLAIN QUERY PLAN SELECT * FROM readings WHERE sensor = 'garage';
-- id | parent | notused | detail
-- 1  | 0      | 0       | SCAN readings FOREIGN TABLE (Foreign File: readings.log)

-- Read-only, as file_fdw is.
INSERT INTO readings VALUES ('2026-01-06 08:00', 'garage', 6);
-- error: cannot insert into foreign table "readings"

-- Options are checked when the table is made, the file when it is read.
CREATE FOREIGN TABLE notes (line TEXT) SERVER logs OPTIONS (filename 'notes.txt');
-- error: the format of "notes.txt" is not known: the option format names one
CREATE FOREIGN TABLE gone (a TEXT) SERVER logs OPTIONS (filename 'gone.csv');
SELECT * FROM gone;
-- error: could not open file "gone.csv" for reading: No such file or directory
