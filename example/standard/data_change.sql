-- FINAL, NEW and OLD TABLE (a change): the rows a statement changed, read by a query.

CREATE TABLE stock (item TEXT PRIMARY KEY, qty INTEGER);
CREATE TABLE sold_out (item TEXT, day DATE);
SELECT count(*), sum(qty)
  FROM FINAL TABLE (INSERT INTO stock VALUES ('pen', 3), ('ink', 1), ('cap', 9)) AS n;
-- count(*) | sum(qty)
-- 3        | 13

SELECT item, qty FROM NEW TABLE (UPDATE stock SET qty = qty - 1 WHERE item <> 'cap') AS n;
-- item | qty
-- pen  | 2
-- ink  | 0

-- What is gone is written down in the same statement.
INSERT INTO sold_out
  SELECT item, DATE '2026-03-01' FROM OLD TABLE (DELETE FROM stock WHERE qty = 0) AS o;
SELECT * FROM sold_out;
-- item | day
-- ink  | 2026-03-01

-- By WITH the rows join other tables, as the change left them.
WITH was AS (SELECT * FROM OLD TABLE (UPDATE stock SET qty = qty + 10) AS o)
SELECT s.item, was.qty AS was, s.qty AS now_is
  FROM was JOIN stock s USING (item) ORDER BY s.item;
-- item | was | now_is
-- cap  | 9   | 19
-- pen  | 2   | 12

SELECT * FROM NEW TABLE (DELETE FROM stock) AS n;
-- error: NEW TABLE of DELETE has no rows
