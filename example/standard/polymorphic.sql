-- Polymorphic table functions (0.13.0, doc/sql.md#polymorphic-table-functions): functions of whole
-- tables, whose columns may depend on them, made in SQL. Run it with
--   flatql < example/standard/polymorphic.sql

CREATE TABLE emp (name TEXT, dept TEXT, pay INTEGER, bonus INTEGER);
INSERT INTO emp VALUES
  ('Ann', 'dev', 90, 5), ('Bob', 'dev', 70, NULL), ('Cid', 'dev', 80, 3), ('Dee', 'ops', 60, 1);

-- The first n rows of each partition. The table is passed through: the function has no columns of
-- its own, and gives a row by its mark, the last item of the area it is read into.
CREATE PROCEDURE top_n_rows (t_row TEXT, t_partition TEXT, t_order TEXT, t_cursor TEXT,
                             n INTEGER, result TEXT, INOUT status CHAR(5))
  BEGIN ATOMIC
    DECLARE got, k INTEGER DEFAULT 0;
    DECLARE mark INTEGER;
    GET DESCRIPTOR PTF t_row mark = COUNT;
    FETCH FROM PTF t_cursor INTO DESCRIPTOR PTF t_row;
    GET DIAGNOSTICS got = ROW_COUNT;
    WHILE got = 1 AND k < n DO
      COPY PTF t_row VALUE mark (DATA) TO PTF result VALUE 1;
      PIPE ROW PTF result;
      SET k = k + 1;
      FETCH FROM PTF t_cursor INTO DESCRIPTOR PTF t_row;
      GET DIAGNOSTICS got = ROW_COUNT;
    END WHILE;
  END;
CREATE FUNCTION top_n (t TABLE PASS THROUGH WITH SET SEMANTICS PRUNE ON EMPTY, n INTEGER DEFAULT 1)
  RETURNS ONLY PASS THROUGH
  FULFILL WITH PROCEDURE top_n_rows;

SELECT e.dept, e.name, e.pay
FROM TABLE (top_n(TABLE (emp) AS e PARTITION BY dept ORDER BY pay DESC, 2))
ORDER BY e.dept, e.pay DESC;
-- dept | name | pay
-- dev  | Ann  | 90
-- dev  | Cid  | 80
-- ops  | Dee  | 60

-- Columns turned into rows: DESCRIBE says that the function has a column for the names, called as
-- the caller likes, and one for the values.
CREATE PROCEDURE unpivot_columns (t_row TEXT, t_partition TEXT, t_order TEXT, columns TEXT,
                                  label TEXT, result TEXT, INOUT status CHAR(5))
  BEGIN ATOMIC
    SET DESCRIPTOR PTF result VALUE 1 TYPE = 12, LENGTH = 100, NAME = label;
    COPY PTF columns VALUE 1 (TYPE) TO PTF result VALUE 2;
    SET DESCRIPTOR PTF result VALUE 2 NAME = 'value';
    SET DESCRIPTOR PTF result COUNT = 2;
  END;
CREATE PROCEDURE unpivot_rows (t_row TEXT, t_partition TEXT, t_order TEXT, t_cursor TEXT,
                               columns TEXT, label TEXT, result TEXT, INOUT status CHAR(5))
  BEGIN ATOMIC
    DECLARE got, i, k, items, wanted INTEGER;
    DECLARE item, one TEXT;
    GET DESCRIPTOR PTF t_row items = COUNT;
    GET DESCRIPTOR PTF columns wanted = COUNT;
    FETCH FROM PTF t_cursor INTO DESCRIPTOR PTF t_row;
    GET DIAGNOSTICS got = ROW_COUNT;
    WHILE got = 1 DO
      COPY PTF t_row VALUE items (DATA) TO PTF result VALUE 3;   -- the row's mark
      SET k = 1;
      WHILE k <= wanted DO
        GET DESCRIPTOR PTF columns VALUE k one = NAME;
        SET i = 1;
        WHILE i < items DO
          GET DESCRIPTOR PTF t_row VALUE i item = NAME;
          IF item = one THEN
            SET DESCRIPTOR PTF result VALUE 1 DATA = item;
            COPY PTF t_row VALUE i (DATA) TO PTF result VALUE 2;
            PIPE ROW PTF result;
          END IF;
          SET i = i + 1;
        END WHILE;
        SET k = k + 1;
      END WHILE;
      FETCH FROM PTF t_cursor INTO DESCRIPTOR PTF t_row;
      GET DIAGNOSTICS got = ROW_COUNT;
    END WHILE;
  END;
CREATE FUNCTION unpivot (t TABLE PASS THROUGH WITH ROW SEMANTICS, columns DESCRIPTOR,
                         label TEXT DEFAULT 'name')
  RETURNS TABLE
  DESCRIBE WITH PROCEDURE unpivot_columns
  FULFILL WITH PROCEDURE unpivot_rows;

SELECT e.name, u.what, u.value
FROM TABLE (unpivot(t => TABLE (emp) AS e, label => 'what',
                    columns => DESCRIPTOR (pay INTEGER, bonus INTEGER))) AS u
WHERE e.dept = 'dev';
-- name | what  | value
-- Ann  | pay   | 90
-- Ann  | bonus | 5
-- Bob  | pay   | 70
-- Bob  | bonus | NULL
-- Cid  | pay   | 80
-- Cid  | bonus | 3

-- In a view, which names the function as it does a table; the procedures stay as long as the
-- function is there, and the function as long as the view.
CREATE VIEW best_paid AS
  SELECT e.dept, e.name FROM TABLE (top_n(TABLE (emp) AS e PARTITION BY dept ORDER BY pay DESC));
ALTER TABLE emp RENAME COLUMN pay TO salary;
SELECT * FROM best_paid ORDER BY dept;
-- dept | name
-- dev  | Ann
-- ops  | Dee

SELECT specific_name AS function, routine_name AS procedure
FROM INFORMATION_SCHEMA.ROUTINE_ROUTINE_USAGE ORDER BY 1, 2;
-- function | procedure
-- top_n    | top_n_rows
-- unpivot  | unpivot_columns
-- unpivot  | unpivot_rows
