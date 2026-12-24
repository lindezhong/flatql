-- Periods of tables (the standard's T181, not PostgreSQL's nor SQLite's): when each row holds.
CREATE TABLE rent (
  flat TEXT, price INTEGER, s DATE NOT NULL, e DATE NOT NULL,
  PERIOD FOR valid (s, e),
  PRIMARY KEY (flat, valid WITHOUT OVERLAPS)
);
INSERT INTO rent VALUES
  ('1A', 900, '2024-01-01', '2024-07-01'),
  ('1A', 950, '2024-07-01', '2025-01-01'),
  ('1B', 700, '2024-01-01', '2025-01-01');
INSERT INTO rent VALUES ('1A', 990, '2024-12-01', '2025-06-01');
-- error: UNIQUE constraint failed: rent.flat, rent.valid
SELECT flat, price FROM rent WHERE valid CONTAINS DATE '2024-08-15' ORDER BY flat;
-- flat | price
-- 1A   | 950
-- 1B   | 700

-- A contract is for days that have a price, of one row or several.
CREATE TABLE contract (
  tenant TEXT, flat TEXT, s DATE NOT NULL, e DATE NOT NULL,
  PERIOD FOR lasts (s, e),
  FOREIGN KEY (flat, PERIOD lasts) REFERENCES rent (flat, PERIOD valid)
);
INSERT INTO contract VALUES ('Ann', '1A', '2024-03-01', '2024-10-01');
INSERT INTO contract VALUES ('Bo', '1B', '2024-11-01', '2025-02-01');
-- error: FOREIGN KEY constraint failed
SELECT tenant, price, r.s, r.e
  FROM contract c JOIN rent r ON r.flat = c.flat AND c.lasts OVERLAPS r.valid
  ORDER BY r.s;
-- tenant | price | s          | e
-- Ann    | 900   | 2024-01-01 | 2024-07-01
-- Ann    | 950   | 2024-07-01 | 2025-01-01
DELETE FROM rent WHERE price = 950;
-- error: FOREIGN KEY constraint failed

-- Another price for a part of the time: the row is cut, the rest of it stays.
UPDATE rent FOR PORTION OF valid FROM DATE '2024-12-01' TO DATE '2025-01-01'
  SET price = 800 WHERE flat = '1A';
DELETE FROM rent FOR PORTION OF valid FROM DATE '2024-03-01' TO DATE '2024-05-01'
  WHERE flat = '1B';
SELECT * FROM rent ORDER BY flat, s;
-- flat | price | s          | e
-- 1A   | 900   | 2024-01-01 | 2024-07-01
-- 1A   | 950   | 2024-07-01 | 2024-12-01
-- 1A   | 800   | 2024-12-01 | 2025-01-01
-- 1B   | 700   | 2024-01-01 | 2024-03-01
-- 1B   | 700   | 2024-05-01 | 2025-01-01
