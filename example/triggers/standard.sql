-- The standard's triggers: a body of one statement, or BEGIN ATOMIC ... END. They fire in
-- the order they were made, AFTER ones once the statement has written all its rows.

CREATE TABLE stock (item TEXT PRIMARY KEY, qty INTEGER NOT NULL);

CREATE TABLE moves (n INTEGER PRIMARY KEY, note TEXT);

-- REFERENCING names the row as it was and as it is.
CREATE TRIGGER moved AFTER UPDATE OF qty ON stock
REFERENCING OLD ROW AS was NEW ROW AS now
FOR EACH ROW WHEN (now.qty <> was.qty)
INSERT INTO moves (note) VALUES (now.item || ': ' || was.qty || ' to ' || now.qty);

-- Made second, it fires second: after every row's move is noted.
CREATE TRIGGER low AFTER UPDATE OF qty ON stock
REFERENCING NEW AS now
FOR EACH ROW WHEN (now.qty < 5)
BEGIN ATOMIC
  INSERT INTO moves (note)
  SELECT now.item || ' is low, all items: ' || sum(qty) FROM stock;
END;

INSERT INTO stock VALUES ('pen', 10), ('ink', 7), ('pad', 20);

UPDATE stock SET qty = qty - 6;

SELECT note FROM moves ORDER BY n;
-- note
-- pen: 10 to 4
-- ink: 7 to 1
-- pad: 20 to 14
-- pen is low, all items: 19
-- ink is low, all items: 19

-- BEFORE fires before its row is written: RAISE refuses it.
CREATE TRIGGER enough BEFORE UPDATE ON stock
FOR EACH ROW WHEN (new.qty < 0)
SELECT RAISE(ABORT, 'not enough in stock');

UPDATE stock SET qty = qty - 5 WHERE item = 'pen';
-- error: not enough in stock

-- FOR EACH STATEMENT fires once, for all the rows together: the transition table NEW TABLE.
CREATE TABLE sales (day TEXT, amount INTEGER);

CREATE TABLE totals (day TEXT, amount INTEGER);

CREATE TRIGGER daily AFTER INSERT ON sales
REFERENCING NEW TABLE AS added
FOR EACH STATEMENT
INSERT INTO totals SELECT day, sum(amount) FROM added GROUP BY day;

INSERT INTO sales VALUES ('mon', 10), ('tue', 5), ('mon', 20);

SELECT day, amount FROM totals ORDER BY day;
-- day | amount
-- mon | 30
-- tue | 5
