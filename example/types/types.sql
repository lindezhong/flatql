-- Declared types are kept: a value is converted when that loses nothing, refused when
-- it would (as SQLite's STRICT tables, for every table).

CREATE TABLE prices (item TEXT, qty INTEGER, price REAL, amount DECIMAL(10, 2), paid BOOLEAN, note ANY);

INSERT INTO prices VALUES ('pen', '3', 2, '1.50', 'true', 'any value');
INSERT INTO prices VALUES ('ink', 1.0, '0.5', 7, 0, 42);

SELECT item, qty, typeof(qty), price, typeof(price), amount, typeof(amount), paid, typeof(note) FROM prices;
-- item | qty | typeof(qty) | price | typeof(price) | amount | typeof(amount) | paid  | typeof(note)
-- pen  | 3   | integer     | 2.0   | real          | 1.50   | decimal        | true  | text
-- ink  | 1   | integer     | 0.5   | real          | 7.00   | decimal        | false | integer

INSERT INTO prices (item, qty) VALUES ('cap', 'three');
-- error: cannot store TEXT value in INTEGER column prices.qty

INSERT INTO prices (item, qty) VALUES ('cap', 1.5);
-- error: cannot store DECIMAL value in INTEGER column prices.qty

INSERT INTO prices (item, paid) VALUES ('cap', 2);
-- error: cannot store INTEGER value in BOOLEAN column prices.paid

-- Booleans act as 1 and 0 in arithmetic and comparisons, and stay booleans otherwise.

SELECT TRUE + 1, TRUE = 1, typeof(TRUE), sum(paid), max(paid) FROM prices;
-- TRUE + 1 | TRUE = 1 | typeof(TRUE) | sum(paid) | max(paid)
-- 2        | 1        | boolean      | 1         | true

-- Integers go up to 2^53 - 1; results beyond are exact decimals, and so are numbers with a
-- point. Those with an exponent are REALs.

SELECT 9007199254740991 + 2, 0.1 + 0.2, 7 / 2, 7 / 2.0, 7 / 2e0, 1e300 % 7;
-- 9007199254740991 + 2 | 0.1 + 0.2 | 7 / 2 | 7 / 2.0            | 7 / 2e0 | 1e300 % 7
-- 9007199254740993     | 0.3       | 3     | 3.5000000000000000 | 3.5     | 1.0

-- DECIMAL is exact: rounded to its digits when written, added without error.

INSERT INTO prices (item, amount) VALUES ('cap', 0.125), ('mug', 0.07);

SELECT sum(amount), sum(amount) = 0.2 FROM prices WHERE item IN ('cap', 'mug');
-- sum(amount) | sum(amount) = 0.2
-- 0.20        | 1

SELECT amount * 3, amount / 3, amount * 1e0 FROM prices WHERE item = 'mug';
-- amount * 3 | amount / 3             | amount * 1e0
-- 0.21       | 0.02333333333333333333 | 0.07

INSERT INTO prices (item, amount) VALUES ('car', 123456789);
-- error: numeric field overflow

-- DECFLOAT has 16 or 34 decimal digits and an exponent.

SELECT CAST(1 AS DECFLOAT(16)) / 3, CAST('6.02214076e23' AS DECFLOAT) * 2, CAST('1.10' AS DECFLOAT) + 2;
-- CAST(1 AS DECFLOAT(16)) / 3 | CAST('6.02214076e23' AS DECFLOAT) * 2 | CAST('1.10' AS DECFLOAT) + 2
-- 0.3333333333333333          | 1.204428152E+24                       | 3.10

-- Comparisons convert as SQLite's do: a number column against text that is a number.

SELECT item FROM prices WHERE qty = '3';
-- item
-- pen

-- A double-quoted name that is not a column is a string (as SQLite by default).

SELECT "item", "no such column" FROM prices WHERE item = 'pen';
-- item | "no such column"
-- pen  | no such column

-- Lengths and ranges are checked too. CHAR(n) is padded with spaces, which comparisons ignore;
-- a CAST cuts a text.

CREATE TABLE codes (code CHAR(4), label VARCHAR(5), size SMALLINT);

INSERT INTO codes VALUES ('ab', 'small', 10);

INSERT INTO codes VALUES ('cd', 'medium', 20);
-- error: value too long for type character varying(5)

INSERT INTO codes VALUES ('cd', 'big', 40000);
-- error: smallint out of range

SELECT code || '|', length(code), code = 'ab', CAST('medium' AS VARCHAR(3)) FROM codes;
-- code || '|' | length(code) | code = 'ab' | CAST('medium' AS VARCHAR(3))
-- ab  |       | 4            | 1           | med
