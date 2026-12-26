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
