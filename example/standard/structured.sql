-- Structured types: a type of its own whose values have attributes. NEW makes a value of their
-- defaults; an attribute's name reads it, or with a value gives another one.

CREATE TYPE addr AS (street varchar(20), zip integer DEFAULT 1000) NOT FINAL;
CREATE TABLE people (name text, home addr, others addr ARRAY);
INSERT INTO people VALUES
  ('Ann', NEW addr().street('Main').zip(1234), ARRAY[NEW addr().zip(9)]),
  ('Bob', addr(), NULL);

SELECT name, home.zip() AS zip, home.street() AS street, others[1].zip() AS other FROM people;
-- name | zip  | street | other
-- Ann  | 1234 | Main   | 9
-- Bob  | 1000 | NULL   | NULL
SELECT home FROM people WHERE name = 'Ann';
-- home
-- {"street":"Main","zip":1234}

-- One attribute set: the same as home = home.street('Side').
UPDATE people SET home.street = 'Side' WHERE name = 'Bob';
SELECT name FROM people WHERE home = NEW addr().street('Side');
-- name
-- Bob
SELECT name FROM people ORDER BY home DESC;
-- name
-- Bob
-- Ann

-- A row or JSON made one.
SELECT CAST(ROW('Low', 7) AS addr) AS a, CAST('{"zip":3}' AS addr) AS b;
-- a                        | b
-- {"street":"Low","zip":7} | {"street":null,"zip":3}

-- It is mixed up with no other type.
SELECT home = 5 FROM people;
-- error: operator does not exist: addr = integer
SELECT CAST(NULL AS addr).zip(1);
-- error: null value substituted for mutator subject parameter

-- A function of it.
CREATE FUNCTION label (a addr) RETURNS text RETURN a.zip() || ' ' || coalesce(a.street(), '-');
SELECT label(home) AS label FROM people;
-- label
-- 1234 Main
-- 1000 Side
DROP TYPE addr;
-- error: cannot drop type addr because other objects depend on it
DROP TYPE addr CASCADE;
SELECT * FROM people;
-- name
-- Ann
-- Bob

-- Subtypes: a value of one goes where its supertype is declared, and stays what it is.
CREATE TYPE person AS (name varchar(20)) NOT FINAL;
CREATE TYPE student UNDER person AS (school text) FINAL;
CREATE TABLE members (id integer PRIMARY KEY, who person);
INSERT INTO members VALUES
  (1, NEW person().name('Ann')), (2, NEW student().name('Bob').school('MIT'));
SELECT id, who FROM members;
-- id | who
-- 1  | {"name":"Ann"}
-- 2  | {"name":"Bob","school":"MIT"}
SELECT who.name() AS name, TREAT(who AS student).school() AS school FROM members
  WHERE who IS OF (student);
-- name | school
-- Bob  | MIT
SELECT who.school() FROM members;
-- error: function person.school() does not exist
SELECT TREAT(who AS student) FROM members;
-- error: invalid target type specification: a value of type person is not of type student
SELECT who.SPECIFICTYPE AS type FROM members;
-- type
-- "flatql"."main"."person"
-- "flatql"."main"."student"
DROP TYPE student;
-- error: cannot drop type student because column who of table members has values of it

-- Methods: CREATE TYPE specifies them, CREATE METHOD gives them their bodies. A subtype may have
-- its own (OVERRIDING), and the value's own type decides which one runs.
CREATE TYPE shape AS (name varchar(10)) NOT FINAL
  METHOD area () RETURNS decimal(8, 2);
CREATE TYPE square UNDER shape AS (side integer) NOT FINAL
  CONSTRUCTOR METHOD square (s integer) RETURNS square SELF AS RESULT,
  STATIC METHOD unit () RETURNS square,
  OVERRIDING METHOD area () RETURNS decimal(8, 2);
SELECT NEW square().area();
-- error: method square.area has no body: CREATE METHOD makes it
CREATE METHOD area () FOR shape RETURN 0;
CREATE METHOD area () FOR square RETURN SELF.side * SELF.side;
CREATE CONSTRUCTOR METHOD square (s integer) FOR square RETURN SELF.side(s).name('square');
CREATE STATIC METHOD unit () FOR square RETURN NEW square(1);
CREATE TABLE shapes (id integer PRIMARY KEY, s shape);
INSERT INTO shapes VALUES (1, NEW square(3)), (2, square::unit());
SELECT id, shapes.s.name() AS name, shapes.s.area() AS area, (s AS shape).area() AS none FROM shapes;
-- id | name   | area | none
-- 1  | square | 9.00 | 0.00
-- 2  | square | 1.00 | 0.00
DROP METHOD area () FOR square;
SELECT max(shapes.s.area()) AS area FROM shapes;
-- area
-- 0.00
DROP TYPE square;
-- error: cannot drop type square because other objects depend on it

-- An ordering of its own: values are compared by what a function gives for each.
CREATE TYPE version AS (major integer, minor integer, note text) NOT FINAL;
CREATE FUNCTION version_number (v version) RETURNS integer DETERMINISTIC
  RETURN v.major * 1000 + v.minor;
CREATE ORDERING FOR version ORDER FULL BY MAP WITH FUNCTION version_number (version);
CREATE TABLE releases (id integer PRIMARY KEY, v version UNIQUE);
INSERT INTO releases VALUES (1, NEW version().major(2).minor(10)),
  (2, NEW version().major(2).minor(9).note('old'));
SELECT id FROM releases ORDER BY v;
-- id
-- 2
-- 1
SELECT id FROM releases WHERE v = NEW version().major(2).minor(9);
-- id
-- 2
INSERT INTO releases VALUES (3, NEW version().major(2).minor(9).note('again'));
-- error: UNIQUE constraint failed: releases.v
DROP FUNCTION version_number;
-- error: cannot drop function version_number because other objects depend on it

-- EQUALS ONLY: no order, and a NULL attribute makes = unknown.
CREATE TYPE point AS (x integer, y integer) FINAL;
CREATE ORDERING FOR point EQUALS ONLY BY STATE;
SELECT NEW point().x(1).y(2) = NEW point().x(1).y(2) AS a, NEW point().x(1) = NEW point().x(1) AS b;
-- a | b
-- 1 | NULL
SELECT NEW point().x(1) < NEW point().x(2);
-- error: operator does not exist: point < point

-- ALTER TYPE: attributes and methods; new names, which the table's file has too.
CREATE TYPE place AS (street text) NOT FINAL;
ALTER TYPE place ADD ATTRIBUTE zip integer DEFAULT 1000;
ALTER TYPE place ADD METHOD label () RETURNS text;
CREATE METHOD label () FOR place RETURN SELF.street || ' ' || SELF.zip;
CREATE TABLE shops (id integer, at place);
INSERT INTO shops VALUES (1, NEW place().street('Main'));
ALTER TYPE place RENAME TO site;
SELECT id, shops.at.label() AS label FROM shops;
-- id | label
-- 1  | Main 1000
ALTER TYPE site DROP ATTRIBUTE zip;
-- error: cannot alter type "site" because column "shops.at" uses it
DROP TABLE shops;
ALTER TYPE site DROP ATTRIBUTE zip;
-- error: cannot drop attribute zip of type site because method label() depends on it
DROP METHOD label () FOR site;
ALTER TYPE site DROP ATTRIBUTE zip;

-- A typed table: a column for each attribute.
CREATE TYPE book AS (title varchar(40), pages integer DEFAULT 100) NOT FINAL;
CREATE TABLE books OF book (title WITH OPTIONS PRIMARY KEY, CHECK (pages > 0));
INSERT INTO books (title) VALUES ('Faust');
SELECT * FROM books;
-- title | pages
-- Faust | 100
ALTER TABLE books ADD COLUMN isbn text;
-- error: cannot add column to typed table
ALTER TYPE book ADD ATTRIBUTE isbn text CASCADE;
SELECT title, isbn FROM ONLY (books);
-- title | isbn
-- Faust | NULL

-- References: a column refers to a row of a typed table, and is followed by ->.
CREATE TYPE human AS (name varchar(20), age integer) NOT FINAL;
CREATE TABLE humans OF human (REF IS oid SYSTEM GENERATED);
INSERT INTO humans (name, age) VALUES ('Ann', 30), ('Bob', 40);
CREATE TABLE cats (cat text, owner REF(human) SCOPE humans);
INSERT INTO cats SELECT 'Tom', oid FROM humans WHERE name = 'Ann';
SELECT cat, owner->name, owner->age + 1 AS next FROM cats;
-- cat | owner->name | next
-- Tom | Ann         | 31
SELECT DEREF(owner) AS owner FROM cats;
-- owner
-- {"name":"Ann","age":30}
DROP TABLE humans;
-- error: cannot drop table humans because other objects depend on it
DELETE FROM humans WHERE name = 'Ann';
SELECT owner IS NULL AS none, owner->name FROM cats;
-- none | owner->name
-- 0    | NULL
ALTER TABLE cats ALTER COLUMN owner DROP SCOPE;
SELECT owner->name FROM cats;
-- error: a reference of type REF(human) has no scope

-- Subtables: a row of coaches is a row of players too.
CREATE TYPE player AS (name varchar(20), since integer DEFAULT 2020) NOT FINAL;
CREATE TYPE coach UNDER player AS (sport text) NOT FINAL;
CREATE TABLE players OF player (REF IS oid SYSTEM GENERATED);
CREATE TABLE coaches OF coach UNDER players (sport WITH OPTIONS DEFAULT 'chess');
INSERT INTO players (name) VALUES ('Ann');
INSERT INTO coaches (name) VALUES ('Bob');
SELECT * FROM players;
-- oid | name | since
-- 1   | Ann  | 2020
-- 2   | Bob  | 2020
SELECT * FROM ONLY (players);
-- oid | name | since
-- 1   | Ann  | 2020
UPDATE players SET since = 2021;
SELECT * FROM coaches;
-- oid | name | since | sport
-- 2   | Bob  | 2021  | chess
ALTER TABLE players ADD UNIQUE (name);
INSERT INTO coaches (name) VALUES ('Ann');
-- error: UNIQUE constraint failed: players.name
SELECT table_name, supertable_name FROM INFORMATION_SCHEMA.DIRECT_SUPERTABLES;
-- table_name | supertable_name
-- coaches    | players
DROP TABLE players;
-- error: cannot drop table players because other objects depend on it
DROP TABLE players CASCADE;

-- A view of a type: references to the rows of any table.
CREATE TYPE item AS (label varchar(20), cost integer) NOT FINAL REF USING integer;
CREATE TABLE stock (id integer PRIMARY KEY, label varchar(20), cost integer);
INSERT INTO stock VALUES (1, 'nail', 2), (2, 'glue', 5);
CREATE VIEW items OF item (REF IS oid USER GENERATED)
  AS SELECT CAST(id AS REF(item)), label, cost FROM stock;
CREATE TABLE wishes (who text, what REF(item) SCOPE items);
INSERT INTO wishes SELECT 'Ann', oid FROM items WHERE label = 'glue';
SELECT who, what->label AS label, what->cost AS cost FROM wishes;
-- who | label | cost
-- Ann | glue  | 5
UPDATE items SET cost = 6 WHERE oid->label = 'glue';
SELECT cost FROM stock WHERE id = 2;
-- cost
-- 6
DROP VIEW items;
-- error: cannot drop view items because other objects depend on it

-- A transform: what a value of a type is outside SQL.
CREATE TYPE temp_c AS decimal(4, 1);
CREATE FUNCTION temp_text (t temp_c) RETURNS varchar(10)
  DETERMINISTIC RETURN CAST(decimal(t) AS varchar(8)) || ' C';
CREATE TRANSFORM FOR temp_c nice (FROM SQL WITH FUNCTION temp_text (temp_c));
CREATE TABLE days (day integer, high temp_c);
INSERT INTO days VALUES (1, temp_c(21.5));
SET DEFAULT TRANSFORM GROUP 'nice';
SELECT high FROM days;
-- high
-- 21.5 C
SET DEFAULT TRANSFORM GROUP 'flatql';
SELECT high FROM days;
-- high
-- 21.5
ALTER TRANSFORM FOR temp_c nice (DROP (FROM SQL));
DROP TRANSFORM ALL FOR temp_c;

-- What the standard's views show of types, their methods and tables.
SELECT attribute_name, ordinal_position AS place, data_type
  FROM INFORMATION_SCHEMA.ATTRIBUTES WHERE udt_name = 'item' ORDER BY 2;
-- attribute_name | place | data_type
-- label          | 1     | character varying
-- cost           | 2     | integer
SELECT udt_name, method_name, is_static, data_type
  FROM INFORMATION_SCHEMA.METHOD_SPECIFICATIONS ORDER BY 1, 2;
-- udt_name | method_name | is_static | data_type
-- shape    | area        | NO        | numeric
-- site     | label       | NO        | text
-- square   | area        | NO        | numeric
-- square   | square      | NO        | USER-DEFINED
-- square   | unit        | YES       | USER-DEFINED
SELECT udt_name, supertype_name FROM INFORMATION_SCHEMA.DIRECT_SUPERTYPES ORDER BY 1;
-- udt_name | supertype_name
-- coach    | player
-- square   | shape
-- student  | person
SELECT object_name, udt_name FROM INFORMATION_SCHEMA.REFERENCED_TYPES
  WHERE object_type = 'TABLE' ORDER BY 1, 2;
-- object_name | udt_name
-- cats        | human
-- humans      | human
-- items       | item
-- wishes      | item
