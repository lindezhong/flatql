-- Transactions: BEGIN, COMMIT, ROLLBACK, savepoints, isolation levels.

CREATE TABLE accounts (id INTEGER PRIMARY KEY, owner TEXT, balance INTEGER CHECK (balance >= 0));
INSERT INTO accounts VALUES (1, 'ann', 100), (2, 'bob', 20);

-- Nothing reaches the files before COMMIT; ROLLBACK undoes everything since BEGIN.

BEGIN;
UPDATE accounts SET balance = balance - 30 WHERE id = 1;
UPDATE accounts SET balance = balance + 30 WHERE id = 2;
COMMIT;

BEGIN;
DELETE FROM accounts;
ROLLBACK;

SELECT * FROM accounts;
-- id | owner | balance
-- 1  | ann   | 70
-- 2  | bob   | 50

-- A savepoint marks a point to roll back to without ending the transaction.

BEGIN;
INSERT INTO accounts VALUES (3, 'cy', 5);
SAVEPOINT before_fee;
UPDATE accounts SET balance = balance - 1;
ROLLBACK TO before_fee;
RELEASE before_fee;
COMMIT;

SELECT owner, balance FROM accounts ORDER BY id;
-- owner | balance
-- ann   | 70
-- bob   | 50
-- cy    | 5

-- SAVEPOINT outside a transaction starts one; its RELEASE commits it.

SAVEPOINT transfer;
UPDATE accounts SET balance = balance - 5 WHERE id = 3;
UPDATE accounts SET balance = balance + 5 WHERE id = 1;
RELEASE transfer;

SELECT owner, balance FROM accounts ORDER BY id;
-- owner | balance
-- ann   | 75
-- bob   | 50
-- cy    | 0

-- The isolation level: this transaction's, the session's, the database's default.

BEGIN ISOLATION LEVEL READ COMMITTED;
PRAGMA isolation_level;
-- isolation_level
-- read_committed
COMMIT;

SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL SERIALIZABLE;
PRAGMA isolation_level;
-- isolation_level
-- serializable

-- SQLite's PRAGMA table_info.

PRAGMA table_info(accounts);
-- cid | name    | type    | notnull | dflt_value | pk
-- 0   | id      | INTEGER | 0       | NULL       | 1
-- 1   | owner   | TEXT    | 0       | NULL       | 0
-- 2   | balance | INTEGER | 0       | NULL       | 0
