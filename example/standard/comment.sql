-- COMMENT ON: a note kept with a table, a column, an index...; read back with
-- obj_description and col_description, or from flatql.comments.

CREATE TABLE courses (name TEXT PRIMARY KEY, km REAL);
COMMENT ON TABLE courses IS 'the routes of the club runs';
COMMENT ON COLUMN courses.km IS 'measured on the map, not by GPS';

SELECT obj_description('courses') AS about, col_description('courses', 'km') AS km;
-- about                       | km
-- the routes of the club runs | measured on the map, not by GPS

SELECT tbl_name, objtype, objname, description FROM flatql.comments;
-- tbl_name | objtype | objname | description
-- courses  | table   | NULL    | the routes of the club runs
-- courses  | column  | km      | measured on the map, not by GPS

-- A new comment replaces the old one; NULL drops it. Renamed and dropped with the object.
COMMENT ON TABLE courses IS NULL;
ALTER TABLE courses RENAME COLUMN km TO distance;
SELECT col_description('courses', 'distance') AS distance;
-- distance
-- measured on the map, not by GPS

DROP TABLE courses;
SELECT count(*) AS comments FROM flatql.comments;
-- comments
-- 0
