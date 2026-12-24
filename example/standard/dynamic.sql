-- Dynamic SQL: statements in a text, prepared under a name and run with other values each time.

CREATE TABLE stock (item TEXT, price DECIMAL(6, 2), since DATE);
PREPARE enter FROM 'INSERT INTO stock VALUES (?, ?, ?)';
EXECUTE enter USING 'tea', 4, DATE '2026-01-05';
EXECUTE enter USING 'milk', '1.20', '2026-02-10';

-- A value is converted to the type its ? has from its place: a number, a date, an interval.
PREPARE dearer FROM 'SELECT item, price FROM stock WHERE price > ? ORDER BY item';
EXECUTE dearer USING 1;
-- item | price
-- milk | 1.20
-- tea  | 4.00
EXECUTE dearer USING '1.20';
-- item | price
-- tea  | 4.00
PREPARE later FROM 'SELECT item, since + ? AS review FROM stock ORDER BY item';
EXECUTE later USING INTERVAL '1' MONTH;
-- item | review
-- milk | 2026-03-10 00:00:00
-- tea  | 2026-02-05 00:00:00

-- A text run once, made of parts.
EXECUTE IMMEDIATE 'UPDATE stock SET price = price ' || '+ 1';
EXECUTE dearer USING 2;
-- item | price
-- milk | 2.20
-- tea  | 5.00

-- A cursor of a prepared query: its values come with OPEN, its attributes may be a text too.
PREPARE q ATTRIBUTES 'SCROLL' FROM 'SELECT item, price FROM stock WHERE price > ? ORDER BY price';
DECLARE c CURSOR FOR q;
BEGIN;
OPEN c USING 1;
FETCH LAST FROM c;
-- item | price
-- tea  | 5.00
FETCH PRIOR FROM c;
-- item | price
-- milk | 2.20
EXECUTE IMMEDIATE 'UPDATE SET price = 2 WHERE CURRENT OF c';
CLOSE c;
COMMIT;
EXECUTE dearer USING 1;
-- item | price
-- milk | 2.00
-- tea  | 5.00

-- What a query gives is asked of a descriptor area: the columns' names, types (12: VARCHAR or 40:
-- TEXT, 3: DECIMAL, 9: a date or time) and lengths.
PREPARE all_of FROM 'SELECT * FROM stock';
ALLOCATE DESCRIPTOR d WITH MAX 10;
DESCRIBE all_of USING DESCRIPTOR d;
GET DESCRIPTOR d columns = COUNT;
-- columns
-- 3
GET DESCRIPTOR d VALUE 2 name = NAME, type = TYPE, digits = PRECISION, scale = SCALE;
-- name  | type | digits | scale
-- price | 3    | 6      | 2
DEALLOCATE DESCRIPTOR d;

-- In a procedure: the table's name comes with the CALL, EXECUTE ... INTO takes the row.
CREATE PROCEDURE rows_of (tab varchar(30), OUT n integer)
  BEGIN ATOMIC
    PREPARE p FROM 'SELECT count(*) FROM ' || tab;
    EXECUTE p INTO n;
  END;
CALL rows_of('stock', NULL);
-- n
-- 2

-- PostgreSQL's forms.
PREPARE one (text) AS SELECT price FROM stock WHERE item = $1;
EXECUTE one ('tea');
-- price
-- 5.00
DEALLOCATE one;
DEALLOCATE PREPARE dearer;
