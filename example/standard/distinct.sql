-- Distinct types: a type of its own over a built-in one. Its values compare with its own
-- only, and nothing of the source type works on them until they are converted.

CREATE TYPE usd AS decimal(10, 2);
CREATE TYPE eur AS decimal(10, 2)
  CAST (SOURCE AS DISTINCT) WITH to_eur
  CAST (DISTINCT AS SOURCE) WITH amount;
CREATE TABLE prices (item TEXT, price usd, abroad eur);
INSERT INTO prices VALUES ('tea', 5, 4.5), ('pot', usd(20), to_eur(18));

SELECT item FROM prices WHERE price > usd(10);
-- item
-- pot
SELECT price + 1 FROM prices;
-- error: operator does not exist: usd + integer
SELECT item FROM prices WHERE price = 5;
-- error: operator does not exist: usd = integer
SELECT item FROM prices WHERE price > abroad;
-- error: operator does not exist: usd > eur
SELECT sum(price) FROM prices;
-- error: function sum(usd) does not exist

-- Back to the source type: a function of its name, or the one CREATE TYPE named.
SELECT item, decimal(price) + 1 AS more, amount(abroad) AS abroad FROM prices;
-- item | more  | abroad
-- tea  | 6.00  | 4.50
-- pot  | 21.00 | 18.00
SELECT max(price) AS dearest, sum(decimal(price)) AS total FROM prices;
-- dearest | total
-- 20.00   | 25.00

-- A function of the type takes no other.
CREATE FUNCTION with_tax (p usd) RETURNS usd RETURN usd(decimal(p) * 1.2);
SELECT item, with_tax(price) AS price FROM prices;
-- item | price
-- tea  | 6.00
-- pot  | 24.00
SELECT with_tax(abroad) FROM prices;
-- error: function with_tax(eur) does not exist

-- A cast of its own: a function converts where CAST is written.
SELECT CAST(price AS integer) FROM prices;
-- error: cannot cast type usd to integer
CREATE FUNCTION whole (x usd) RETURNS integer DETERMINISTIC RETURN floor(decimal(x) + 0.5);
CREATE CAST (usd AS integer) WITH FUNCTION whole (usd);
SELECT item, CAST(price AS integer) AS price FROM prices;
-- item | price
-- tea  | 5
-- pot  | 20
DROP CAST (usd AS integer);

-- AS ASSIGNMENT: where a value is stored too.
CREATE TABLE rounded (item text, price integer);
INSERT INTO rounded SELECT item, price FROM prices;
-- error: column "price" is of type integer but expression is of type usd
CREATE CAST (usd AS integer) WITH FUNCTION whole (usd) AS ASSIGNMENT;
INSERT INTO rounded SELECT item, price FROM prices;
SELECT * FROM rounded;
-- item | price
-- tea  | 5
-- pot  | 20
DROP TABLE rounded;
DROP CAST (usd AS integer);

SELECT user_defined_type_name, data_type, ordering_routine_name
  FROM INFORMATION_SCHEMA.USER_DEFINED_TYPES ORDER BY 1;
-- user_defined_type_name | data_type | ordering_routine_name
-- eur                    | numeric   | amount
-- usd                    | numeric   | decimal
DROP TYPE usd;
-- error: cannot drop type usd because other objects depend on it
DROP TYPE usd CASCADE;
SELECT * FROM prices;
-- item | abroad
-- tea  | 4.50
-- pot  | 18.00
