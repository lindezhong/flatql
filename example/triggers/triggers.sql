-- Triggers: SQL that runs for each row an INSERT, UPDATE or DELETE writes, BEFORE or
-- AFTER the write. NEW is the row written, OLD the row as it was.

CREATE TABLE accounts (id INTEGER PRIMARY KEY, owner TEXT, balance INTEGER NOT NULL);

CREATE TABLE history (account INTEGER, change INTEGER, note TEXT);

-- Every change of a balance, kept in history.
CREATE TRIGGER keep_history AFTER UPDATE OF balance ON accounts
WHEN new.balance <> old.balance
BEGIN
  INSERT INTO history VALUES (new.id, new.balance - old.balance, 'update');
END;

-- A new account's first deposit.
CREATE TRIGGER opened AFTER INSERT ON accounts
BEGIN
  INSERT INTO history VALUES (new.id, new.balance, 'opened');
END;

-- No balance below zero: RAISE fails the statement with its message.
CREATE TRIGGER no_overdraft BEFORE UPDATE OF balance ON accounts
WHEN new.balance < 0
BEGIN
  SELECT RAISE(ABORT, 'insufficient funds');
END;

INSERT INTO accounts (owner, balance) VALUES ('ada', 100), ('grace', 50);

UPDATE accounts SET balance = balance - 30 WHERE owner = 'ada';

UPDATE accounts SET balance = balance - 80 WHERE owner = 'grace';
-- error: insufficient funds

SELECT account, change, note FROM history;
-- account | change | note
-- 1       | 100    | opened
-- 2       | 50     | opened
-- 1       | -30    | update

-- RAISE(IGNORE) leaves the row out and lets the statement go on: closed accounts stay.
CREATE TRIGGER keep_funded BEFORE DELETE ON accounts
WHEN old.balance > 0
BEGIN
  SELECT RAISE(IGNORE);
END;

UPDATE accounts SET balance = 0 WHERE owner = 'grace';

DELETE FROM accounts;

SELECT id, owner, balance FROM accounts;
-- id | owner | balance
-- 1  | ada   | 70

-- They are rows of flatql.tables, of type trigger, with their text.
SELECT name, type FROM flatql.tables WHERE type = 'trigger' ORDER BY name;
-- name          | type
-- keep_funded   | trigger
-- keep_history  | trigger
-- no_overdraft  | trigger
-- opened        | trigger

-- A table dropped takes its triggers with it.
DROP TABLE accounts;

SELECT count(*) FROM flatql.tables WHERE type = 'trigger';
-- count(*)
-- 0

-- A view is written through its INSTEAD OF triggers: here a price in dollars over cents.
CREATE TABLE items (id INTEGER PRIMARY KEY, cents INTEGER);

INSERT INTO items VALUES (1, 250);

CREATE VIEW priced AS SELECT id, cents / 100.0 AS price FROM items;

CREATE TRIGGER priced_update INSTEAD OF UPDATE OF price ON priced
BEGIN
  UPDATE items SET cents = round(new.price * 100) WHERE id = old.id;
END;

UPDATE priced SET price = 3.99 WHERE id = 1;

SELECT id, cents FROM items;
-- id | cents
-- 1  | 399
