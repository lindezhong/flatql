-- System-versioned tables (0.13.0, doc/sql.md#system-versioned-tables): an UPDATE and a DELETE keep
-- the rows they take away in the table's file, with the time each was current. Run it with
--   flatql < example/standard/versions.sql

CREATE TABLE account (
  id INTEGER PRIMARY KEY, balance INTEGER,
  s TIMESTAMP(6) WITH TIME ZONE GENERATED ALWAYS AS ROW START,
  e TIMESTAMP(6) WITH TIME ZONE GENERATED ALWAYS AS ROW END,
  PERIOD FOR SYSTEM_TIME (s, e)
) WITH SYSTEM VERSIONING;
INSERT INTO account VALUES (1, 100, DEFAULT, DEFAULT);
INSERT INTO account (id, balance) VALUES (2, 50);
UPDATE account SET balance = 80 WHERE id = 1;
DELETE FROM account WHERE id = 2;

-- A query has the current rows; one ends at the end of the year 9999.
SELECT id, balance, e FROM account;
-- id | balance | e
-- 1  | 80      | 9999-12-31 23:59:59.999999+00

-- The rows as they were: at any time (the first and the last are open ends here), at one time.
SELECT id, balance FROM account
  FOR SYSTEM_TIME FROM DATE '2000-01-01' TO DATE '9000-01-01' ORDER BY id, balance;
-- id | balance
-- 1  | 80
-- 1  | 100
-- 2  | 50
SELECT count(*) FROM account FOR SYSTEM_TIME AS OF DATE '2000-01-01';
-- count(*)
-- 0

-- The times are the system's.
UPDATE account SET s = CURRENT_TIMESTAMP;
-- error: column "s" can only be updated to DEFAULT
TRUNCATE TABLE account;
-- error: cannot truncate system-versioned table "account"

-- An ordinary table gets versions later, and loses them.
CREATE TABLE note (id INTEGER PRIMARY KEY, body TEXT);
INSERT INTO note VALUES (1, 'first');
ALTER TABLE note ADD PERIOD FOR SYSTEM_TIME (s, e)
  ADD COLUMN s TIMESTAMP(6) GENERATED ALWAYS AS ROW START
  ADD COLUMN e TIMESTAMP(6) GENERATED ALWAYS AS ROW END;
ALTER TABLE note ADD SYSTEM VERSIONING;
UPDATE note SET body = 'second';
SELECT body FROM note
  FOR SYSTEM_TIME BETWEEN DATE '2000-01-01' AND DATE '9000-01-01' ORDER BY body;
-- body
-- first
-- second
ALTER TABLE note DROP SYSTEM VERSIONING;
ALTER TABLE note DROP PERIOD FOR SYSTEM_TIME;
SELECT * FROM note;
-- id | body
-- 1  | second
