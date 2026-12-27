-- The type XML, XMLPARSE, XMLSERIALIZE, IS DOCUMENT; XMLELEMENT, XMLFOREST, XMLAGG and the like
-- (doc/sql.md#xml).
CREATE TEMP TABLE letters (id INTEGER PRIMARY KEY, body XML);
INSERT INTO letters VALUES (1, XMLPARSE(DOCUMENT '<letter><to>Ann</to></letter>')),
  (2, 'just &lt;text&gt;'), (3, NULL);

SELECT id, body, body IS DOCUMENT FROM letters;
-- id | body                          | body IS DOCUMENT
-- 1  | <letter><to>Ann</to></letter> | 1
-- 2  | just &lt;text&gt;             | 0
-- 3  | NULL                          | NULL

-- INDENT writes each element on a line of its own; the line ends are shown as |.
SELECT REPLACE(XMLSERIALIZE(DOCUMENT body AS VARCHAR(80) INDENT), CHAR(10), '|') AS indented
  FROM letters WHERE id = 1;
-- indented
-- <letter>|  <to>Ann</to>|</letter>

SELECT XMLSERIALIZE(DOCUMENT body AS VARCHAR(80) INCLUDING XMLDECLARATION)
  FROM letters WHERE body IS DOCUMENT;
-- XMLSERIALIZE(DOCUMENT body AS VARCHAR(80) INCLUDING XMLDECLARATION)
-- <?xml version="1.0"?><letter><to>Ann</to></letter>

-- Not well-formed
UPDATE letters SET body = '<letter>' WHERE id = 1;
-- error: invalid XML content: the element "letter" has no end at line 1

-- Spaces between elements taken away
SELECT XMLPARSE(DOCUMENT '<a> <b> x </b> </a>' STRIP WHITESPACE);
-- XMLPARSE(DOCUMENT '<a> <b> x </b> </a>' STRIP WHITESPACE)
-- <a><b> x </b></a>

-- Text is read as content, or as a document
SET XML OPTION DOCUMENT;
SELECT CAST('text' AS XML);
-- error: invalid XML document: text outside its element at line 1
SET XML OPTION CONTENT;
SELECT CAST('text' AS XML);
-- CAST('text' AS XML)
-- text

-- XML values are not compared, their texts are
SELECT id FROM letters WHERE body = body;
-- error: values of type xml cannot be compared
SELECT id FROM letters ORDER BY CAST(body AS VARCHAR(80)) NULLS LAST;
-- id
-- 1
-- 2
-- 3

-- XML of rows: an element for each team, with one for each of its people in it
CREATE TEMP TABLE staff (id INTEGER PRIMARY KEY, name VARCHAR(9), team VARCHAR(9), born DATE);
INSERT INTO staff VALUES (1, 'Ann', 'red', '1990-05-01'), (2, 'Bob & Co', 'blue', NULL),
  (3, 'Cid', 'red', '1985-12-24');

SELECT XMLELEMENT(NAME "team", XMLATTRIBUTES(team AS "name"),
  XMLAGG(XMLELEMENT(NAME "p", name) ORDER BY name DESC)) AS x
FROM staff GROUP BY team ORDER BY team;
-- x
-- <team name="blue"><p>Bob &amp; Co</p></team>
-- <team name="red"><p>Cid</p><p>Ann</p></team>

-- A value that is NULL has no element
SELECT XMLFOREST(name, born AS "birthday") AS x FROM staff WHERE id < 3;
-- x
-- <name>Ann</name><birthday>1990-05-01</birthday>
-- <name>Bob &amp; Co</name>

SELECT XMLCONCAT(XMLCOMMENT('made'), XMLPI(NAME "style", 'a.css'), XMLTEXT('1 < 2')) AS x;
-- x
-- <!--made--><?style a.css?>1 &lt; 2

SELECT XMLELEMENT(NAME "p:a", XMLNAMESPACES('http://x.y' AS "p"), XMLELEMENT(NAME "p:b", 1)) AS x;
-- x
-- <p:a xmlns:p="http://x.y"><p:b>1</p:b></p:a>

-- For a whole statement: namespaces, and binary strings in hexadecimal
WITH XMLNAMESPACES('http://x.y' AS "p"), XMLBINARY HEX
SELECT XMLFOREST(1 AS "p:a", x'0aff' AS "p:b") AS x;
-- x
-- <p:a xmlns:p="http://x.y">1</p:a><p:b xmlns:p="http://x.y">0AFF</p:b>
