-- Character sets: which characters a text may have. A character set of one's own with a
-- collation, and a transliteration, a function called by TRANSLATE ... USING.

CREATE TABLE parcels (
  code varchar(8) CHARACTER SET graphic_irv,
  town varchar(20) CHARACTER SET latin1
);
INSERT INTO parcels VALUES ('A-1', 'Málaga'), ('B-2', 'Zürich');
INSERT INTO parcels VALUES ('Ü-3', 'Ulm');
-- error: character U+00DC is not in the character set GRAPHIC_IRV

-- Octets are those of the character set: one for each character of LATIN1.
SELECT town, char_length(town) AS characters, octet_length(town) AS latin1,
  octet_length(CONVERT(town USING utf8)) AS utf8
FROM parcels ORDER BY code;
-- town   | characters | latin1 | utf8
-- Málaga | 6          | 6      | 7
-- Zürich | 6          | 6      | 7

-- A label is a text of LATIN1 that is compared without regard to case.
CREATE CHARACTER SET label AS GET latin1 COLLATE nocase;
CREATE TABLE shelves (name varchar(10) CHARACTER SET label);
INSERT INTO shelves VALUES ('North'), ('South');
SELECT name FROM shelves WHERE name = 'north';
-- name
-- North

-- From LATIN1 to the characters of ASCII.
CREATE FUNCTION plain (s varchar(99)) RETURNS varchar(99) CHARACTER SET graphic_irv
  DETERMINISTIC
  RETURN replace(replace(s, 'á', 'a'), 'ü', 'ue');
CREATE TRANSLATION to_plain FOR latin1 TO graphic_irv FROM FUNCTION plain;
SELECT TRANSLATE(town USING to_plain) AS address FROM parcels ORDER BY code;
-- address
-- Malaga
-- Zuerich
SELECT TRANSLATE(_latin1'Orléans' USING to_plain);
-- error: character U+00E9 is not in the character set GRAPHIC_IRV
