-- Domains: a type of its own over a base type, with a DEFAULT and constraints every value
-- written to a column of it passes (PostgreSQL's CREATE DOMAIN).

CREATE DOMAIN posint AS integer CHECK (VALUE > 0);
CREATE DOMAIN grade AS text COLLATE nocase DEFAULT 'pass' NOT NULL
  CONSTRAINT known CHECK (VALUE IN ('pass', 'merit', 'fail'));
CREATE TABLE results (student TEXT, score posint, mark grade);
INSERT INTO results (student, score) VALUES ('Ana', 71);
INSERT INTO results VALUES ('Ben', 64, 'MERIT');
INSERT INTO results VALUES ('Cy', 0, 'pass');
-- error: value for domain posint violates check constraint "posint_check"
INSERT INTO results VALUES ('Cy', 58, 'great');
-- error: value for domain grade violates check constraint "known"
SELECT student, score, mark FROM results WHERE mark = 'merit';
-- student | score | mark
-- Ben     | 64    | MERIT

-- A domain over a domain adds to its base's constraints.
CREATE DOMAIN percent AS posint CHECK (VALUE <= 100);
SELECT CAST(101 AS percent);
-- error: value for domain percent violates check constraint "percent_check"

-- A new constraint checks the rows there first, unless NOT VALID.
ALTER DOMAIN posint ADD CONSTRAINT passing CHECK (VALUE >= 65);
-- error: column "score" of table "results" contains values that violate the new constraint
ALTER DOMAIN posint ADD CONSTRAINT passing CHECK (VALUE >= 65) NOT VALID;
INSERT INTO results VALUES ('Di', 60, 'fail');
-- error: value for domain posint violates check constraint "passing"
SELECT name, type, sql, validated FROM flatql.domain_constraints;
-- name           | type | sql                                | validated
-- posint_check   | c    | VALUE > 0                          | true
-- grade_not_null | n    | NULL                               | true
-- known          | c    | VALUE IN ('pass', 'merit', 'fail') | true
-- percent_check  | c    | VALUE <= 100                       | true
-- passing        | c    | VALUE >= 65                        | false

-- Dropped with the columns that use it only with CASCADE.
DROP DOMAIN grade;
-- error: cannot drop type grade because other objects depend on it
DROP DOMAIN grade CASCADE;
SELECT name FROM pragma_table_info('results');
-- name
-- student
-- score

-- A CHECK may look in another table, which then keeps what the domain's columns hold.
CREATE TABLE currencies (code TEXT PRIMARY KEY);
INSERT INTO currencies VALUES ('EUR'), ('NOK');
CREATE DOMAIN currency AS text CHECK (VALUE IN (SELECT code FROM currencies));
CREATE TABLE prices (amount INTEGER, unit currency);
INSERT INTO prices VALUES (10, 'EUR');
INSERT INTO prices VALUES (10, 'XYZ');
-- error: value for domain currency violates check constraint "currency_check"
DELETE FROM currencies WHERE code = 'EUR';
-- error: value for domain currency violates check constraint "currency_check"
