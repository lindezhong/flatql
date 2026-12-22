-- SQL/JSON: JSON made of rows and values, IS JSON to check a text, paths to query JSON.

-- An object for each course, with its runners from the fastest.
SELECT course, JSON_OBJECT('runners' : JSON_ARRAYAGG(runner ORDER BY seconds)) AS result
FROM runs GROUP BY course ORDER BY course;
-- course | result
-- hill   | {"runners":["eli","dev","fay"]}
-- park   | {"runners":["ben","cho","ana","gus"]}

-- The best time of each runner on one course, as one object.
SELECT JSON_OBJECTAGG(runner VALUE seconds) AS park FROM runs WHERE course = 'park';
-- park
-- {"ana":1510,"ben":1490,"cho":1490,"gus":1600}

-- NULL is null in an object and left out of an array, unless a clause says otherwise.
SELECT JSON_OBJECT('a' VALUE NULL) AS object,
  JSON_OBJECT('a' VALUE NULL ABSENT ON NULL) AS absent,
  JSON_ARRAY(1, NULL) AS list, JSON_ARRAY(1, NULL NULL ON NULL) AS with_null;
-- object     | absent | list | with_null
-- {"a":null} | {}     | [1]  | [1,null]

-- Text goes in as a string; FORMAT JSON says that it is JSON.
SELECT JSON_ARRAY('[1]', '[1]' FORMAT JSON) AS list;
-- list
-- ["[1]",[1]]

SELECT x, x IS JSON AS json, x IS JSON OBJECT AS object,
  x IS JSON WITH UNIQUE KEYS AS unique_keys
FROM (VALUES ('{"a": 1}'), ('{"a": 1, "a": 2}'), ('[1, 2,]'), ('word')) AS t (x);
-- x                | json | object | unique_keys
-- {"a": 1}         | 1    | 1      | 1
-- {"a": 1, "a": 2} | 1    | 1      | 0
-- [1, 2,]          | 0    | 0      | 0
-- word             | 0    | 0      | 0

-- A value by its path, as text or as a type; what to give when it is not there.
SELECT JSON_VALUE(doc, '$.name') AS name,
  JSON_VALUE(doc, '$.size.w' RETURNING INTEGER DEFAULT 0 ON EMPTY) * 2 AS twice,
  JSON_QUERY(doc, '$.tags') AS tags
FROM (VALUES ('{"name": "box", "size": {"w": 4}, "tags": ["a", "b"]}'), ('{"name": "bag"}')) AS t (doc);
-- name | twice | tags
-- box  | 8     | ["a","b"]
-- bag  | 0     | NULL

-- A filter: @ is the item, $name a value of PASSING; several items need a wrapper.
SELECT JSON_QUERY('[{"n": "a", "p": 3}, {"n": "b", "p": 8}]', '$[*] ? (@.p > $min).n'
  PASSING 5 AS "min" WITH WRAPPER) AS names,
  JSON_EXISTS('[1, 2, 3]', '$[*] ? (@ == 2)') AS has_two,
  JSON_VALUE('[1, 2, 3]', '$.size()') AS size;
-- names | has_two | size
-- ["b"] | 1       | 3

-- Nothing found and an error are two things: strict makes a member that is not there an error.
SELECT JSON_VALUE('{}', 'lax $.a' DEFAULT 'empty' ON EMPTY DEFAULT 'error' ON ERROR) AS lax,
  JSON_VALUE('{}', 'strict $.a' DEFAULT 'empty' ON EMPTY DEFAULT 'error' ON ERROR) AS strict;
-- lax   | strict
-- empty | error

-- JSON_TABLE: rows of a document, a nested array's elements beside what is around them.
SELECT t.* FROM JSON_TABLE('[{"name": "ann", "tags": ["x", "y"]}, {"name": "bob"}]', '$[*]'
  COLUMNS (n FOR ORDINALITY, name TEXT, has_tags BOOLEAN EXISTS PATH '$.tags',
    NESTED PATH '$.tags[*]' COLUMNS (tag TEXT PATH '$'))) AS t;
-- n | name | has_tags | tag
-- 1 | ann  | true     | x
-- 1 | ann  | true     | y
-- 2 | bob  | false    | NULL

-- The simplified accessor: members, elements and item methods after a JSON column.
CREATE TABLE orders (id INTEGER, doc JSON);
INSERT INTO orders VALUES (1, '{"customer": {"name": "ann"}, "lines": [{"sku": "a", "qty": 2}]}');
SELECT o.doc.customer.name, o.doc.lines[0].sku, o.doc.lines[0].qty.integer() * 10 AS n
FROM orders AS o;
-- name  | sku | n
-- "ann" | "a" | 20
