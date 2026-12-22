-- The SQL standard's INFORMATION_SCHEMA: the same definitions as the flatql database's, in
-- views every SQL product has under these names. A schema is a database.

CREATE TABLE tasks (
  id INTEGER PRIMARY KEY,
  title VARCHAR(80) NOT NULL,
  price DECIMAL(8, 2) DEFAULT 0,
  due TIMESTAMP(0)
);
CREATE VIEW cheap AS SELECT id, title FROM tasks WHERE price < 10 WITH CHECK OPTION;

-- people.csv, which nobody declared, is a table too.
SELECT table_schema, table_name, table_type, is_insertable_into
FROM information_schema.tables WHERE table_schema = CURRENT_SCHEMA;
-- table_schema | table_name | table_type | is_insertable_into
-- main         | cheap      | VIEW       | YES
-- main         | people     | BASE TABLE | YES
-- main         | tasks      | BASE TABLE | YES

SELECT column_name, data_type, character_maximum_length AS length,
       numeric_precision AS "precision", numeric_scale AS scale, is_nullable, column_default
FROM information_schema.columns WHERE table_name = 'tasks' ORDER BY ordinal_position;
-- column_name | data_type                   | length | precision | scale | is_nullable | column_default
-- id          | integer                     | NULL   | 32        | 0     | NO          | NULL
-- title       | character varying           | 80     | NULL      | NULL  | NO          | NULL
-- price       | numeric                     | NULL   | 8         | 2     | YES         | 0
-- due         | timestamp without time zone | NULL   | NULL      | NULL  | YES         | NULL

SELECT table_name, view_definition, check_option, is_updatable
FROM information_schema.views WHERE table_schema = 'main';
-- table_name | view_definition                              | check_option | is_updatable
-- cheap      | SELECT id, title FROM tasks WHERE price < 10 | CASCADED     | YES
