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

-- The times are the system's.
UPDATE account SET s = CURRENT_TIMESTAMP;
-- error: column "s" can only be updated to DEFAULT
TRUNCATE TABLE account;
-- error: cannot truncate system-versioned table "account"
