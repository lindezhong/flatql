-- The type XML, XMLPARSE, XMLSERIALIZE, IS DOCUMENT (doc/sql.md#xml).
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
