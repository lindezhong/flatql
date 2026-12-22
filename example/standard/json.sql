-- SQL/JSON's constructors: JSON made of rows and values, and IS JSON to check a text.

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
