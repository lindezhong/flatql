# SQL

flatql speaks SQLite's dialect: the grammar is SQLite's (`parse.y`), names, types,
comparisons, `NULL` and errors behave as SQLite's do, and the test suite compares flatql
with SQLite statement by statement. It also takes some of the SQL standard's syntax that
SQLite lacks, with PostgreSQL's meaning ([The standard's syntax](#the-standards-syntax)).
This chapter lists what is supported and where flatql differs on purpose. Measured against
the SQL standard (ISO/IEC 9075) feature by feature, flatql's status of each is in
[spec/standard/features.tsv](../spec/standard/features.tsv), checked by the test suite,
and in [`information_schema.sql_features`](metadata.md#information_schema).

## Statements

```sql
CREATE [TEMP] TABLE [IF NOT EXISTS] [db.]name (
  column [type] [constraints...] | LIKE [db.]table [INCLUDING | EXCLUDING option]...,
  ...,
  [CONSTRAINT name] PRIMARY KEY (columns) [ON CONFLICT alg] [deferral]
  | UNIQUE [NULLS [NOT] DISTINCT] (columns | VALUE) [ON CONFLICT alg] [deferral] | CHECK (expr) [enforcement] | FOREIGN KEY (columns) REFERENCES table [(columns)] [MATCH SIMPLE | PARTIAL | FULL] [actions] [deferral] [enforcement]
) [STRICT] [, WITHOUT ROWID] [USING format] [WITH (option = value, ...)]
  [ON COMMIT PRESERVE ROWS | DELETE ROWS | DROP]
CREATE [TEMP] TABLE [IF NOT EXISTS] [db.]name [USING format] [WITH (...)] AS SELECT ...
  [WITH [NO] DATA]
CREATE [TEMP] TABLE [IF NOT EXISTS] [db.]name OF type
  [(column [WITH OPTIONS] constraints... | table constraint, ...)] [options as above]

DROP TABLE [IF EXISTS] [db.]name [RESTRICT | CASCADE]

CREATE [TEMP] VIEW [IF NOT EXISTS] [db.]name [(columns)] AS SELECT ...
  [WITH [CASCADED | LOCAL] CHECK OPTION]

DROP VIEW [IF EXISTS] [db.]name [RESTRICT | CASCADE]

CREATE MATERIALIZED VIEW [IF NOT EXISTS] [db.]name [(columns)] [USING format] [WITH (...)]
  AS SELECT ... [WITH [NO] DATA]
REFRESH MATERIALIZED VIEW [CONCURRENTLY] [db.]name [WITH [NO] DATA]
ALTER MATERIALIZED VIEW [IF EXISTS] [db.]name RENAME [COLUMN] column TO new | RENAME TO new
DROP MATERIALIZED VIEW [IF EXISTS] [db.]name, ... [CASCADE | RESTRICT]

CREATE [TEMP] TRIGGER [IF NOT EXISTS] [db.]name [BEFORE | AFTER]
  INSERT | DELETE | UPDATE [OF columns] ON table [FOR EACH ROW] [WHEN expr]
  BEGIN statement; ... END
CREATE [TEMP] TRIGGER [IF NOT EXISTS] [db.]name [BEFORE | AFTER | INSTEAD OF]
  INSERT | DELETE | UPDATE [OF columns] ON table
  [REFERENCING OLD | NEW [ROW | TABLE] [AS] name ...] [FOR EACH ROW | STATEMENT] [WHEN expr]
  statement | BEGIN ATOMIC statement; ... END
DROP TRIGGER [IF EXISTS] [db.]name

CREATE [UNIQUE] INDEX [IF NOT EXISTS] [db.]name ON table [USING ordered | hash]
  (column | expr [COLLATE name] [ASC|DESC], ...) [NULLS [NOT] DISTINCT] [WHERE expr]
DROP INDEX [IF EXISTS] [db.]name
REINDEX [[db.]name]
ANALYZE [db | [db.]table | [db.]index]
PRAGMA [db.]optimize
VACUUM [db | [db.]table] [INTO 'path']

ALTER TABLE [db.]table RENAME TO name
ALTER TABLE [db.]table RENAME [COLUMN] column TO name
ALTER TABLE [db.]table ADD [COLUMN] column [type] [constraints...]
ALTER TABLE [db.]table DROP [COLUMN] column [RESTRICT | CASCADE]
ALTER TABLE [db.]table ADD [CONSTRAINT name] CHECK (expr) [enforcement]
ALTER TABLE [db.]table ADD [CONSTRAINT name] PRIMARY KEY | UNIQUE [NULLS [NOT] DISTINCT]
    (columns) [ON CONFLICT alg] [deferral]
ALTER TABLE [db.]table ADD [CONSTRAINT name] FOREIGN KEY (columns) REFERENCES ...
ALTER TABLE [db.]table DROP CONSTRAINT name [RESTRICT | CASCADE]
ALTER TABLE [db.]table ALTER CONSTRAINT name [NOT] ENFORCED
ALTER TABLE [db.]table ALTER [COLUMN] column SET NOT NULL [ON CONFLICT alg] | DROP NOT NULL
ALTER TABLE [db.]table ALTER [COLUMN] column SET DEFAULT expr | DROP DEFAULT
ALTER TABLE [db.]table ALTER [COLUMN] column [SET DATA] TYPE type [COLLATE c] [USING expr]
ALTER TABLE [db.]table ALTER [COLUMN] column ADD GENERATED ALWAYS | BY DEFAULT AS IDENTITY
  [(sequence options)]
ALTER TABLE [db.]table ALTER [COLUMN] column ADD SCOPE table | DROP SCOPE [RESTRICT | CASCADE]
ALTER TABLE [db.]table ALTER [COLUMN] column SET GENERATED ALWAYS | BY DEFAULT
  | SET sequence option | RESTART [[WITH] n] ...
ALTER TABLE [db.]table ALTER [COLUMN] column DROP IDENTITY [IF EXISTS]
ALTER TABLE [db.]table ALTER [COLUMN] column DROP EXPRESSION [IF EXISTS]

[WITH ...] INSERT [OR ROLLBACK|ABORT|FAIL|IGNORE|REPLACE] INTO [db.]table [AS alias] [(columns)]
  [OVERRIDING SYSTEM | USER VALUE] VALUES (...), (...) | SELECT ... | DEFAULT VALUES
  [ON CONFLICT [(columns) [WHERE ...]] DO NOTHING | DO UPDATE SET column = expr, ... [WHERE ...]]...
  [RETURNING columns]
[WITH ...] REPLACE INTO ...   -- INSERT OR REPLACE INTO ...
  -- an item of VALUES, and a SET's value, may be DEFAULT: the column's default

[WITH [RECURSIVE] cte, ...]
SELECT [DISTINCT] columns [FROM tables] [WHERE ...] [GROUP BY [DISTINCT] group, ... [HAVING ...]]
  [WINDOW name AS (window), ...]   -- a window may have a PATTERN
  [UNION | INTERSECT | EXCEPT [ALL | DISTINCT] [CORRESPONDING [BY (columns)]]
    SELECT ... | VALUES ... | TABLE t | (query)]...
  [ORDER BY expr [ASC|DESC] [NULLS FIRST|LAST], ...] [LIMIT n [OFFSET m]]   -- or LIMIT m, n
  -- or [OFFSET m [ROW|ROWS]] [FETCH FIRST|NEXT [n [PERCENT]] ROW|ROWS ONLY|WITH TIES],
  -- either order

VALUES (expr, ...), (expr, ...)   -- a query of columns column1, column2, ...
TABLE [db.]name                   -- SELECT * FROM name: a query, a compound's operand too
(query) [UNION ...] [ORDER BY ...]  -- a query in parentheses: an operand, with its own
                                   -- WITH, ORDER BY, LIMIT, OFFSET, FETCH

[WITH ...] UPDATE [OR ROLLBACK|ABORT|FAIL|IGNORE|REPLACE] [db.]table | ONLY ([db.]table) [AS alias]
  SET column = expr | (columns) = (exprs) | (columns) = (SELECT ...), ...   -- (a) = 5 too
  [FROM tables] [WHERE ...] [RETURNING columns]
  [ORDER BY ...] [LIMIT n [OFFSET m]]

[WITH ...] DELETE FROM [db.]table | ONLY ([db.]table) [AS alias] [WHERE ...] [RETURNING columns]
  [ORDER BY ...] [LIMIT n [OFFSET m]]

[WITH ...] MERGE INTO [db.]table | ONLY ([db.]table) [[AS] alias]
  USING table | ONLY (table) | f(args) | (SELECT ...) [[AS] alias [(columns)]] ON expr
  WHEN MATCHED [AND expr] THEN UPDATE SET ... | DELETE | DO NOTHING
  WHEN NOT MATCHED BY SOURCE [AND expr] THEN UPDATE SET ... | DELETE | DO NOTHING
  WHEN NOT MATCHED [BY TARGET] [AND expr] THEN
    INSERT [(columns)] VALUES (...) | DEFAULT VALUES | DO NOTHING
  ... [RETURNING columns]

TRUNCATE [TABLE] [ONLY] [db.]table [*], ... [RESTART IDENTITY | CONTINUE IDENTITY]
  [CASCADE | RESTRICT]
COMMENT ON TABLE | VIEW | MATERIALIZED VIEW | FOREIGN TABLE | INDEX | SEQUENCE | DOMAIN [db.]name
  IS 'text' | NULL
COMMENT ON COLUMN [db.]table.column IS 'text' | NULL
COMMENT ON TRIGGER [db.]name ON [db.]table IS 'text' | NULL
COMMENT ON SERVER | FOREIGN DATA WRAPPER name IS 'text' | NULL

CREATE [TEMP] SEQUENCE [IF NOT EXISTS] [db.]name [AS smallint | integer | bigint]
  [INCREMENT [BY] n] [MINVALUE n | NO MINVALUE] [MAXVALUE n | NO MAXVALUE]
  [START [WITH] n] [CACHE n] [[NO] CYCLE] [OWNED BY table.column | NONE]
ALTER SEQUENCE [IF EXISTS] [db.]name [options as above] [RESTART [[WITH] n]]
ALTER SEQUENCE [IF EXISTS] [db.]name RENAME TO new
DROP SEQUENCE [IF EXISTS] [db.]name, ... [CASCADE | RESTRICT]

CREATE DOMAIN [db.]name [AS] type [COLLATE c] [DEFAULT value]
  [[CONSTRAINT name] NOT NULL | NULL | CHECK (expr)]...
ALTER DOMAIN [db.]name SET DEFAULT value | DROP DEFAULT | SET NOT NULL | DROP NOT NULL
ALTER DOMAIN [db.]name ADD [CONSTRAINT name] NOT NULL | CHECK (expr) [NOT VALID]
ALTER DOMAIN [db.]name DROP CONSTRAINT [IF EXISTS] name [RESTRICT | CASCADE]
ALTER DOMAIN [db.]name RENAME CONSTRAINT name TO new | VALIDATE CONSTRAINT name
ALTER DOMAIN [db.]name RENAME TO new
DROP DOMAIN [IF EXISTS] [db.]name, ... [CASCADE | RESTRICT]

ALTER TYPE [db.]name ADD ATTRIBUTE a type [DEFAULT value] [COLLATE c]
ALTER TYPE [db.]name DROP ATTRIBUTE [IF EXISTS] a [RESTRICT]
ALTER TYPE [db.]name ADD method_specification
ALTER TYPE [db.]name DROP [kind] METHOD m [(types)] | SPECIFIC METHOD m [RESTRICT]
ALTER TYPE [db.]name ALTER ATTRIBUTE a [SET DATA] TYPE type [COLLATE c]
ALTER TYPE [db.]name RENAME ATTRIBUTE a TO new | RENAME TO new

CREATE CAST (type AS type) WITH [SPECIFIC] FUNCTION f [(type)] [AS ASSIGNMENT]
CREATE CAST (type AS type) WITH [kind] METHOD m [()] FOR type | SPECIFIC METHOD m [AS ASSIGNMENT]
DROP CAST [IF EXISTS] (type AS type) [CASCADE | RESTRICT]
CREATE ORDERING FOR type EQUALS ONLY BY STATE [specific_name]
CREATE ORDERING FOR type EQUALS ONLY | ORDER FULL BY MAP | RELATIVE
  WITH [SPECIFIC] FUNCTION f [(types)] | WITH METHOD m [()] FOR type
DROP ORDERING FOR type [CASCADE | RESTRICT]
CREATE TRANSFORM FOR type group (TO SQL WITH FUNCTION f, FROM SQL WITH FUNCTION g) ...
ALTER TRANSFORM FOR type group (ADD (TO SQL WITH FUNCTION f) | DROP (FROM SQL), ...) ...
DROP TRANSFORM group | ALL FOR type [CASCADE | RESTRICT]

CREATE COLLATION [IF NOT EXISTS] [db.]name [FOR charset] FROM collation [NO PAD | PAD SPACE]
DROP COLLATION [IF EXISTS] [db.]name, ... [CASCADE | RESTRICT]
CREATE CHARACTER SET [db.]name [AS] GET charset [COLLATE collation]
DROP CHARACTER SET [IF EXISTS] [db.]name
CREATE TRANSLATION [db.]name FOR charset TO charset
  FROM { [SPECIFIC] FUNCTION [db.]function [(type)] | [db.]translation }
DROP TRANSLATION [IF EXISTS] [db.]name

CREATE XMLSCHEMA [IF NOT EXISTS] [db.]name [LOCATION 'uri'] AS 'schema document'
DROP XMLSCHEMA [IF EXISTS] [db.]name, ... [CASCADE | RESTRICT]

CREATE ASSERTION [db.]name CHECK (condition) [deferral]
DROP ASSERTION [db.]name [CASCADE | RESTRICT]

CREATE [OR REPLACE] FUNCTION [db.]name ([[IN] [param] type [DEFAULT expr], ...])
  RETURNS type | TABLE (column type, ...) [characteristic ...]
  RETURN expr | RETURN TABLE (query) | BEGIN ATOMIC stmt; ... END | AS 'text'
DROP FUNCTION | ROUTINE [IF EXISTS] [db.]name [(types)], ... [CASCADE | RESTRICT]
DROP SPECIFIC FUNCTION | PROCEDURE | ROUTINE | METHOD [IF EXISTS] [db.]specific_name, ...
  [CASCADE | RESTRICT]
CREATE [OR REPLACE] [INSTANCE | STATIC | CONSTRUCTOR] METHOD name ([param type, ...])
  [RETURNS type] FOR [db.]type body
CREATE [OR REPLACE] SPECIFIC METHOD [db.]specific_name body
DROP [INSTANCE | STATIC | CONSTRUCTOR] METHOD [IF EXISTS] name [(types)] FOR [db.]type
  [CASCADE | RESTRICT]
CREATE [OR REPLACE] PROCEDURE [db.]name
  ([[IN | OUT | INOUT] [param] type [DEFAULT expr], ...])
  [characteristic ...] stmt | BEGIN ATOMIC stmt; ... END | AS 'text'
DROP PROCEDURE [IF EXISTS] [db.]name [(types)], ... [CASCADE | RESTRICT]
CALL [db.]name ([[param =>] expr, ...])
GET [CURRENT] DIAGNOSTICS param = item, ... | CONDITION n param = item, ...
  | param = ALL [STATEMENT | CONDITION [n]]                    -- in a procedure's body
DECLARE name, ... type [DEFAULT expr]             -- a variable, at the start of BEGIN ATOMIC
SET name = expr | SET name[i] = expr              -- a variable or parameter, in a body
IF expr THEN stmt; ... [ELSEIF expr THEN stmt; ...] [ELSE stmt; ...] END IF   -- in a body
WHILE expr DO stmt; ... END WHILE                                             -- in a body

DECLARE name [SENSITIVE | ASENSITIVE | INSENSITIVE] [[NO] SCROLL] CURSOR
  [WITH HOLD | WITHOUT HOLD] [WITH RETURN | WITHOUT RETURN]
  FOR query [FOR READ ONLY | FOR UPDATE [OF column, ...]]
OPEN name
PREPARE name [ATTRIBUTES text] FROM text        -- dynamic SQL; name: an identifier, or
EXECUTE name [INTO param, ... | INTO area]      -- [GLOBAL | LOCAL] and a value
  [USING value, ... | USING area]               -- area: [SQL] DESCRIPTOR name
EXECUTE IMMEDIATE text
DEALLOCATE PREPARE name
ALLOCATE area [WITH MAX n]   DEALLOCATE area
DESCRIBE [INPUT | OUTPUT] name | CURSOR name STRUCTURE USING area [WITH NESTING]
GET area [VALUE n] name = item, ...   SET area [VALUE n] item = value, ...
PREPARE name [(type, ...)] AS statement         -- PostgreSQL's forms
EXECUTE name (value, ...)
DEALLOCATE [PREPARE] name | ALL
FETCH | MOVE [NEXT | PRIOR | FIRST | LAST | ABSOLUTE n | RELATIVE n | n | ALL
  | FORWARD [n | ALL] | BACKWARD [n | ALL]] [FROM | IN] name
  [INTO param, ...]                                            -- in a procedure's body
CLOSE name | ALL
ALLOCATE name [CURSOR] FOR PROCEDURE [db.]procedure [(types)]
UPDATE ... WHERE CURRENT OF name   DELETE FROM ... WHERE CURRENT OF name

USE database | SET SCHEMA 'database' | SET PATH 'database, ...'
SET TIME ZONE interval | LOCAL | DEFAULT | hours | 'zone'
SET CATALOG 'flatql'   SET NAMES 'charset'
SET XML OPTION DOCUMENT | CONTENT
SET COLLATION 'name' [FOR charset, ...] | SET NO COLLATION [FOR charset, ...]
SET DEFAULT TRANSFORM GROUP 'group' | SET TRANSFORM GROUP FOR TYPE type 'group'
CREATE DATABASE [IF NOT EXISTS] name [USING xlsx | xlsm]   -- USING: an Excel workbook
DROP DATABASE [IF EXISTS] name
CREATE SCHEMA [IF NOT EXISTS] name [AUTHORIZATION user]
  [DEFAULT CHARACTER SET charset] [PATH name, ...]
  [CREATE TABLE | VIEW | FUNCTION | PROCEDURE | INDEX
  | SEQUENCE | TRIGGER ...]...
DROP SCHEMA [IF EXISTS] name, ... [RESTRICT | CASCADE]
ATTACH [DATABASE] expr AS name
DETACH [DATABASE] name

LOAD extension              -- for this connection (extensions.md)
CREATE EXTENSION [IF NOT EXISTS] name [WITH] [VERSION 'v'] [CASCADE]
DROP EXTENSION [IF EXISTS] name [RESTRICT]
ALTER EXTENSION [db.]name UPDATE [TO 'v']

CREATE FOREIGN DATA WRAPPER name [HANDLER h | NO HANDLER] [VALIDATOR v | NO VALIDATOR]
  [OPTIONS (...)]   -- SQL/MED: Foreign data, below
ALTER FOREIGN DATA WRAPPER name [HANDLER ...] [VALIDATOR ...] [OPTIONS (...)] | RENAME TO n
DROP FOREIGN DATA WRAPPER [IF EXISTS] name, ... [CASCADE | RESTRICT]
CREATE SERVER [IF NOT EXISTS] name [TYPE 't'] [VERSION 'v'] FOREIGN DATA WRAPPER w
  [OPTIONS (...)]
ALTER SERVER name [VERSION 'v' | VERSION NULL] [OPTIONS (...)] | RENAME TO n
DROP SERVER [IF EXISTS] name, ... [CASCADE | RESTRICT]
CREATE USER MAPPING [IF NOT EXISTS] FOR user SERVER s [OPTIONS (...)]
ALTER USER MAPPING FOR user SERVER s OPTIONS (...)
DROP USER MAPPING [IF EXISTS] FOR user SERVER s
CREATE FOREIGN TABLE [IF NOT EXISTS] [db.]name (
  column [type] [OPTIONS (...)] [NOT NULL | NULL | CHECK (expr) | DEFAULT ... | COLLATE c
  | [GENERATED ALWAYS] AS (expr) [STORED]]..., ..., [CHECK (expr)]
) SERVER s [OPTIONS (...)]
ALTER FOREIGN TABLE [IF EXISTS] [db.]name OPTIONS (...) | ALTER [COLUMN] c OPTIONS (...)
  | RENAME TO n | RENAME [COLUMN] c TO n | ADD [COLUMN] ... | DROP [COLUMN] c | ...
DROP FOREIGN TABLE [IF EXISTS] [db.]name, ... [CASCADE | RESTRICT]
IMPORT FOREIGN SCHEMA remote [LIMIT TO (t, ...) | EXCEPT (t, ...)] FROM SERVER s INTO db
  [OPTIONS (...)]

BEGIN [DEFERRED | IMMEDIATE | EXCLUSIVE] [TRANSACTION] [modes]
START TRANSACTION [modes]
COMMIT [WORK] [AND [NO] CHAIN] | END [TRANSACTION]
ROLLBACK [WORK | TRANSACTION] [AND [NO] CHAIN] | ROLLBACK [WORK] TO [SAVEPOINT] name
  -- AND CHAIN: a transaction begins at once, with the modes of the one that ended
SAVEPOINT name
RELEASE [SAVEPOINT] name
SET TRANSACTION modes
SET SESSION CHARACTERISTICS AS TRANSACTION modes
  -- modes: ISOLATION LEVEL level | READ ONLY | READ WRITE | DIAGNOSTICS SIZE n, separated
  --   by commas
  -- level: READ UNCOMMITTED | READ COMMITTED | REPEATABLE READ | SERIALIZABLE
SET CONSTRAINTS ALL | [db.]name, ... DEFERRED | IMMEDIATE

PRAGMA [db.]name [= value | (value)]

tables:  table [parts] [join table [parts] [ON expr | USING (columns)]]...
parts:   PARTITION BY (columns)    -- beside an outer join
table:   [db.]name [[AS] alias] | [LATERAL] (SELECT ...) [[AS] alias]
         | [LATERAL] (VALUES ...) [[AS] alias] | (tables) [[AS] alias]
         | [LATERAL] f(args) [WITH ORDINALITY] [[AS] alias]
         | [TABLE (] f([name =>] targ | desc | expr, ... [copart]) [)] [[AS] alias]
         | [LATERAL] JSON_TABLE(...) [[AS] alias] | [LATERAL] XMLTABLE(...) [[AS] alias]
         | FINAL | NEW | OLD TABLE (INSERT | UPDATE | DELETE | MERGE ...) [[AS] alias]
         -- each alias may name the columns too: [AS] alias (columns)
targ:    TABLE (table | SELECT ... | f(args)) [[AS] alias [(columns)]]    -- a whole table
         [PARTITION BY column | (columns)] [PRUNE | KEEP WHEN EMPTY]
         [ORDER BY tkey | (tkey, ...)]
copart:  COPARTITION (argument, argument, ...), ...    -- by the names the tables have
desc:    DESCRIPTOR (column [type], ...) | CAST (NULL AS DESCRIPTOR)    -- a list of columns
tkey:    column [ASC|DESC] [NULLS FIRST|LAST]
join:    , | [NATURAL] [INNER | CROSS | LEFT [OUTER] | RIGHT [OUTER] | FULL [OUTER]] JOIN
group:   expr | () | ROLLUP (unit, ...) | CUBE (unit, ...) | GROUPING SETS (group | unit, ...)
unit:    expr | (expr, ...) | ()
cte:     name [(columns)] AS [[NOT] MATERIALIZED] (SELECT ...)
call:    f(args) [FILTER (WHERE expr)] [OVER (window) | OVER name]
window:  [name] [PARTITION BY expr, ...] [ORDER BY expr [ASC|DESC] [NULLS FIRST|LAST], ...]
         [frame]
frame:   ROWS | RANGE | GROUPS  start | BETWEEN start AND end
         [EXCLUDE NO OTHERS | CURRENT ROW | GROUP | TIES]
start, end: UNBOUNDED PRECEDING | n PRECEDING | CURRENT ROW | n FOLLOWING
         | UNBOUNDED FOLLOWING
```

Column constraints: `PRIMARY KEY [ASC|DESC] [ON CONFLICT alg] [AUTOINCREMENT] [deferral]`, `NOT
NULL [ON CONFLICT alg]`, `NULL`, `UNIQUE [NULLS [NOT] DISTINCT] [ON CONFLICT alg] [deferral]`,
`CHECK (expr) [enforcement]`, `DEFAULT value | (expr)`, `COLLATE name`, `REFERENCES table
[(column)] [actions] [deferral] [enforcement]`, `[GENERATED ALWAYS] AS (expr) [VIRTUAL
| STORED]` ([generated columns](#generated-columns)), `GENERATED ALWAYS | BY DEFAULT AS IDENTITY
[(sequence options)]` ([identity columns](#identity-columns-and-serial)), each after an optional
`CONSTRAINT name`; the types `serial`, `bigserial`, `smallserial` are PostgreSQL's shorthand
([SERIAL](#identity-columns-and-serial)); `alg` is `ROLLBACK`, `ABORT`, `FAIL`, `IGNORE` or
`REPLACE` ([Conflicts](#conflicts-and-upsert)).
Two `PRIMARY KEY` / `UNIQUE` constraints on the same columns with the same collations are
one (SQLite's index of the first), taking the `ON CONFLICT` of either (both:
`conflicting ON CONFLICT clauses specified`).

`UNIQUE NULLS NOT DISTINCT` (the standard's, PostgreSQL's) takes `NULL`s as equal: of the
rows with a key `(1, NULL)` there may be one. `NULLS DISTINCT` is the default, as in
SQLite: a key with a `NULL` is never another's. `a = NULL` is true of no row either way.

`UNIQUE (VALUE)` (the standard's S291; PostgreSQL has none) is a key of the entire row: no two
rows have the same values in every column, those `ADD COLUMN` adds included, and a
`DROP COLUMN` checks the rows that are left. In a table with a column named `value` it is
that column's key, as `UNIQUE ("value")` is always.

`GLOBAL TEMPORARY` and `LOCAL TEMPORARY` (the standard's) are `TEMP`, as in PostgreSQL: the
table is the session's. A `TEMP` table's `ON COMMIT` (the standard's, and PostgreSQL's
`DROP`) says what each commit does to it: nothing (`PRESERVE ROWS`, the default), delete
its rows (`DELETE ROWS`; outside a transaction each statement commits), or drop it
(`DROP`); on another table it is an error (`ON COMMIT can only be used on temporary
tables`).

A `deferral` is `[NOT] DEFERRABLE [INITIALLY DEFERRED | IMMEDIATE]`, or the standard's other
order, `INITIALLY DEFERRED | IMMEDIATE [[NOT] DEFERRABLE]`; `INITIALLY DEFERRED` alone says
`DEFERRABLE`, and `INITIALLY DEFERRED NOT DEFERRABLE` is an error. After a `PRIMARY KEY`
or `UNIQUE` it is theirs, as in PostgreSQL (SQLite gives it to the table's latest foreign
key, as flatql does elsewhere in a column's constraints):

- `NOT DEFERRABLE`, the default: each row is checked as it is written.
- `DEFERRABLE [INITIALLY IMMEDIATE]`: the rows are checked at the statement's end, which
  may pass through duplicates (`UPDATE t SET id = id + 1`).
- `DEFERRABLE INITIALLY DEFERRED`: at `COMMIT`, which fails with `UNIQUE constraint
  failed: t.a` while two rows share a key, undoing the transaction and ending it (as for
  deferred [foreign keys](#foreign-keys)); outside a transaction, at the statement's end.
  `DROP TABLE` (and `DROP SCHEMA`, `DROP DATABASE`) of a table with such duplicates is
  refused: `cannot drop table t because it has deferred UNIQUE violations`. PostgreSQL
  refuses it after they are mended too.

A deferrable key is no arbiter of `ON CONFLICT` and no foreign key's parent key (`foreign
key mismatch`), as PostgreSQL refuses both; `REPLACE` does not resolve it. `DEFERRABLE` on
an `INTEGER PRIMARY KEY` (the rowid's alias) or a `CHECK` is `UNSUPPORTED`.

`SET CONSTRAINTS` (the standard's, PostgreSQL's) changes when the transaction's deferrable
keys and [foreign keys](#foreign-keys) are checked, until it ends (`ROLLBACK TO` restores
what it changed after the savepoint): `ALL` of them, or those named, `DEFERRED` (at
`COMMIT`) or `IMMEDIATE` (at a statement's end; what they had put off is checked at once,
and the statement fails while it does not hold, changing nothing). A name is a
constraint's `CONSTRAINT` name, an [assertion](#assertions)'s, a `PRIMARY KEY`'s or
`UNIQUE`'s index name (`flatql_autoindex_t_1`), or the name
[`INFORMATION_SCHEMA`](metadata.md#information_schema) shows for one declared without
(`t_pkey`, `t_x_fkey`), of the current database and `temp` unless `db.` names one:
`constraint "c" does not exist`, `constraint "c" is not deferrable`. Outside a transaction
it does nothing but warn (`SET CONSTRAINTS can only be used in transaction blocks`).
`PRAGMA defer_foreign_keys = on` defers every foreign key whatever it says.

An `enforcement` is `[NOT] ENFORCED` (the standard's, PostgreSQL's), after a `CHECK` or a
foreign key: `NOT ENFORCED` writes the constraint down and never checks it, and a foreign
key's `ON DELETE` and `ON UPDATE` do nothing. `ENFORCED` is the default.

```sql
CREATE TABLE readings (
  sensor INTEGER REFERENCES sensors NOT ENFORCED,  -- some sensors are gone
  value REAL CONSTRAINT sane CHECK (value < 1000) NOT ENFORCED
);
ALTER TABLE readings ALTER CONSTRAINT sane ENFORCED;
```

`ALTER CONSTRAINT ... ENFORCED` checks the table's rows and fails when one does not pass, as
`ADD CONSTRAINT` does. Keys, `NOT NULL`, domains' constraints are always enforced (`UNIQUE
constraints cannot be marked NOT ENFORCED`). `flatql.constraints.enforced` and
`INFORMATION_SCHEMA.TABLE_CONSTRAINTS` show which are.

- `ORDER BY` and `GROUP BY` take expressions, result column numbers (`ORDER BY 2`) and
  aliases; `WHERE`, `GROUP BY` and `HAVING` may use a result column's alias when no
  column has that name, as in SQLite.
- A column outside an aggregate in an aggregate query comes from the group's first row;
  with a `min()` or `max()`, from the row it chose (`SELECT max(pay), name FROM staff`),
  as in SQLite 3.54 (with several of them, the last one's choice counts).
- `FILTER (WHERE expr)` after an aggregate (`count(*) FILTER (WHERE pay > 50)`) gives it
  only the rows where expr is true.
- Without `ORDER BY`, rows come in table order; rows that sort equal keep that order.
  With joins, rows come in the order of the first table, each followed by its matches
  in the order of the next; for a `RIGHT` or `FULL JOIN` the right table's rows without
  a match come after. Inner joins may be done in another order than FROM's (below), and
  so may SQLite's: use `ORDER BY`.

### Joins

`LEFT`, `RIGHT` and `FULL JOIN` give the rows without a match with NULLs for the other
side; `,`, `CROSS JOIN` and `JOIN` (`INNER`) are the same. `USING (x)` joins on equal
`x` and `NATURAL` on every column the two sides share; `*` then shows `x` once, and a
plain `x` is the left table's (the right one's for `RIGHT JOIN`, `coalesce()` of both
for `FULL JOIN`). A name in two tables must be qualified (`ambiguous column name`).
`USING (x) AS j` (the standard's) names the joined columns: `j.x` is that plain `x`, and
`j` has only the `USING` columns.

`t PARTITION BY (columns)` beside an outer join (the standard's F403; PostgreSQL has none)
joins each partition of `t`, its rows with the same values of those columns, on its own: a
row of the other table without a match in a partition comes once for it, with the
partition's values in those columns and `NULL` in `t`'s others. So a sparse table gets the
missing rows of each group:

```sql
SELECT s.shop, m.month, s.amount
  FROM sales s PARTITION BY (shop) RIGHT JOIN months m ON s.month = m.month;
```

- `t PARTITION BY (...)` stands after the alias, before a `RIGHT` or `FULL JOIN`, as the
  first of its joins, or after a `LEFT` or `FULL JOIN`; another join is an error (`a table
  with PARTITION BY before a join needs a RIGHT or FULL JOIN`). `FULL JOIN` takes it on
  both sides.
- The columns are the table's own, not joined by `USING` or `NATURAL`. `NULL`s are one
  partition.
- A partitioned table without rows has no partitions: the rows of the other table do not
  come at all.
- `partition` is still an alias (`FROM t partition`).

Joins in parentheses are SQLite's: first in FROM, without an alias, `ON` or `USING`, they
are the same joins without the parentheses; elsewhere they are one table, joined as a
whole, whose columns are still named by their tables (`FROM a LEFT JOIN (b JOIN c ON
b.id = c.id) ON a.id = b.id WHERE c.x > 1`), or by its alias.

`FROM t [AS a] TABLESAMPLE BERNOULLI | SYSTEM (percent) [REPEATABLE (seed)]` (the
standard's, PostgreSQL's) reads a sample of a table: each row with a chance of `percent`
(0 to 100: `sample percentage must be between 0 and 100`). flatql has no pages, so
`SYSTEM` samples rows as `BERNOULLI` does. Without `REPEATABLE` the sample is random; with
it, a seed gives the same rows each time while the table's rows stay as they were, two
equal rows alike (the choice is of a row's values and the seed). A view or a `WITH` query
has no sample (`TABLESAMPLE clause can only be applied to tables and materialized views`), and a
view of a sample cannot be written.

Tables are joined one at a time. With only inner joins, the first is the table with the
fewest rows, and the next the smallest that an `=` ties to the tables joined so far (so
`FROM a, b, c WHERE a.x = c.x AND c.y = b.y` never makes all pairs of a and b), decided
when the query runs; with an outer join, FROM's order. An `=` between the tables joined
so far and the next one, in `ON`, `USING` or `WHERE`, is a hash join: the rows of the
next table are hashed once (or found through its `PRIMARY KEY` or `UNIQUE` index when
the key is that column), with the comparison's affinity and collation. Other conditions
are checked on each pair of rows; a condition on one table alone filters its rows before
the join.

### Table-valued functions

A function in FROM gives rows: `json_each(json [, path])` a row for each element of a
JSON array or object, `json_tree(json [, path])` for the value and every element within
it, depth first ([JSON](functions.md#json)), `generate_series(start [, stop [, step]])`
the integers from `start` to `stop` (default 4294967295) by `step` (default 1, negative to
count down). Extensions add their own ([Extensions](extensions.md#table-valued-functions)).

```sql
SELECT n.id, tag.value FROM notes n, json_each(n.tags) tag WHERE tag.value LIKE 'w%';
SELECT date('2026-01-01', '+' || value || ' days') FROM generate_series(0, 6);
```

- `json_each` and `json_tree` have the columns `key` (an object's key, an array's index),
  `value`, `type`, `atom` (a value that is not an array or object), `id` (the element's
  place, as SQLite's JSONB numbers it), `parent` (its container's `id`, in `json_tree`),
  `fullkey` (its path) and `path` (its container's); `generate_series` has `value`.
- The arguments are columns of the function, hidden from `*` and `NATURAL`: `json` and
  `root`, `start`, `stop` and `step`. `FROM generate_series WHERE start = 1 AND stop =
  10` is `FROM generate_series(1, 10)`, as in SQLite; `start IN (1, 7)` calls it for
  each; a NULL argument gives no rows.
- An argument may read the tables before it in FROM (and after it, when the joins are
  inner): the function's rows are made again for each of their rows (`table-function
  argument references tables to its right` where an outer join forbids it). A
  comparison of `generate_series`'s `value` with a number in WHERE narrows the integers
  it makes: `FROM generate_series(1) WHERE value < 10` ends.
- `x IN f(args)` is `x IN (SELECT * FROM f(args))`. A function's name is not a table's
  (`'t' is not a function`); a table of that name is found first.
- `UNNEST(array, ...) [WITH ORDINALITY]` gives a row for each element of an
  [array](#arrays), `UNNEST(m)` for each of a [multiset](#multisets).
- A database may have table functions of its own: `CREATE FUNCTION ... RETURNS TABLE`
  ([Functions](#functions)).
- `pragma_<name>(arg, schema)` is the `PRAGMA` of that name that gives rows, as in SQLite:
  its columns, then `arg` (a table's or an index's name, when the PRAGMA takes one) and
  `schema` (a database), hidden. `SELECT name FROM pragma_table_info('t') WHERE pk = 0`;
  `FROM pragma_index_list('t') AS l, pragma_index_info(l.name)`. It only reads: no
  `PRAGMA` value is set through one.

### Polymorphic table functions

A function in FROM may take a whole table for an argument, and the columns it gives may depend on
that table (the standard's B200, SQL:2016). Extensions have such functions
([how to write one](extensions.md#polymorphic-table-functions)), and
[`CREATE FUNCTION`](#table-functions-with-component-procedures) makes them; PostgreSQL and SQLite
have none. `unpivot` is the one shown there, `joined` one that joins two tables:

```sql
SELECT o.id, u.field, u.value
FROM TABLE (unpivot(TABLE (orders) AS o PARTITION BY id)) AS u
WHERE u.field <> 'id';

SELECT s.who, d.title
FROM TABLE (joined(TABLE (staff) AS s PARTITION BY dept,
                   TABLE (depts) AS d PARTITION BY id
                   COPARTITION (s, d)));
```

- `TABLE (name)`, `TABLE (SELECT ...)` or `TABLE (f(args))` is the argument: a table, a view, a
  CTE, a query or another table function, whose `TABLE ( )` may be left out. The query sees the
  queries around this one, not the FROM terms beside the function.
- `PARTITION BY` splits it by columns of its own: the function runs once for each partition, and
  sees that one only. `ORDER BY` is the order it gets the rows in. Several columns are in
  parentheses, `PARTITION BY (a, b)`, as a comma starts the next argument. Without `PARTITION
  BY` the table is one partition. A function may work row by row instead (*row semantics*): its
  table takes neither clause.
- `NULL`s are one partition. The partitions come in the order of their columns, which is no
  promise: `ORDER BY` of the query orders its result.
- The result has the function's own columns, then the columns of `PARTITION BY`; or every column
  of the table, when the function *passes it through* (B205): each row then has the values of one
  row of the table, or `NULL`s. The alias after the call, `AS u (names)`, is of its own columns
  only; the others keep the name of the argument, `o.id`, or that of its table when it has no
  alias. The two aliases must differ.
- With several tables (B201) the function runs for each combination of their partitions (B207),
  each table's own.
- `COPARTITION (s, d)` after the last argument (B202) matches the partitions of tables, named as
  the query names them, by the values of their `PARTITION BY` instead, as a `FULL JOIN` would;
  `NULL`s match. Where a table lacks a partition the function sees it empty, and its columns are
  `NULL`; if the table is pruned the function does not run. The tables have as many columns in
  `PARTITION BY`, whose types can be compared. Several such lists (B203) are combined as tables
  are; a table is in one of them at most.
- An empty table: the function runs once, or not at all when it is declared so (`prune`, and row
  semantics always); not run for one table, it is not run at all. `PRUNE WHEN EMPTY` and `KEEP
  WHEN EMPTY` (B204) say it for one call, but not of row semantics.
- A function with no columns of its own, only those passed through, takes no alias.
- `DESCRIPTOR (a, b integer)` gives a function a list of columns, with types or without (B206),
  such as those it shall make: `split(TABLE (lines), DESCRIPTOR (id integer, item text))`. `CAST
  (NULL AS DESCRIPTOR)` is none. The names are no columns of a table: `ALTER TABLE` leaves them.
- Arguments are given all by place or all by name, `f(t => TABLE (orders), n => 2)`; those with a
  default may be left out. One that is a value may read the FROM terms before the function.
- `WITH ORDINALITY`, `TABLESAMPLE` and `MATCH_RECOGNIZE` do not go with such a function. The
  standard wants an alias after the call when the function has columns of its own; flatql does not
  ask for it.

### JSON_TABLE

```sql
JSON_TABLE(json, 'path' [AS name] [PASSING v AS name [, ...]]
           COLUMNS (column [, ...])
           [PLAN (plan) | PLAN DEFAULT ({OUTER | INNER} [, {UNION | CROSS}])]
           [{ERROR | EMPTY [ARRAY]} ON ERROR])
column:    name FOR ORDINALITY
         | name type [FORMAT JSON] [PATH 'path'] [wrapper] [quotes] [b ON EMPTY] [b ON ERROR]
         | name type EXISTS [PATH 'path'] [b ON ERROR]
         | NESTED [PATH] 'path' [AS name] COLUMNS (column [, ...])
plan:      name [{OUTER | INNER} p] | p UNION p [UNION ...] | p CROSS p [CROSS ...]
           -- p: name | (plan)
```

```sql
SELECT o.id, l.* FROM orders o, JSON_TABLE(o.doc, '$.lines[*]' COLUMNS (
  line FOR ORDINALITY, sku TEXT, qty INTEGER PATH '$.n' DEFAULT 1 ON EMPTY)) AS l;
```

The standard's table made of JSON: a row for each item the path finds, its columns read by
their own paths, whose `$` is that item (the [path language](functions.md#the-path-language)).

- A column is as [`JSON_VALUE`](functions.md#the-standards-query-functions) gives it; as
  `JSON_QUERY` when its type is `JSON` or it has `FORMAT JSON`, a wrapper or `QUOTES`; as
  `JSON_EXISTS` with `EXISTS`, of a boolean, integer, text or JSON type. Without `PATH` it is
  the member of its name, as the name is written.
- `NESTED PATH` reads the items inside: a row for each, with the columns around them
  repeated. Two of them side by side give their rows one after the other, the other's columns
  NULL. A row with nothing nested is there once, with NULLs.
- `PLAN` says otherwise: `INNER` leaves out the rows with nothing nested, `CROSS` pairs the
  rows of two nested paths. `PLAN (...)` names every path (`AS name`), `PLAN DEFAULT` is for
  all of them. PostgreSQL 19 has no `PLAN`.
- The columns' order is a path's own, then those of the paths nested in it, whatever `PLAN`
  says.
- `json`, `PASSING` and `DEFAULT` may read the tables before it in FROM, with or without
  `LATERAL`. A NULL gives no rows, as does an error of a row's path or a text that is not
  JSON, unless `ERROR ON ERROR`; an error of a column is the column's `ON ERROR`.
- The paths are literals. Names of columns and paths are all different.
- `json_table` followed by no `(` is a table's name.

### XMLTABLE

```sql
XMLTABLE([XMLNAMESPACES('uri' AS prefix, ...),] 'query' [PASSING BY {REF | VALUE} x [AS name], ...]
         COLUMNS column [, ...])
column:  name FOR ORDINALITY
       | name type [BY {REF | VALUE}] [DEFAULT x] [PATH 'query']
```

```sql
SELECT o.id, i.* FROM orders AS o, XMLTABLE('/order/item' PASSING BY REF o.doc
  COLUMNS line FOR ORDINALITY, name TEXT PATH '.', price DECIMAL(9, 2) PATH '@price',
    size TEXT DEFAULT '-' PATH '@size') AS i;
-- 1 | 1 | tea | 2.50 | -
-- 1 | 2 | pot | 8.00 | -
-- 2 | 1 | jam | 3.00 | -
```

The standard's table made of XML (ISO/IEC 9075-14 7.1, `X300` to `X305`, `X086`): a row for each
item an [XQuery expression](#looking-into-xml) gives, its columns read by expressions of their own,
whose context is that item. (The `orders` are those of that section.)

- A column is what [`XMLCAST`](#looking-into-xml) makes of its items: text `x` in an `INTEGER`
  column is an error, and so are two elements in any but one of type XML. Without `PATH` it is the
  element of its name, as the name is written. None gives its `DEFAULT`, or NULL.
- A column `XML` has copies; one of type `XML(SEQUENCE)` the items themselves `BY REF`, whose `..`
  goes up from them. Without the words it is as `PASSING` says.
- `PASSING`'s values and the `DEFAULT`s may read the tables before it in FROM, with or without
  `LATERAL`. A NULL gives no rows.
- PostgreSQL's: `PASSING x` without `BY`, options in any order, `NOT NULL` (an error where the
  column would be NULL). Its expressions are XPath 1.0, and may be computed; here they are
  literals, as the standard has them. A text passed is not XML: write `XML '<a/>'`.
- `xmltable` followed by no `(` is a table's name.

### Views

```sql
CREATE VIEW big_orders AS SELECT id, amount FROM orders WHERE amount > 100;
CREATE VIEW totals (customer, n) AS SELECT customer_id, count(*) FROM orders GROUP BY 1;
SELECT * FROM big_orders JOIN customers ON customers.id = big_orders.id;
```

- A view is its query, run where the view is named as a subquery in `FROM` would be; its
  columns are the query's (or the names given), with their affinity and collation. It is
  recorded in [`flatql.tables`](metadata.md) (`type` `view`, `sql` its `CREATE VIEW`),
  and has no file. It is written through its `INSTEAD OF` trigger for the event
  ([Triggers](#triggers)), else, when it is automatically updatable, as its table.
- **Automatically updatable** (the standard's, PostgreSQL's rules): a view of one table
  or view (an updatable one), or of a [join or a `UNION ALL`](#updatable-joins-and-unions),
  without `WITH`, `DISTINCT`, `GROUP BY`, `HAVING`, `LIMIT`, `OFFSET` or `FETCH`, `UNION`,
  `INTERSECT` or `EXCEPT`, an aggregate or a window function. Its `WHERE` may have
  subqueries. `INSERT`, `UPDATE` and `DELETE` of a view of one table are the same statement on
  its table:
  - `UPDATE` and `DELETE` write the rows the view shows: its `WHERE` is added to the
    statement's. An `INSERT` may write a row it will not show.
  - A view column that is a column of the table is written as that column; another
    (`a * 2 AS a2`) cannot be: `cannot insert into column "a2" of view "v"` (`cannot
    update ...`). A table column the view does not show takes its default on `INSERT`.
  - `RETURNING`, `UPDATE ... FROM`, subqueries of the statement and `DEFAULT` work as on
    a table; a view of a view is written down to its table. `ON CONFLICT` is refused
    (`cannot UPSERT a view`), and so is `MERGE` into a view.
  - Any other view, without the trigger, is `cannot modify v because it is a view`.
- **WITH [CASCADED | LOCAL] CHECK OPTION** after the query: a row `INSERT` or `UPDATE`
  writes through the view must be one the view shows, its `WHERE` true (not NULL), or
  the statement fails: `new row violates check option for view "v"`, checked after the
  table's constraints. `CASCADED` (the default) checks the views below it too; `LOCAL`
  only those below that have an option of their own. A view without one, over one with
  it, has that one's checked. `DELETE` checks nothing. Only an automatically updatable
  view takes the option (`WITH CHECK OPTION is supported only on automatically
  updatable views`). 0.12.0 refuses a database with one ([Metadata](metadata.md)).

  ```sql
  CREATE VIEW open_orders AS SELECT id, amount, amount * 1.2 AS gross FROM orders
    WHERE closed IS NULL AND customer_id IN (SELECT id FROM customers WHERE active);
  UPDATE open_orders SET amount = amount + 1 WHERE id = 7;   -- orders, if it shows 7
  DELETE FROM open_orders WHERE gross > 1000 RETURNING id;
  ```
- Its tables are looked up when a statement reads it, not when it is created (as in
  SQLite): one that reads itself is `circularly defined`. The query may not have
  parameters.
- A view depends on the tables, views and columns it reads: `DROP TABLE`, `DROP VIEW`,
  `DROP MATERIALIZED VIEW` and `DROP COLUMN` of one are `RESTRICT` unless `CASCADE` is
  said (the standard's, PostgreSQL's; SQLite drops it and leaves the view to fail):
  `cannot drop table t because other objects depend on it`. `CASCADE` drops the views
  and materialized views it breaks too (`drop cascades to view v`). A dependent is a view
  (of its database or `TEMP`) that plans before the drop and not after: one that failed
  already does not hold a drop back.
- The bodies of [functions and procedures](#functions) and of [triggers](#triggers) hold what they
  use as a view does, of a procedure each statement that plans: the drop is refused, and `CASCADE`
  drops the function, procedure or trigger too. `DROP PERIOD` and `DROP SYSTEM VERSIONING` alike.
  A table's own triggers go with it, and a procedure that makes or drops tables itself is held by
  the statements before the first `CREATE`, `ALTER` or `DROP` only. PostgreSQL has the same of
  functions in SQL whose body is no string; a trigger's function there, and SQLite's triggers, are
  left to fail.
- Unqualified names in a view are tables of the view's own database, whatever `USE` made
  current; a view may not name tables of another one (`view v cannot reference objects
  in database sales`) unless it is `TEMP`, or the `flatql` database.

### Updatable joins and unions

```sql
CREATE VIEW sales AS SELECT o.id, o.amount, c.name
  FROM orders o JOIN customers c ON c.id = o.customer_id;
UPDATE sales SET amount = amount + 5 WHERE name = 'Ana';   -- orders
DELETE FROM sales WHERE id = 11;                           -- orders
UPDATE sales SET name = 'Anna';
-- cannot update column "name" of view "sales": a row of table "customers" may be in several
-- rows of the view, or its key not in it
```

The standard's T111 (9075-2 7.12, 7.13); PostgreSQL and SQLite need `INSTEAD OF` triggers.

- **A join** is written through to the tables it is *one-to-one* with. That is a table whose
  key (the columns of a `PRIMARY KEY`, or of a `UNIQUE`, all `NOT NULL`) the view shows as
  columns, and each row of which is in one row of the view at most: the equalities of
  `WHERE`, `ON` and `USING` lead from its row to a key of every other table. In `sales` an
  order has one customer, and `orders` is one; a customer has many orders. A table whose rows an
  outer join may leave out is none.
  - `UPDATE` sets the columns of those tables, of several at once too; a `USING` column is
    that of both. `DELETE` deletes the row of each of them, not of the other tables.
  - `INSERT` needs the join to be one-to-one with every table: a row goes into each, columns
    not given take their `DEFAULT` (`cannot insert into view "sales": a row of it is not one new
    row of each of its tables`). The join's equality fills nothing in: show both columns, or
    join by `USING`.
  - `RETURNING` and `NEW TABLE` give the rows as the view has them after the statement: one
    that left the view is not among them.
- **UNION ALL** of queries that are updatable, of different tables, and with the same columns
  updatable: `UPDATE` and `DELETE` write the table each row comes from. `INSERT` is refused
  (`its query is a UNION ALL`), and `LIMIT` with the write not supported.
- The rows and the new values are found before anything is written: a subquery of the statement
  sees every table as it was. Triggers on the tables fire; an `INSTEAD OF` trigger of the view
  goes first, and one of a view that a `UNION ALL` reads writes in the place of its table.
- **WITH CHECK OPTION**: a row written must still be one of the view's: its `WHERE` true, and
  joined as before.
- `changes()` counts the view's rows. `FULL JOIN`, `PARTITION BY`, and joins of a subquery or a
  parenthesized join to be written stay read-only (`cannot modify v because it is a view`).
- A cursor [`FOR UPDATE`](#cursors) may be of such a join.

### Materialized views

```sql
CREATE MATERIALIZED VIEW totals (customer, n) AS
  SELECT customer_id, count(*) FROM orders GROUP BY 1;
SELECT * FROM totals;                    -- the rows as they were made
REFRESH MATERIALIZED VIEW totals;        -- made again from orders
CREATE MATERIALIZED VIEW later AS SELECT * FROM orders WITH NO DATA;
SELECT * FROM later;  -- materialized view "later" has not been populated
```

PostgreSQL's (`createas.c`, `matview.c`): a table its query fills. Its rows are a data
file of its database, as a table's (`totals.json`; `USING` and `WITH (...)` as in `CREATE
TABLE`); [`flatql.tables`](metadata.md#stored-flatql) records it as `type` `matview`, `sql`
its `CREATE MATERIALIZED VIEW` (its columns named), and `populated`.

- Its columns are the query's, named as `CREATE TABLE ... AS` names them, or by the list
  given (the first ones; more names than columns: `too many column names were
  specified`).
- Only `REFRESH` writes it: `INSERT`, `UPDATE`, `DELETE` are `cannot change materialized
  view "m"`; `TRUNCATE` is `"m" is not a table`, `MERGE` refused; it has no triggers
  (`relation "m" cannot have triggers`) and is no foreign key's parent (`foreign key
  mismatch`).
- `REFRESH` runs the query again and replaces the rows, in the transaction (`ROLLBACK`
  gives the old ones back), through `INSERT`'s path: a unique index on it fails the
  `REFRESH` on a duplicate. `CONCURRENTLY` takes PostgreSQL's checks (it needs a unique
  index of columns without `WHERE`, rows already, and no `WITH NO DATA`) and replaces the
  rows the same way: no other handle sees them before the commit anyway.
- `WITH NO DATA` (at `CREATE` or `REFRESH`) leaves it empty and unreadable until a
  `REFRESH`: a query that reads it fails when it runs (`materialized view "m" has not been
  populated`); one only planned (`EXPLAIN QUERY PLAN`, a view of it, a text `ALTER`
  checks) does not.
- Indexes on it are allowed, `COMMENT ON MATERIALIZED VIEW` too. `ALTER MATERIALIZED VIEW`
  renames it or a column (its text follows, and so do the views and triggers that name
  it); `ALTER TABLE`'s other actions are `ALTER action ADD COLUMN cannot be performed on
  relation "m"`.
- Its query is planned at `CREATE` and its tables found then, as `CREATE TABLE ... AS`'s;
  renaming them rewrites its text as a view's. It reads its own database (and `flatql`),
  as a view does; it is never `TEMP` (`materialized views must not use temporary
  objects`) and has no parameters. The kind named is checked: `"t" is not a materialized
  view`, `"m" is not a table; use DROP MATERIALIZED VIEW to remove a materialized view`.
  A view that reads it holds its `DROP` back unless `CASCADE` ([Views](#views)).

### Generated columns

A column `AS (expr)` holds what the expression gives for its row, computed when the row
is written; `INSERT` and `UPDATE` cannot set it (`cannot UPDATE generated column "b"`), an
`INSERT` without a column list gives values to the other columns only. As in SQLite, it
may use the row's columns (and other generated columns, without a loop), not
subqueries, parameters or non-deterministic functions; it cannot be in the `PRIMARY
KEY` nor have a `DEFAULT`, and a table needs one column that is not generated. Queries,
indexes and `CHECK`s use it as any column.

```sql
CREATE TABLE items (price REAL, qty INTEGER,
  total REAL AS (price * qty) STORED,   -- in the file, for other programs to read
  label AS (qty || ' x ' || price));    -- VIRTUAL: not in the file
```

- `VIRTUAL` (the default) is not in the file: it is computed when the table is read. A
  file that has a key of that name is `CORRUPT`.
- `STORED` is in the file, but read it is computed again: the expression wins over a
  value edited by hand, which the table's next commit writes back.
- `ALTER TABLE ADD COLUMN` adds a `STORED` one to an empty table only (`cannot add a
  STORED column`), as SQLite; `DROP COLUMN` of a column one uses fails, `RENAME COLUMN`
  rewrites its expression. `PRAGMA table_xinfo` shows them (`hidden` 2 for `VIRTUAL`, 3
  for `STORED`); `PRAGMA table_info` does not.

`CREATE TABLE t AS SELECT ...` makes a table of the query's columns and rows. A column
is named as the query names it (a repeated name gets `:1`, `:2`, as in SQLite) and has
the declared type of the column it comes from, else its expression's affinity's
(`INTEGER`, `DECIMAL`, `TEXT`, ...; none for others, nor where the parts of a `UNION` differ
so that no one type holds their values), with no constraint. `WITH NO DATA` makes
the table without the rows (the query is planned, not run); `WITH DATA` is the default.

`FETCH FIRST p PERCENT ROWS ONLY` (the standard's) keeps `CEILING(p × N / 100)` rows,
from `OFFSET` on, N being all the query's rows; p is clamped to 0–100. It reads every
row first; `WITH TIES` is not supported with it.

### CHECK constraints

`CHECK (expr)`, on a column or the table, is checked for every row `INSERT` or `UPDATE`
writes (after `NOT NULL`, before `UNIQUE`): a row for which it is false fails the statement
with `CHECK constraint failed: name`, the constraint's name or else its text. `NULL`
passes, as in SQLite. The expression may use the table's columns and subqueries, not
parameters, aggregates or the current time (`date('now')`: `non-deterministic use of
date() in a CHECK constraint`; `CURRENT_DATE` is allowed, as in SQLite). `CREATE TABLE`
over an existing file checks its rows too. CHECKs are rows of
[`flatql.constraints`](metadata.md).

A `CHECK` with a subquery (the standard's; SQLite and PostgreSQL have none) says something
of other rows, or of other tables of the same database:

```sql
CREATE TABLE lines (
  product INTEGER CHECK (product IN (SELECT id FROM products WHERE NOT retired)),
  amount INTEGER,
  CONSTRAINT stock CHECK ((SELECT sum(amount) FROM lines) <= 100)
);
```

- It holds for every row of its table when a statement ends, with all the statement wrote,
  its triggers and foreign keys' actions included. So a statement that writes a table the
  subquery reads fails too: `UPDATE products SET retired = TRUE` while `lines` has one
  (`CHECK constraint failed: ...`).
- It is the statement that fails: `OR IGNORE` does not skip a row for it, `OR FAIL` keeps
  none.
- After a write to a table its subquery reads it is computed for all its table's rows,
  otherwise for the rows written: give the subquery an index to look in.
- The tables are of the `CHECK`'s own database (`a CHECK constraint cannot reference objects
  in database temp`); a `TEMP` table's `CHECK` may read any.
- `DROP` of a table, a view, a function or a column it reads fails (`cannot drop table p
  because other objects depend on it`); `CASCADE` drops the constraint. Renames rewrite it.
- Of two transactions of different processes at `read_committed`, each may write what the
  other's `CHECK` read; the [other levels](transactions-and-concurrency.md) see it.
- A `CHECK` calling an SQL function that reads a table, without a subquery of its own, is
  checked for the rows written only.

### Assertions

An assertion (the standard's; neither SQLite nor PostgreSQL has them) is a condition of a
whole database, of no table in particular. A statement that would leave it false fails:

```sql
CREATE TABLE shifts (day DATE, nurse TEXT);
INSERT INTO shifts VALUES (DATE '2024-05-01', 'ana'), (DATE '2024-05-01', 'bo');
CREATE ASSERTION covered CHECK (
  NOT EXISTS (SELECT 1 FROM shifts GROUP BY day HAVING count(*) < 2)
);
DELETE FROM shifts WHERE nurse = 'bo';
-- assertion "covered" violated
```

- It is computed at the end of each statement that wrote a table it reads, through views and
  SQL functions too, once for the statement with its triggers and foreign keys' actions. True
  and `NULL` pass. It must hold when it is made.
- With `INITIALLY DEFERRED`, or `DEFERRABLE` and `SET CONSTRAINTS name DEFERRED`, a
  [transaction](transactions-and-concurrency.md#deferred-foreign-keys) may break it on the
  way: it is computed at `COMMIT`, which fails and undoes the transaction, or by `SET
  CONSTRAINTS name IMMEDIATE`. `[NOT] ENFORCED` is not for assertions.
- Its name is one no other constraint of the database has (`constraint "x" already exists`).
- What it may not have, the tables it may read, `DROP`, `CASCADE`, renames and transactions of
  other processes are as for a [`CHECK` with a subquery](#check-constraints).
- Assertions are rows of [`flatql.assertions`](metadata.md); `PRAGMA integrity_check` lists
  those that do not hold, files changed by something else.

### Foreign keys

A column's `REFERENCES parent [(column)]`, or the table's `FOREIGN KEY (columns)
REFERENCES parent [(columns)]`, says that a row's key (its values of those columns) is a
row's of the parent table of the same database. The parent's columns are its `PRIMARY
KEY` when not named; they must be its `PRIMARY KEY` or a `UNIQUE` (of the columns'
collations, without `WHERE`), else a statement that writes either table fails with
`foreign key mismatch - "child" referencing "parent"`. A key with a `NULL` is not
checked (`MATCH SIMPLE`, the default); under `MATCH FULL` a key is all `NULL` or none, a
key `NULL` in part failing as a key without a parent row, and under `MATCH PARTIAL` its
values that are not `NULL` must be those of one parent row (below). flatql checks foreign
keys unless told not to, where SQLite needs `PRAGMA foreign_keys = on` first (below).

```sql
CREATE TABLE orders (
  id INTEGER PRIMARY KEY,
  customer_id INTEGER REFERENCES customers ON DELETE CASCADE
);
```

- A statement fails with `FOREIGN KEY constraint failed` when, at its end, a child row
  has no parent row: it may pass through such rows on its way (a table referencing
  itself, written in any order). `DEFERRABLE INITIALLY DEFERRED` puts the check off to
  `COMMIT`, which fails while there are any, undoing the transaction and ending it (the
  standard's and PostgreSQL's; SQLite's stays open);
  `ROLLBACK TO` forgets the ones after its savepoint. Outside a transaction a
  statement is one, checked at its end.
- `ON DELETE` and `ON UPDATE` (of the parent key) say what becomes of the child rows:
  `NO ACTION` (the default: the check above), `RESTRICT` (fails at once, even deferred),
  `CASCADE` (deleted, or given the new key), `SET NULL`, `SET DEFAULT` (the column's
  `DEFAULT`, whose parent row must exist). The child rows are written as an `UPDATE` or
  `DELETE` of their table would write them, its triggers firing and its own foreign
  keys' actions after, down to 1000 levels; an action fires within itself whatever
  `PRAGMA recursive_triggers` says, as in SQLite. A child key of another type than the
  parent's is taken as the parent's column would store it, by the actions as by the
  check (SQLite 3.54.1's actions miss some such rows; later SQLite does as flatql).
- `REPLACE` deleting a parent row deletes it as `DELETE` would. `DROP TABLE` of a parent
  another table's key names is `RESTRICT` (`cannot drop table p because other objects
  depend on it`; SQLite deletes its rows first); `DROP TABLE p CASCADE` drops those keys,
  leaving the child rows, as PostgreSQL does (`drop cascades to constraint c_x_fkey on
  table c`). A table whose own key names it drops as SQLite's: its rows deleted first
  (its triggers not firing), its actions run. `ALTER TABLE ... RENAME` (the table, a
  column) rewrites the foreign keys that name it; `DROP COLUMN` drops a column's
  `REFERENCES` with it and fails for a column of a table's `FOREIGN KEY`; `ADD COLUMN ...
  REFERENCES` takes no default but `NULL` on a table with rows; `DROP CONSTRAINT name`
  drops one, by its name or the one made for it (`c_x_fkey`).
- `MATCH PARTIAL` (the standard's; PostgreSQL has none): several parent rows may match one
  child row, `(1, NULL)` both `(1, 1)` and `(1, 2)`. `ON DELETE` and `ON UPDATE` act on a
  child row when the last of them goes. `ON UPDATE` changes only the columns of the child
  row whose value changed in the parent row and that are not `NULL`; when `CASCADE` would
  give one key several values, the statement fails (`the rows of table "p" a key of table
  "c" matches were given different values`, 27000). `RESTRICT` fails when the parent row
  is the only one of a child row, whichever of the key's columns change.
- Another name after `MATCH` is a syntax error, where SQLite ignores any; `PRAGMA
  foreign_key_list` shows `FULL`, `PARTIAL` or `NONE`. `NOT DEFERRABLE` and `INITIALLY
  IMMEDIATE` are the default.
- Checking them is the session's choice: `PRAGMA foreign_keys = off` (not within a
  transaction, where it does nothing, as in SQLite), the open option `foreign_keys`
  ([Lua API](lua-api.md)), else the database's setting ([Metadata](metadata.md)), else on.
  `PRAGMA defer_foreign_keys = on` defers every key until the transaction ends, and `SET
  CONSTRAINTS` a deferrable one ([deferral](#statements)).
  `PRAGMA foreign_key_check [(table)]` lists the rows without a parent (table, the
  `INTEGER PRIMARY KEY` or else the row's place in its table, `NULL` for a table
  `WITHOUT ROWID`, parent, the key's number), and those `NULL` in part of a `MATCH FULL`
  key, whether the parent table is there or not,
  for files edited by hand or rows written with the checks off; `PRAGMA
  foreign_key_list(table)` lists a table's keys, the latest first.
- The child rows of a parent row are found by an index whose first columns are the
  key's (of the same types and collations), else by reading the child table: index the
  key of a large child table, as SQLite advises. Foreign keys are rows of
  [`flatql.constraints`](metadata.md) of type `f`.

### Periods

A table may have one period: two of its columns that say from when to when each row holds, the end
not in it (the standard's T181; not SQLite's, and PostgreSQL has range types instead).

```sql
CREATE TABLE price (id INTEGER, amount INTEGER, s DATE NOT NULL, e DATE NOT NULL,
  PERIOD FOR valid (s, e), PRIMARY KEY (id, valid WITHOUT OVERLAPS));
INSERT INTO price VALUES (1, 10, '2024-01-01', '2024-03-01'), (1, 12, '2024-03-01', '2024-06-01');
SELECT amount FROM price WHERE id = 1 AND valid CONTAINS DATE '2024-03-15';                -- 12
INSERT INTO price VALUES (1, 11, '2024-02-01', '2024-04-01');
-- UNIQUE constraint failed: price.id, price.valid

CREATE TABLE sale (n INTEGER PRIMARY KEY, id INTEGER, s DATE NOT NULL, e DATE NOT NULL,
  PERIOD FOR open (s, e), FOREIGN KEY (id, PERIOD open) REFERENCES price (id, PERIOD valid));
INSERT INTO sale VALUES (1, 1, '2024-02-01', '2024-04-01');  -- two prices have its days
DELETE FROM price WHERE amount = 12;                         -- FOREIGN KEY constraint failed

UPDATE price FOR PORTION OF valid FROM DATE '2024-05-01' TO DATE '2024-05-15' SET amount = 9
  WHERE id = 1;
SELECT amount, s, e FROM price WHERE s >= '2024-03-01' ORDER BY s;
-- 12 | 2024-03-01 | 2024-05-01
--  9 | 2024-05-01 | 2024-05-15
-- 12 | 2024-05-15 | 2024-06-01
DELETE FROM price FOR PORTION OF valid FROM DATE '2024-05-15' TO DATE '2025-01-01';
```

- The two columns are both `DATE` or both the same timestamp type, `NOT NULL`, not generated. Each
  row's start is before its end, a `CHECK` that the period brings. The period has a name of its
  own, not a column's.
- `PRIMARY KEY` and `UNIQUE (columns, p WITHOUT OVERLAPS)`: rows may have the same key when their
  periods do not overlap; a `NULL` in the key is no key, as in any `UNIQUE`. It is checked when
  the statement ends, so an `UPDATE` may move periods past each other, or at `COMMIT` when
  deferred ([deferral](#statements)). Such a key has no `ON CONFLICT`, nor is it one for an
  `INSERT ... ON CONFLICT` or `OR REPLACE`: one that is violated fails the statement.
- `FOREIGN KEY (columns, PERIOD p) REFERENCES t (columns, PERIOD q)`: the parent rows of the key
  must have every moment of the child's period between them, one or several. The parent's key is one
  `WITHOUT OVERLAPS` of that period, named. `MATCH`, `DEFERRABLE` and `NOT ENFORCED` are as for
  [others](#foreign-keys); the actions are `NO ACTION` and `RESTRICT` only.
- `UPDATE t FOR PORTION OF p FROM x TO y [[AS] c] SET ...` and `DELETE FROM t FOR PORTION OF p FROM
  x TO y [[AS] c] ...` change the rows that hold at some time from `x` to before `y`, and only for
  that time: a row is cut to it, and what it had before `x` and from `y` on is inserted as rows of
  its own. `x` and `y` are dates or timestamps, a `?` too, and name no column of the table; with
  `x` not before `y`, or `NULL`, no row changes. `SET` may not name the period's columns.
  - The rows left over are inserted by an `INSERT`: its triggers fire, identity and generated
    columns get new values, and a key without the period (`id INTEGER PRIMARY KEY`) has no room for
    them (`UNIQUE constraint failed`). `RETURNING` and the count of changes leave them out.
  - `RESTRICT` of a `PERIOD` foreign key looks at the portion only.
  - Not for a view, nor with `WHERE CURRENT OF`, nor in `FINAL TABLE (...)` and the like.
- `ALTER TABLE t ADD PERIOD FOR p (s, e)` and `DROP PERIOD FOR p [RESTRICT | CASCADE]`: dropped, the
  columns stay; what names the period (a key, a view, a `CHECK`, a trigger, a function) keeps it,
  or goes with it (`CASCADE`). The columns of a period cannot be dropped, nor take `NULL` or
  another type.
- A temporary table and a foreign one have no periods. `CREATE TABLE ... LIKE` and `AS` take the
  columns only. Periods are rows of [`flatql.periods`](metadata.md).

### System-versioned tables

A table `WITH SYSTEM VERSIONING` keeps the rows an `UPDATE` or a `DELETE` takes away, with the time
each was current (the standard's T180; neither SQLite nor PostgreSQL has it).

```sql
CREATE TABLE account (id INTEGER PRIMARY KEY, balance INTEGER,
  s TIMESTAMP(6) WITH TIME ZONE GENERATED ALWAYS AS ROW START,
  e TIMESTAMP(6) WITH TIME ZONE GENERATED ALWAYS AS ROW END,
  PERIOD FOR SYSTEM_TIME (s, e)) WITH SYSTEM VERSIONING;
INSERT INTO account VALUES (1, 100, DEFAULT, DEFAULT);
INSERT INTO account (id, balance) VALUES (2, 50);
UPDATE account SET balance = 80 WHERE id = 1;   -- the row with 100 stays as an old version
SELECT id, balance FROM account;                -- 1 | 80, 2 | 50
SELECT id, balance FROM account
  FOR SYSTEM_TIME FROM DATE '2000-01-01' TO DATE '9000-01-01' WHERE id = 1;  -- 1 | 80, 1 | 100
```

- The two columns are the system's, `NOT NULL`, both `DATE` or both one timestamp type: from when
  the row is current, and to when. An `INSERT` gives them `DEFAULT` or leaves them out (`cannot
  insert a non-DEFAULT value into column "s"`; `OVERRIDING USER VALUE` ignores what is given), an
  `UPDATE` sets them to `DEFAULT` only. A current row ends at `9999-12-31 23:59:59.999999` (a
  `DATE` at `9999-12-31`), although flatql's types go further.
- The time is the transaction's: read once, at its first write of such a table. A row it changes
  twice has one old version, one it inserts and deletes has none. Two transactions in one tick of
  the clock are a microsecond apart; with fewer digits (`TIMESTAMP(0)`, `DATE`) changes within one
  second or day leave no version between them. When the clock was set back, a row younger than the
  transaction is not changed: `invalid row version` (`2201H`).
- Statements read and write the current rows, and keys, foreign keys and `CHECK`s are of those only.
  No trigger fires for an old version. A key, a foreign key and a `CHECK` may not have the
  system's columns.
- `FOR SYSTEM_TIME` after the table's name, before its alias, asks for versions, in `FROM` and in
  `MERGE ... USING`:

  | | the rows current |
  |---|---|
  | `t FOR SYSTEM_TIME AS OF x` | at `x` |
  | `t FOR SYSTEM_TIME FROM x TO y` | at any time from `x` to before `y` |
  | `t FOR SYSTEM_TIME BETWEEN x AND y` | at any time from `x` to `y`; `BETWEEN SYMMETRIC` in either order |

  `x` and `y` are dates or timestamps (a text is read as one), cast to the period's type; a `NULL`
  gives no row. They have no column and no parameter of a routine; a `?` or a subquery may be there.
  No index serves such a query, which `EXPLAIN QUERY PLAN` shows as `SCAN t FOR SYSTEM_TIME`. A
  view of one is not updatable. Only a system-versioned table takes it, not a view of one.
- The old versions are in the table's own file, with a hidden column, `_flatql_history`:
  [how](tables-and-files.md#old-versions-of-rows). It is not in `SELECT *`; by its name it can be
  read, not written.
- `ALTER TABLE ... ADD COLUMN` is flatql's own there (the standard refuses it): old versions have
  the column's `DEFAULT`, else `NULL`. `DROP COLUMN` and `ALTER COLUMN` are refused, `TRUNCATE` too;
  `RENAME` works.
- `PERIOD FOR SYSTEM_TIME` without `WITH SYSTEM VERSIONING` keeps the times of the rows and no old
  version. The table may have a [period](#periods) of its own beside it.
- `ALTER TABLE t ADD PERIOD FOR SYSTEM_TIME (s, e) ADD COLUMN s ... GENERATED ALWAYS AS ROW START
  ADD COLUMN e ... GENERATED ALWAYS AS ROW END` gives a table the period with its columns: the rows
  there are current from then on. `ADD SYSTEM VERSIONING` starts keeping old versions.
- `DROP SYSTEM VERSIONING [RESTRICT | CASCADE]` deletes the old versions; what asks for `FOR
  SYSTEM_TIME` of the table (a view, a trigger, a function, an assertion) refuses it, or goes
  with `CASCADE`. Then `DROP PERIOD FOR SYSTEM_TIME` drops the period and its two columns.
- Not for a temporary or a foreign table, nor as `LIKE`'s.

### Indexes

`CREATE INDEX` makes an index of a table, kept in memory: like `PRIMARY KEY`'s and
`UNIQUE`'s, it is built from the rows when the table is first read and kept up to date by
every write; only its definition is stored, as rows of [`flatql.indexes` and
`flatql.index_columns`](metadata.md). An index never changes a result: rows come in the
same order with it as without (rows of one key in the table's order).

- A term is a column or an expression of the row (`lower(name)`, `price * qty`), with an
  optional `COLLATE` (else its data type's, `type:semver`, or the column's; `BINARY` for an
  expression) and `ASC` or `DESC`.
  An expression may not hold a subquery, a parameter, an aggregate, a window function,
  a function whose result changes (`random()`, `CURRENT_DATE`; `date('now')` fails when
  it is run) or a column named with its table (`t.a`), as in SQLite.
- `WHERE expr` makes a partial index: it holds the rows the expression is true of.
- `UNIQUE`: no two rows of the index have the same key (`NULL`s are distinct, but with `NULLS
  NOT DISTINCT`, which says nothing of an index not `UNIQUE`). Made over a
  table that has such rows, it fails with `UNIQUE constraint failed: t.a`; then every
  write checks it, with the statement's conflict algorithm, and an `ON CONFLICT` target
  may name it (with the same `WHERE` for a partial index, the same expressions for an
  expression index). With an expression, the message names the index (`UNIQUE constraint
  failed: index 'i'`).
- `USING` (PostgreSQL's word) gives its type: `ordered` (the default) keeps the rows by
  their key, for equality, ranges and order; `hash` finds the rows of a key, for equality
  only; or [an extension's](extensions.md#index-types) (`USING trigram`, for `LIKE
  '%abc%'`), enabled with `CREATE EXTENSION`.
- An index has a name of its own in its database: no table, view or other index may
  have it (`there is already a table named t`). Names starting with `sqlite_` are
  refused, as in SQLite. `DROP INDEX` drops one `CREATE INDEX` made (not a constraint's);
  `DROP TABLE` drops a table's. `REINDEX` checks that its name is a collation, a table
  or an index, and does nothing else: indexes are made from the rows anyway.
- `ANALYZE` and `PRAGMA optimize` check the name they are given (a database, a table or
  an index; SQLite's errors) and do nothing else. SQLite gathers statistics with them
  for its planner (`sqlite_stat1`); flatql's planner counts what it needs when a query
  runs (below), so nothing is stored and nothing grows stale.
- A table only inferred from its file (not declared) cannot be indexed: `CREATE TABLE`
  over the file declares it first.

A query reads a table through an index, instead of all its rows, when its `WHERE` (each
term of an `AND`) compares the index's terms with values that read no column of the query
(constants, parameters, an outer query's columns), with the index's collation:

- `=`, `IS`, `IS NULL` and `IN (...)` on its first terms, then `<`, `<=`, `>`, `>=` or
  `BETWEEN` on the next one (an ordered index; a hash index needs all its terms equal);
  an expression term is matched by the same expression (`WHERE lower(name) = 'ann'`).
- An index of one term whose type serves an operator (`LIKE`, `GLOB`, a function `f(x,
  value)`) is used for `x LIKE value` and the others (without `ESCAPE`), when nothing
  fits better and its type's `cost` does not say a scan is as cheap.
- A partial index serves a `WHERE` that has each term of its own `WHERE`.
- Of the indexes that fit, the one with a whole key of a `UNIQUE` index, else the most
  equal terms, else a range. Among equals, each counts the rows it would give for the
  values of this run (a hash index its key's, an ordered one the bounds of its range),
  and the fewest is read; the first created on a tie. The rest of `WHERE` is checked on
  the rows it gives.
- `ORDER BY` the terms of an ordered index (after those `WHERE` fixes with `=`), with its
  collation and its directions (or all of them reversed), and `NULLS` where the index has
  them, reads the rows in its order: no sort, and a `LIMIT` stops early. Only a query of
  one table, without aggregates, window functions or `DISTINCT`.
- `min(x)` or `max(x)`, a query's only aggregate without `GROUP BY`, reads the first row
  `WHERE` keeps from the end of an ordered index on `x`.
- A join probes an index on the column of an `=` instead of hashing the table.
- `FROM t INDEXED BY i` reads `t` through `i` only, when it fits (`no such index: i`;
  `no query solution` for a partial index the `WHERE` does not imply); `FROM t NOT
  INDEXED` reads every row. Also after `UPDATE t` and `DELETE FROM t`.

An index never changes a result, rows of one key coming in the table's order: so a query
without `ORDER BY` gives its rows in the table's order where SQLite gives the index's, and
`ORDER BY` a `DESC` keeps ties in the table's order where SQLite, walking the index
backward, reverses them. A `LIMIT` without `ORDER BY` on `UPDATE` / `DELETE` takes the
first rows in the table's order.

### EXPLAIN QUERY PLAN

`EXPLAIN QUERY PLAN statement` plans the statement without running it, and gives what the
plan does, as SQLite does: rows of `id`, `parent` (the `id` of the line it is part of, `0`
at the top), `notused` (always `0`) and `detail`. The [command
line](command-line.md#dot-commands) draws them as a tree, as SQLite's does (`.eqp on`
shows each statement's before its result):

```
flatql> EXPLAIN QUERY PLAN SELECT * FROM t WHERE a = 1 AND c IN (SELECT y FROM u) ORDER BY b;
QUERY PLAN
|--SEARCH t USING INDEX ta (a=?)
|--LIST SUBQUERY 1
|  `--SCAN u
`--USE TEMP B-TREE FOR ORDER BY
```

| `detail` | |
|---|---|
| `SCAN t` | every row of `t` (its alias, when it has one) |
| `SCAN t USING INDEX i` | every row, in the order of `i`: an `ORDER BY` without a sort |
| `SEARCH t USING INDEX i (a=? AND b>?)` | the rows `i` gives for its terms (`=`, then a range: `>` for a lower bound, `<` for an upper one); `INTEGER PRIMARY KEY (rowid=?)` for the rowid |
| `SEARCH t USING INDEX i (a=?) OR INDEX j (b=?)` | indexes that fit alike: the one counting the fewest rows is read, when the query runs |
| `SEARCH u USING AUTOMATIC INDEX (x=?)` | a join's table hashed by its keys |
| `... PARTITION BY (c)` | a table [joined partition by partition](#joins) |
| `... LEFT-JOIN` | the right side of a `LEFT JOIN` |
| `SCAN f VIRTUAL TABLE` | a [table-valued function](#table-valued-functions) |
| `SCAN t FOREIGN TABLE (...)` | a [foreign table](#foreign-tables): its wrapper's scan, with what the wrapper says of it |
| `SCAN CONSTANT ROW`, `SCAN 3-ROW VALUES CLAUSE` | a query without `FROM`, `VALUES` |
| `USE TEMP B-TREE FOR ORDER BY` (`GROUP BY`, `DISTINCT`) | a sort |
| `SCALAR SUBQUERY 1`, `LIST SUBQUERY 2` | a subquery (`EXISTS`, `IN`, `ANY`/`ALL`, a value), numbered; `CORRELATED` when it reads the row of the query around it, so it runs for each row |
| `MATERIALIZE c` | the rows of a CTE, a view or a subquery in `FROM`, made before the query reads them |
| `SETUP`, `RECURSIVE STEP` | the parts of a recursive CTE |
| `COMPOUND QUERY`, `LEFT-MOST SUBQUERY`, `UNION ALL`, `UNION USING TEMP B-TREE` | the parts of a compound query |

Joined tables are listed in the order they are read, the one of fewer rows first (counted
now). An `UPDATE` or `DELETE` gives how it finds its rows (as `SELECT` would), then its
subqueries; an `INSERT ... SELECT` its `SELECT`'s; a `MERGE` its source's, then the join
of target and source ([MERGE](#merge)); an `INSERT ... VALUES` and the other statements
give no rows. Nothing is run: no trigger fires, no row changes, no file is
written; the errors are planning's (`no such table: t`).

Where flatql plans as SQLite does, `detail` is SQLite's text. Where it does not, it says
what flatql does: a subquery in `FROM` and a view are `MATERIALIZE`d (SQLite often runs
them as a `CO-ROUTINE` or flattens them into the query; flatql too passes the rows of one that is
alone in its `FROM` on one at a time), a compound query is one
`COMPOUND QUERY` (not SQLite's `MERGE`), and there are no `COVERING` indexes nor `BLOOM
FILTER`s. `id`s are numbered from 1 in order (SQLite's are addresses in its program).
Plain `EXPLAIN` (SQLite's program) is not supported.

### ALTER TABLE

```sql
ALTER TABLE orders RENAME COLUMN amount TO total;
ALTER TABLE orders RENAME TO sales;
ALTER TABLE sales ADD COLUMN status TEXT NOT NULL DEFAULT 'open';
ALTER TABLE sales DROP COLUMN note;
```

`ALTER TABLE` changes a declared table, its data file and the SQL that names it in one
statement, undone together by `ROLLBACK`; the messages are SQLite's (`alter.c`).

- `RENAME [COLUMN] a TO b`: every record's key `a` becomes `b` in the file (a CSV file's
  header), the rest of the file as it was. Views (of the table's database and `temp`),
  `CHECK`s and the expressions and `WHERE`s of indexes that name the column are rewritten
  where they name it, as SQLite does: `SELECT a FROM t` becomes `SELECT b FROM t`, a quoted
  name stays quoted. So are the bodies of [functions](#functions) and procedures (a
  parameter that the new name would hide becomes `f.x`) and `USING (a)` where every table it
  joins is this one. A name the table already has fails (`error in table t after rename:
  duplicate column name: b`).
- `RENAME TO name`: the data file takes the new name at the commit (`orders.json` to
  `sales.json`), as do the `PRIMARY KEY`'s and `UNIQUE`'s indexes; where SQL names the
  table (`FROM t`, `t.a`, `t.*`, `x IN t`, not an alias) it is rewritten. The name may not
  be another table's, view's or index's, nor a file's of the database (`there is already
  another table or index with this name: x`), nor start with `sqlite_`.
- `ADD [COLUMN]`: a column at the end, with a column's constraints but `PRIMARY KEY` and
  `UNIQUE` (`Cannot add a UNIQUE column`). Existing rows take its `DEFAULT`: a CSV file's
  lines get a field, a JSON or YAML file is left as it is (a missing key reads as the
  `DEFAULT`). On a table with rows the `DEFAULT` must be a value (a literal, signed or in
  parentheses: `Cannot add a column with non-constant default`), not `NULL` with `NOT
  NULL` (`Cannot add a NOT NULL column with default value NULL`), and pass its `CHECK`s
  (`CHECK constraint failed`).
- `DROP [COLUMN]`: every record loses its field (a CSV file its header's name and each
  line's field), and the column its own `CHECK`s and `REFERENCES`. Not a `PRIMARY KEY`'s
  or a single-column `UNIQUE`'s column (`cannot drop UNIQUE column: "u"`), nor the last
  one; a column an index, a table constraint, a `CHECK` or a view names fails (`error in
  index i after drop column: no such column: x`), but with `CASCADE` its views are
  dropped instead.
- `ADD [CONSTRAINT name] CHECK (expr)`: a table `CHECK` the rows must pass (`constraint
  failed`); its name may not be another constraint's of the table (`constraint c already
  exists`).
- `ADD [CONSTRAINT name] PRIMARY KEY (columns)` and `UNIQUE (columns)` (the standard's,
  PostgreSQL's; SQLite has neither): as `CREATE TABLE`'s, `ON CONFLICT` and deferral
  included. The rows must have the key (`UNIQUE constraint failed: t.a`), a `PRIMARY
  KEY`'s columns no `NULL` (`NOT NULL constraint failed: t.a`), and the table no other
  `PRIMARY KEY`. One on a single `INTEGER` column is the rowid's alias from then on: a
  `NULL` inserted takes the next integer.
- `ADD [CONSTRAINT name] FOREIGN KEY (columns) REFERENCES ...`: each row must have its
  parent row (`FOREIGN KEY constraint failed`) and the parent its key, unless the session
  does not check [foreign keys](#foreign-keys).
- `ADD PERIOD FOR p (s, e)` and `DROP PERIOD FOR p [CASCADE]`: [periods](#periods).
- `ADD PERIOD FOR SYSTEM_TIME (s, e) ADD COLUMN ... ADD COLUMN ...`, `DROP PERIOD FOR SYSTEM_TIME`,
  `ADD` and `DROP SYSTEM VERSIONING`: [system-versioned tables](#system-versioned-tables).
- `DROP CONSTRAINT name` drops the first `CHECK` or foreign key of that name (not a
  foreign key while deferred violations are counted: `cannot drop foreign key fk: deferred
  foreign key violations are pending`), else the `PRIMARY KEY` or `UNIQUE` of that name
  (one without a name goes by its index's, `flatql_autoindex_t_1`), else the constraint
  without a name that [`INFORMATION_SCHEMA`](metadata.md#information_schema) shows under
  that one (`t_pkey`, `t_c_check`, `t_x_fkey`). A key that another
  table's foreign key uses stays (`cannot drop constraint pk on table p because other
  objects depend on it`); `CASCADE` drops those foreign keys too, leaving their rows. The
  columns of a `PRIMARY KEY` dropped stay `NOT NULL`, as in PostgreSQL. A `WITHOUT ROWID`
  table and an `AUTOINCREMENT` column keep theirs. A named `NOT NULL` or `DEFAULT` is `no
  such constraint`: flatql does not record those names (SQLite drops the first's or
  refuses, `constraint may not be dropped`).
- `ALTER CONSTRAINT name [NOT] ENFORCED` (the standard's, PostgreSQL's): whether a `CHECK` or
  a foreign key is checked ([enforcement](#statements)). PostgreSQL's `ALTER CONSTRAINT ...
  DEFERRABLE` is `UNSUPPORTED`.
- `ALTER [COLUMN] c SET NOT NULL [ON CONFLICT alg]`: the rows may have no `NULL` there
  (`constraint failed`); `DROP NOT NULL` drops it (a `PRIMARY KEY`'s column stays NOT
  NULL).
- `ALTER [COLUMN] c SET DEFAULT expr` and `DROP DEFAULT` (PostgreSQL's): the `DEFAULT` of
  the rows inserted later. The expression is constant, as `CREATE TABLE`'s (`default value
  of column [c] is not constant`), and kept in parentheses unless it is a value. The rows
  keep their values: a JSON or YAML record without the key, which read as the old
  `DEFAULT`, gets the key with that value. Not a generated column's (`column "g" of
  relation "t" is a generated column`).
- `ALTER [COLUMN] c [SET DATA] TYPE type [COLLATE c] [USING expr]` (PostgreSQL's): every
  row's value is converted to the new type as a write converts it, without loss (`cannot
  store TEXT value in INTEGER column t.c`), or is `USING`'s value, computed from the row
  as it was (`ALTER TABLE t ALTER n TYPE REAL USING n / 100.0`; no subquery). The rows
  are then checked (`NOT NULL`, `CHECK`, `UNIQUE`) and the indexes made again, of the
  column's new collation but for one with another `COLLATE`; a generated column is
  computed again. Without `COLLATE` the column takes the new type's collation (a
  domain's own, else the default), as in the standard: write the old one again to keep
  it (`ALTER TABLE t ALTER c TYPE varchar(9) COLLATE nocase`). The column's `DEFAULT`
  must convert too (`default for column "c" cannot be cast automatically to type
  integer`). Refused as PostgreSQL refuses: a column a view names (`cannot alter type of
  a column used by a view or rule`; `*` counts), that a function's or a procedure's body does
  (`cannot alter type of a column used by a function or procedure`; an `INSERT` without a list of
  columns names all), that a trigger's `UPDATE OF` or `WHEN`
  names (`cannot alter type of a column used in a trigger definition`), that another
  generated column reads (`cannot alter type of a column used by a generated column`);
  `USING` on a generated column or a foreign table's. An `AUTOINCREMENT` column stays
  `INTEGER`. An identity column's sequence takes the new type, which must be an integer
  one.
- `ALTER [COLUMN] c DROP EXPRESSION [IF EXISTS]` (the standard's, PostgreSQL's): a
  `STORED` generated column becomes an ordinary one, keeping its values. A `VIRTUAL` one
  is refused (`ALTER TABLE / DROP EXPRESSION is not supported for virtual generated
  columns`), as is a column that is not generated (`IF EXISTS`: a notice).
- `ALTER [COLUMN] c ADD GENERATED ... AS IDENTITY`, `SET GENERATED ...`, `SET` a sequence
  option, `RESTART` and `DROP IDENTITY`: [identity columns](#identity-columns-and-serial).
- A view that does not work fails an `ALTER TABLE` of its database (`error in view v: no
  such column: x`), as does one the change would break (`error in view v after rename:
  ...`): with `SELECT b FROM (SELECT b FROM t)`, renaming `t.b` breaks the outer `b`. A
  rename says so of a function too (`error in function f after rename: ...`), and of a
  procedure's statement that worked before.
- A view (`view v may not be altered`), a system table and a table only inferred from its
  file cannot be altered; nor can the one table of a [database of one
  file](databases.md#one-file) be renamed.
- A format of an extension takes part through its `alter` hook
  ([Extensions](extensions.md#file-formats)); without one, renaming, adding or dropping a
  column of its table fails with `UNSUPPORTED`.

### VACUUM

```
VACUUM [db | [db.]table] [INTO 'path']
```

`VACUUM` writes the files of a database (`main` when none is named; `flatql` for the
system tables' files) or, flatql's addition, of one table anew in their canonical form,
comments kept ([Tables and files](tables-and-files.md#vacuum)); the commit writes them
as any change. A name that is a database is the database. `VACUUM INTO 'path'` writes a
copy of a database (its tables' files and its rows of the metadata, as the copy's
`main`; not its subdirectory databases) to a new directory, or to a new file with its
metadata in `.<file>.flatql/` beside it for a database of one file; `:memory:`'s is a
directory. The path is the process's, as SQLite's; one that is there fails (`output
file already exists`). `VACUUM INTO` works on a read-only handle; `VACUUM` does not. As
in SQLite, neither runs in a transaction (`cannot VACUUM from within a transaction`).

### Subqueries

```sql
SELECT name, (SELECT count(*) FROM orders o WHERE o.customer_id = c.id) FROM customers c
SELECT * FROM t WHERE x IN (SELECT y FROM u)        -- also (a, b) IN (SELECT ...), x IN u
SELECT * FROM t WHERE EXISTS (SELECT 1 FROM u WHERE u.k = t.k)
SELECT * FROM (SELECT k, count(*) AS n FROM u GROUP BY k) AS s WHERE n > 1
```

- A subquery may use the columns of the queries around it (a correlated subquery); it is
  then computed for each of their rows, else once per statement.
- `(SELECT ...)` is its first row's value, `NULL` without rows; it must have one column.
  `EXISTS` is 1 when there is a row; `UNIQUE (SELECT ...)` (the standard's) 1 unless
  two rows without a `NULL` are equal, `UNIQUE NULLS NOT DISTINCT (SELECT ...)` 1 unless
  any two are, `NULL`s equal. `x IN (SELECT ...)` is 1 when a row equals `x`,
  `NULL` when none does but one compared `NULL` (or `x` is `NULL`), else 0; it compares
  as `x = y` ([affinity and collation](#expressions)).
- `x > ALL (SELECT ...)`, `x = ANY (SELECT ...)`: the standard's quantified comparisons,
  [ANY, SOME and ALL](#any-some-and-all).
- A subquery in `FROM` is a table: its columns are the result names (`:1`, `:2`
  appended to a name seen before), with the affinity of their expression (a column's,
  a `CAST`'s; none for others) and collation.
- `x = (SELECT ...)` with a column of a `PRIMARY KEY` or `UNIQUE` index finds the row
  through it, as `x = constant` does; a correlated subquery does so for each outer row.
- A subquery of several columns is a [row](#rows), its first row (`NULL`s without one):
  `(a, b) = (SELECT x, y ...)`, `(SELECT x, y ...) < (1, 2)`, in `IS`, `BETWEEN`,
  `CASE`, `IS NULL` and `IN (SELECT ...)`, and a value elsewhere (SQLite and PostgreSQL have an
  error). It is computed once for each row it is compared in. Where a number is needed it is
  SQLite's error, `sub-select returns 2 columns - expected 1`.
- An aggregate that reads only an outer query's columns is that query's, as in SQLite:
  `SELECT (SELECT count(t.x) FROM u) FROM t` counts the rows of `t`, and `t`'s query is
  then an aggregate query (one row without `GROUP BY`). Of several outer queries it is
  the innermost whose columns it reads; one that reads a column of the subquery too, or
  no column, stays in the subquery. A window function always stays.
  - It is misused (SQLite's errors) in the outer query's `WHERE`, `ON`, `GROUP BY` and
    another aggregate's arguments, and in an `UPDATE`'s or `DELETE`'s subquery.
  - It is misused in the subquery's own `WHERE` unless the subquery is an aggregate
    query too.
  - In `RETURNING` it stays in the subquery.

### Compound queries

`UNION ALL` appends the rows; `UNION`, `INTERSECT` and `EXCEPT` remove equal rows and
give the rest sorted (as SQLite's temporary index does), each column compared with its
`SELECT`s' [collation](functions.md#collations); two declared ones that differ are an error, for
`UNION ALL` only when something compares the column. Every `SELECT` has the same number of
columns; the names are the first one's. `ORDER BY` and `LIMIT` come last and apply to
the whole; `ORDER BY` names a result column by number, alias or expression. Of equal
rows with different values (`1` and `1.0`; `'A'` and `'a'` under `NOCASE`), each side
keeps its first, and `UNION` the right side's, as SQLite does.

The operators apply left to right, as in SQLite: `a UNION b INTERSECT c` is `(a UNION b)
INTERSECT c`, where the standard (and PostgreSQL) binds `INTERSECT` first. `INTERSECT
ALL` and `EXCEPT ALL` are the standard's ([below](#intersect-all-and-except-all)).

`CORRESPONDING` (the standard's; SQLite and PostgreSQL have none) matches the columns by
name: `a UNION CORRESPONDING b` keeps the columns both have, in `a`'s order, and
`CORRESPONDING BY (x, y)` those, which both must have. A name twice on a side, or no
column in common, is an error.

A query in parentheses is an operand too (the standard's, PostgreSQL's; not SQLite's),
with its own `WITH`, `ORDER BY` and limits: `(SELECT ... ORDER BY x LIMIT 3) UNION ALL
(SELECT ...)`. It may also start a statement, follow `INSERT INTO t`, `CREATE VIEW ... AS`
and `CREATE TABLE ... AS`, stand in `FROM` (`((SELECT ...) UNION ...) AS s`) and in
`IN ((SELECT ...) UNION ...)`. It is `SELECT * FROM (query)`, so `a UNION (b INTERSECT
c)` gives the standard's grouping. In `FROM`, `((SELECT ...) t)` stays SQLite's
parenthesized join term.

### Common table expressions

```sql
WITH big AS (SELECT * FROM orders WHERE qty >= 5)
SELECT name FROM customers WHERE id IN (SELECT customer_id FROM big);

WITH RECURSIVE chain(name, level) AS (
  SELECT name, 0 FROM staff WHERE boss IS NULL
  UNION ALL
  SELECT s.name, level + 1 FROM staff s JOIN chain ON s.boss = chain.name
)
SELECT * FROM chain;
```

- A `WITH` clause names queries that the statement then reads as tables: a `SELECT`
  (also one in a subquery or a view's definition), or the queries of an `INSERT`,
  `UPDATE` or `DELETE` (never their target table). A CTE hides a table of its name; one
  without a database name is looked for in the innermost `WITH` first. Its query sees the
  CTEs of its own `WITH` (before and after it) and of those around, not those around a
  query reading it; a view sees none of the query reading it.
- A CTE read several times is computed once per statement. `MATERIALIZED` and `NOT
  MATERIALIZED` are accepted and change nothing.
- A CTE is recursive when it is a compound whose last `SELECT`s, joined by `UNION` or
  `UNION ALL`, each name it once in their `FROM` (`RECURSIVE` is optional, as in SQLite).
  The `SELECT`s before them run first and their rows go into a queue; each row taken from
  the queue is a row of the CTE, and the recursive `SELECT`s run with that one row as the
  CTE's table, their rows going into the queue. `UNION` never queues a row twice (so a
  walk of a graph with cycles ends), `UNION ALL` does. The CTE's `ORDER BY` decides which
  queued row comes next (otherwise first in, first out); its `LIMIT` and `OFFSET` count
  the CTE's rows.
- A recursion that never ends stops when the query reading it needs no more rows: `SELECT
  n FROM c WHERE n % 3 = 0 LIMIT 3` reads `c` one row at a time (in SQLite as well) as long
  as nothing sorts, groups, joins or removes duplicates of its rows.
- Errors as SQLite's: `circular reference: c` (a CTE reading itself outside a recursion),
  `multiple references to recursive table: c`, `multiple recursive references: c` (in a
  subquery of a recursive `SELECT`), `recursive aggregate queries not supported`, `table c
  has 2 values for 1 columns`, `duplicate WITH table name: c`.
- After a `WITH RECURSIVE` query's parentheses, the standard's (and PostgreSQL's) `SEARCH
  DEPTH | BREADTH FIRST BY columns SET s` adds a column `s` that orders the rows depth or
  breadth first (`ORDER BY s`), and `CYCLE columns SET m [TO v DEFAULT d] USING p` a column
  `m`, `d` (`FALSE`) for a row and `v` (`TRUE`) for one whose columns were seen on its
  path, which is not followed further, and `p`, that path. The query must be one `UNION
  [ALL]` of two `SELECT`s, the second without `*`. `s` and `p` are JSON values where
  PostgreSQL's are arrays: `p` an array of the rows' columns (`[[1],[2]]`), `s` `[depth, columns]`
  breadth first, and depth first a nested pair per row (`[[1],[[2],null]]`) that orders as
  PostgreSQL's array does.

### Window functions

```sql
SELECT name, dept, pay,
       rank() OVER (PARTITION BY dept ORDER BY pay DESC),
       sum(pay) OVER (ORDER BY start ROWS BETWEEN 2 PRECEDING AND CURRENT ROW),
       pay - lag(pay, 1, pay) OVER w
FROM staff
WINDOW w AS (ORDER BY start);
```

- A window function's value for a row is computed over the rows of its partition (the
  rows with its `PARTITION BY` values; all of them without one) after `WHERE`, `GROUP BY`
  and `HAVING`, before `DISTINCT`, `ORDER BY` and `LIMIT`. They may be in the result
  columns and `ORDER BY`, and their arguments may be aggregates of a grouped query (`rank()
  OVER (ORDER BY sum(pay))`).
- Rows with equal `ORDER BY` values are peers. The frame (the rows an aggregate sees) is
  `RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW` by default: up to the last peer, so
  without `ORDER BY` the whole partition. `ROWS` counts rows, `GROUPS` peer groups,
  `RANGE n PRECEDING` / `FOLLOWING` the values of the one `ORDER BY` term (numbers move
  by n; NULLs, text and blobs have only their peers). `EXCLUDE` leaves out the current
  row, its peers, or its peers but itself. Offsets are constants: non-negative integers
  (`ROWS`, `GROUPS`), non-negative numbers (`RANGE`).
- Every aggregate, built in or from an extension, may be a window function. The others
  are in [Functions](functions.md#window-functions). Over a frame that slides (`ROWS
  BETWEEN 5 PRECEDING AND CURRENT ROW`, a `RANGE` or `GROUPS` offset), an aggregate with
  an `inverse` (all built-in ones but `min` and `max`) adds the rows entering the frame
  and takes out those leaving it; the others are computed again over each frame. The
  result is the same either way.
- An aggregate of one argument may be `DISTINCT` (`count(DISTINCT x) OVER (...)`, the
  standard's, which SQLite and PostgreSQL refuse): each value counted once in the frame,
  computed again over each frame that does not only grow. Other window functions refuse
  it (`DISTINCT is not supported for window functions`).
- The arguments of an aggregate may read other rows of the partition with [`VALUE_OF(x AT
  CURRENT_ROW)` and `ROW_NUMBER(FRAME_ROW)`](functions.md#window-functions), the standard's.
- `WINDOW` names windows; `OVER name` uses one as it is, `OVER (name ...)` adds an `ORDER
  BY` (when it has none) and a frame (when it has none) to it.
- A window may have a row pattern, the standard's: the frame of a row is then the match that
  begins at it, and `m OVER w` a measure of it ([Row pattern recognition](#in-a-window)).
- Without `ORDER BY`, rows come in the order of the first window (its partitions and
  order), as in SQLite.
- Errors as SQLite's: `misuse of window function f()` (in `WHERE`, `GROUP BY`, `HAVING`,
  another window function's arguments, an aggregate's), `f() may not be used as a window
  function`, `no such window: w`, `cannot override ORDER BY clause of window: w`, `RANGE
  with offset PRECEDING/FOLLOWING requires one ORDER BY expression`, `frame starting offset
  must be a non-negative integer`, `cannot use window functions in recursive queries`.

### DEFAULT in VALUES and SET

```sql
INSERT INTO notes (title, created) VALUES ('later', DEFAULT);
UPDATE notes SET created = DEFAULT, (title, done) = ('again', DEFAULT) WHERE id = 3;
```

- `DEFAULT` as a whole item of an `INSERT`'s `VALUES` (MERGE's `INSERT VALUES` too) is
  the column's default, as for a column not named; as a `SET`'s value (`UPDATE`, `DO
  UPDATE`, MERGE's `UPDATE SET`), the column's default computed for each row (the
  standard's, PostgreSQL's; SQLite has neither). An identity column takes its next value.
- A generated column, or a `GENERATED ALWAYS` identity, may be given `DEFAULT` only: in
  every row of `VALUES`, and in `SET`, where a generated one is computed as always.
- Anywhere else `DEFAULT` is an error: `DEFAULT + 1` and `VALUES (DEFAULT) UNION ...` are
  syntax errors. A view's columns have no default: `NULL` for its `INSTEAD OF` triggers.

### RETURNING

```sql
INSERT INTO notes (title) VALUES ('write docs') RETURNING id, created;
UPDATE notes SET done = TRUE WHERE id < 3 RETURNING *;
DELETE FROM notes WHERE done RETURNING id, title;
```

- `INSERT`, `UPDATE` and `DELETE` return a row for each row they change: an inserted or
  updated row as it was stored (its defaults, its id, its values converted to the columns'
  types), a deleted row as it was. The columns are a `SELECT`'s over the table, named as a
  `SELECT`'s; `*` is the table's columns.
- The rows are given once every change is done; a statement that fails returns none and
  changes nothing.
- The expressions see the target table under its own name only (not its `AS` alias, as in
  SQLite). A subquery in them sees the table as the change of each row left it: an
  `UPDATE ... RETURNING (SELECT sum(n) FROM t)` gives a running value, as in SQLite.
- Errors as SQLite's: `misuse of aggregate function count()`, `misuse of window function
  f()`, `RETURNING may not use "TABLE.*" wildcards`.

### A change in FROM

```sql
SELECT id, total FROM FINAL TABLE (INSERT INTO orders (total) VALUES (30), (12)) AS n;
INSERT INTO archive SELECT * FROM OLD TABLE (DELETE FROM orders WHERE total < 20) AS o;
```

`NEW TABLE`, `FINAL TABLE` and `OLD TABLE` of an `INSERT`, `UPDATE`, `DELETE` or `MERGE` (the
standard's T495; PostgreSQL has none) are the rows it changed, with the target's columns:
the new rows, as `RETURNING` gives them, or the old ones, as they were. `INSERT` has no old
rows and `DELETE` no new ones (`OLD TABLE of INSERT has no rows`); a `MERGE`'s new rows are
those it inserted and updated, its old ones those it updated and deleted.

- The change runs once, whatever the query reads of it, before the query, which sees every
  table as changed. They are one statement: an error of the query undoes the change.
  `changes()` is then the change's count.
- `FINAL TABLE` promises that the rows are the table's when the change ends: the statement
  fails (27000) when a trigger or a foreign key's action writes the table again (`FINAL
  TABLE of t: a trigger or a foreign key's action changed the table again`), and so does one
  of a view with an `INSTEAD OF` trigger. `NEW TABLE` does not check.
- It stands alone in a `FROM`, without joins, of the statement's own query (a `SELECT`, or
  the one an `INSERT` reads), of a subquery that is alone there, or of a query of its `WITH`
  clause: several there run in their order, and are joined by name (`WITH gone AS (SELECT *
  FROM OLD TABLE (...)) SELECT ... FROM gone JOIN ...`). A view, a function, a trigger, a
  cursor and an expression's subquery take none, nor do the sides of a `UNION`.
- The change is written without `WITH` and `RETURNING`; it sees the `WITH` clauses around it.
  Their queries run in their order, each once: one before the change sees the tables as they
  were, wherever it is read, one after it sees them as changed.

### Conflicts and UPSERT

```sql
INSERT OR IGNORE INTO tags (name) VALUES ('urgent'), ('later');
REPLACE INTO settings (key, value) VALUES ('theme', 'dark');
INSERT INTO counts (word, n) VALUES ('flat', 1)
  ON CONFLICT (word) DO UPDATE SET n = n + excluded.n;
```

- A row that breaks a constraint is resolved by the statement's algorithm, as in SQLite:
  `ABORT` (the default) undoes the statement; `FAIL` stops it, keeping what it did
  before (its earlier rows, and what its triggers did for the failing one);
  `IGNORE` leaves the row out (or, in an `UPDATE`, unchanged) and goes on; `REPLACE`
  deletes the rows in the way of a `UNIQUE` or `PRIMARY KEY` and puts a `NOT NULL`
  column's `DEFAULT` for a `NULL` (without one, and for `CHECK`, it is `ABORT`);
  `ROLLBACK` rolls back the transaction (`BEGIN` or `SAVEPOINT`) and ends it, and is
  `ABORT` outside one and in `db:transaction()`. A value its column's type refuses is
  not a constraint: always an error.
- A statement that names no algorithm (`INSERT`, `UPDATE`) takes each constraint's: the
  `ON CONFLICT` of its `NOT NULL`, `PRIMARY KEY` or `UNIQUE`, else `ABORT`. One that names
  it (`INSERT OR ...`, `REPLACE INTO`, `UPDATE OR ...`) overrides them all. A `CHECK`'s
  `ON CONFLICT` is accepted and does nothing, as in SQLite (insert.c:2102). The
  constraints are recorded with theirs ([metadata](metadata.md)).
- The constraints are checked in SQLite's order: `NOT NULL`, `CHECK`, the `INTEGER
  PRIMARY KEY`, then the `UNIQUE` constraints and other `PRIMARY KEY`s, the last
  declared first (a `PRIMARY KEY` declared after a `UNIQUE` is checked after it,
  where SQLite checks it first), those whose own algorithm is `REPLACE` after the others;
  the `INTEGER PRIMARY KEY`'s own `REPLACE` goes last when the table has other indexes
  (insert.c:2329). A row `REPLACE` puts in takes the place of the row whose `INTEGER
  PRIMARY KEY` it has, in the table and in its file.
- `ON CONFLICT (columns)` names a `PRIMARY KEY` or `UNIQUE` constraint, or a `UNIQUE`
  index (its terms in any order; a `COLLATE` must be the index's); its `WHERE` must be a
  partial index's to name it. A conflict with that constraint does nothing, or
  updates the row in the way: in `DO UPDATE`, a column's name is the row in the way (by
  the table's alias when it has one), `excluded.column` the row proposed. A row
  `DO UPDATE ... WHERE` leaves is neither inserted nor updated. Several clauses are
  tried in order, the first for the constraint applies; one without columns, last,
  applies to every constraint. Other constraints keep the statement's algorithm; `DO
  UPDATE`'s own are `ABORT`'s.
- `RETURNING` gives the rows inserted and updated. Because `ON` after a `FROM` table is
  a join's, `INSERT ... SELECT ... FROM t ON CONFLICT` needs a `WHERE` (`WHERE true`), as
  in SQLite.
- Errors as SQLite's: `ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE
  constraint` (`2nd ON CONFLICT ...` when there are several).

### Triggers

A trigger runs its statements for each row an `INSERT`, `UPDATE` or `DELETE` of its
table writes: `BEFORE` the write or `AFTER` it, when its `WHEN` holds. `NEW.column` is
the row written (`INSERT`, `UPDATE`), `OLD.column` the row as it was (`UPDATE`,
`DELETE`). `UPDATE OF a, b` fires only for an `UPDATE` that sets `a` or `b`.

A trigger has one of two forms, told by its body: `BEGIN ... END` is SQLite's, described
first; a single statement or `BEGIN ATOMIC ... END` is [the standard's](#the-standards-triggers).

```sql
CREATE TRIGGER keep_history AFTER UPDATE OF balance ON accounts
WHEN new.balance <> old.balance
BEGIN
  INSERT INTO history VALUES (new.id, new.balance - old.balance);
END;
```

- Its statements are `SELECT` (its rows are not kept), `INSERT`, `UPDATE` and `DELETE`,
  as SQLite allows them there: their table is named without a database, with no `WITH`
  before them, no `DEFAULT VALUES`, `RETURNING`, `INDEXED BY`, `ORDER BY` or `LIMIT`, and
  no parameters. A trigger reads and writes the tables of its own database (`trigger t
  cannot reference objects in database aux`); a `TEMP` one any database's. Its names are
  checked when a statement that may fire it runs, before it writes a row, as SQLite's
  (`no such column: old.a`).
- `RAISE(IGNORE)` leaves the row: the statement that fired the trigger goes on with the
  next one, keeping what the trigger did before. `RAISE(ABORT, message)`, `RAISE(FAIL,
  message)` and `RAISE(ROLLBACK, message)` fail with the message as a constraint does
  under that algorithm ([Conflicts](#conflicts-and-upsert)). `RAISE` elsewhere is an
  error.
- Triggers of a table fire in the order SQLite's do: `TEMP` ones first, then the latest
  made first (then the standard's form). A `BEFORE INSERT` sees `NEW` of an `INTEGER
  PRIMARY KEY` not given as -1; a `BEFORE UPDATE` that changes its row has the statement's
  update keep its changes to the columns the statement does not set; a row a trigger
  deleted is not updated or deleted again.
- A statement's `OR` algorithm (`INSERT OR REPLACE`) is its triggers' statements' too.
  An upsert's `DO UPDATE` fires `UPDATE` triggers. The rows `REPLACE` deletes fire
  `DELETE` triggers only with `PRAGMA recursive_triggers = on`; the row is then checked
  again against every `UNIQUE` (a conflict now is `ABORT`'s), and while an `UPDATE`'s
  `REPLACE` of a `UNIQUE` (not the `INTEGER PRIMARY KEY`) runs them, a statement of
  theirs that writes the table fails (`constraint failed`), as in SQLite.
- A trigger does not fire within itself unless `PRAGMA recursive_triggers = on` (for the
  session, off at first, as in SQLite); triggers nest up to 1000 deep (`triggers nested
  too deep`).
- `DROP TABLE` drops a table's triggers, and is refused while another table's trigger names it
  ([Views](#views); `CASCADE` drops that trigger); `ALTER TABLE ... RENAME` rewrites the triggers
  that name the table or the column, and `DROP COLUMN` of a column a trigger names fails
  (`error in trigger t after drop column: no such column: new.b`). A trigger is a row of
  [`flatql.tables`](metadata.md) of type `trigger`; its name is not a table's.
- A view is written through its `INSTEAD OF INSERT`, `UPDATE [OF columns]` or `DELETE`
  triggers: they fire for each row the statement would write (an `INSERT`'s rows, the
  view's rows an `UPDATE` or `DELETE` picks), `NEW` and `OLD` rows of the view's columns,
  and the statement itself writes nothing (its changes are 0, as SQLite's; `RETURNING`
  gives `NEW`, `OLD` for a `DELETE`). A view takes no `BEFORE` or `AFTER` trigger, a
  table no `INSTEAD OF` one, and an upsert of a view fails (`cannot UPSERT a view`).

```sql
CREATE VIEW priced AS SELECT id, cents / 100.0 AS price FROM items;
CREATE TRIGGER priced_update INSTEAD OF UPDATE OF price ON priced
BEGIN
  UPDATE items SET cents = round(new.price * 100) WHERE id = old.id;
END;
```

#### The standard's triggers

```sql
CREATE TRIGGER keep_changes AFTER UPDATE OF balance ON accounts
REFERENCING OLD ROW AS o NEW ROW AS n
FOR EACH ROW WHEN (n.balance <> o.balance)
INSERT INTO history VALUES (n.id, n.balance - o.balance);
```

A trigger whose body is one statement, or `BEGIN ATOMIC statement; ... END` (ISO/IEC
9075-2, features T200 and T211 to T218 but the `TRIGGER` privilege). What differs from
SQLite's form:

- Without `FOR EACH ROW` it is `FOR EACH STATEMENT`: it fires once for a statement, before it
  writes its first row or after it has written all, also when there is none.
- They fire in the order they were made, the first first (PostgreSQL's fire in the order
  of their names), `TEMP` ones before the others. Where a table has triggers of both forms,
  SQLite's fire first.
- An `AFTER` one fires when the statement has written all its rows (what a foreign key's
  action wrote among them): one trigger for each of its rows, then the next trigger. It
  sees the table as the statement left it, and as the triggers before it did. `BEFORE` and
  `INSTEAD OF` ones fire row by row, as SQLite's.
- `REFERENCING` names the rows; `OLD` and `NEW` are the names it does not change (the
  standard has none without it). `OLD` is not for `INSERT`, nor `NEW` for `DELETE`. A table
  of the body's statement with the same name or alias hides them.
- The body has `SELECT` (its rows are not kept), `INSERT`, `UPDATE`, `DELETE`, `MERGE` and
  `CALL`, with a `WITH` before them if need be, as a [procedure's](#functions); no
  `RETURNING`, and no `ORDER BY` or `LIMIT` of an `UPDATE` or a `DELETE`. Its tables are its
  own database's. `RAISE` works as in SQLite's; an `AFTER` trigger's `RAISE(IGNORE)` only
  ends that trigger for that row.
- One fires within itself, whatever `PRAGMA recursive_triggers` says, up to 1000 deep.
- The firing statement's `OR` algorithm is not its statements'. A statement that fails under
  `FAIL` keeps the rows before the failure, and they fire their `AFTER` triggers.
- A `BEFORE INSERT` sees `NEW` of an `INTEGER PRIMARY KEY` not given as `NULL`.
- An `INSTEAD OF` one takes neither `WHEN` nor `UPDATE OF`, as in PostgreSQL.

The rows a statement wrote, all together, are the transition tables: `OLD TABLE` as they
were (`UPDATE`, `DELETE`), `NEW TABLE` as they are (`INSERT`, `UPDATE`). An `AFTER`
trigger of either kind names them in `REFERENCING`, and its `WHEN` and body read them:

```sql
CREATE TRIGGER daily AFTER INSERT ON sales
REFERENCING NEW TABLE AS added
INSERT INTO totals SELECT day, sum(amount) FROM added GROUP BY day;
```

- They have the table's columns and are read only. A database's table of the same name is
  hidden; a procedure the body calls does not see them. A foreign table's trigger has none.
- With `UPDATE OF columns` they are the rows of the updates that set one of the columns
  (PostgreSQL refuses the two together).
- An `INSERT ... ON CONFLICT DO UPDATE` fires the statement triggers of `INSERT` and of
  `UPDATE`, a `MERGE` those of each action it names, whether or not a row took it; the
  tables have the rows that did.
- A foreign key's action fires the child table's too, once for the statement that caused it.
- The rows `REPLACE` deletes fire no statement trigger, and `TRUNCATE` no trigger at all.
- A `BEFORE` statement trigger fires after the statement has picked its rows and computed an
  `INSERT`'s (PostgreSQL's fires first): a row it deletes is not written, one it adds is not
  picked.
- A view has no statement trigger.

## Expressions

Literals (`42`, `0x2A`, `0o52`, `0b101010`, `1_000`, `0x_FF`, `1.5` ([exact](#exact-decimals)),
`1.5e3` (a REAL), `'text'`, `N'text'`, `x'00FF'`, `NULL`, `TRUE`, `FALSE`, `UNKNOWN`),
parameters (`?`, `?N`, `:a`, `@a`, `$a`), columns (`col`, `table.col`, `db.table.col`),
`+ - * / %`, `||`, `& | ~ << >>`, `= == != <> < <= > >=`, `IS [NOT] [DISTINCT FROM]`,
`IS [NOT] NULL | TRUE | FALSE | UNKNOWN`, [`IS [NOT] JSON`](#is-json), `ISNULL`,
`NOTNULL`, `NOT NULL`, `[NOT] BETWEEN [SYMMETRIC | ASYMMETRIC]`,
`[NOT] IN (list | SELECT ... | table)`, `[NOT] EXISTS (SELECT ...)`, `(SELECT ...)`,
`[NOT] LIKE ... [ESCAPE c]`, `[NOT] GLOB`, `[NOT] SIMILAR TO ... [ESCAPE c]`
([below](#string-forms-and-similar-to)), `[NOT] LIKE_REGEX ... [FLAG f]`
([regular expressions](#regular-expressions)), `(s1, e1) OVERLAPS (s2, e2)`, `NOT`, `AND`, `OR`,
`COLLATE`, `CASE`, `CAST`, row values,
`CURRENT_DATE`, `CURRENT_TIME [(p)]`, `CURRENT_TIMESTAMP [(p)]` (the statement's time, see
[dates and times](functions.md#dates-and-times)), calls of the
[functions](functions.md), and in a trigger `NEW.column`, `OLD.column` and `RAISE(...)`
([Triggers](#triggers)). Precedence is SQLite's.

```sql
CASE x WHEN 1 THEN 'one' WHEN 2 THEN 'two' ELSE 'many' END  -- x = 1, then x = 2
CASE WHEN qty > 10 THEN 'bulk' END                          -- NULL when no WHEN holds
CASE qty WHEN < 10 THEN 'few' WHEN 10, 20 THEN 'round' END  -- qty < 10; qty = 10 OR qty = 20
x BETWEEN SYMMETRIC 10 AND 1                                -- either order of the bounds
CAST(price AS INTEGER)                                      -- 3.9 -> 3, '12abc' an error
(year, month) >= (2026, 6)                                  -- row values
ROW(a, b) = ROW(1, 2)                                       -- the same, ROW(x) of one too
(a, b) IN ((1, 2), (3, 4))
group_concat(name, ', ' ORDER BY name)                      -- an aggregate's ORDER BY
percentile_cont(0.5) WITHIN GROUP (ORDER BY pay)            -- percentile_cont(pay, 0.5)
```

- `0o` (octal) and `0b` (binary) literals, a `_` after the prefix (`0x_FF`), `N'...'`
  (the same as `'...'`), `U&'...'` and `U&"..."` and nested `/* /* */ */` comments are
  the standard's, as in PostgreSQL; SQLite has none of them, and ends a comment at its
  first `*/`. In `U&'d\0061t'` a `\` and 4 hex digits, or `\+` and 6, is that character
  (`\\` a `\`); `UESCAPE '!'` after it makes `!` the escape.
- A string may be written in parts, each on a line of its own, comments between them allowed
  (the standard's, PostgreSQL's): `'abc'`, a line break and `'def'` are `'abcdef'`, and
  `x'0a'` and `'0b'` so are `x'0a0b'`. On one line, `SELECT 'a' 'b'` names the column `b`, as
  SQLite reads it on any lines, and `x'0a' '0b'` is a syntax error. `x'0a 0b'` may have
  spaces (the standard's).
- `NULL` is unknown: comparisons with it are `NULL`, `AND` / `OR` are three-valued, `IS`
  compares `NULL` as a value.
- A simple `CASE`'s `WHEN` takes a list, each an expression (`x = it`) or a predicate's
  rest (`< 3`, `IS NULL`, `[NOT] IN (...)`, `BETWEEN ...`, `LIKE ...`): the standard's
  extended `CASE`, which SQLite and PostgreSQL lack. Then the operand is computed for each
  (the searched `CASE` it equals); with plain `WHEN`s, once.
- `(s1, e1) OVERLAPS (s2, e2)`: whether two periods overlap, each a start and an end or a
  start and an interval, as PostgreSQL's (a period's ends in either order; a `NULL` end
  makes it `NULL` unless the other ends decide).
- `PERIOD (s1, e1) OVERLAPS PERIOD (s2, e2)` and the other
  [period predicates](#period-predicates), on dates and timestamps.
- A row value `IS NULL` when every element is `NULL`, and `IS NOT NULL` when none is (the
  standard's; SQLite has neither): `(1, NULL)` is neither, so `NOT ((1, NULL) IS NULL)`
  is not `(1, NULL) IS NOT NULL`.
- Comparisons convert as SQLite's: a column of a numeric type compared with text that is
  a number compares numbers (`qty = '3'`), a `TEXT` column compared with a number
  compares text. Values of different kinds order as `NULL` < numbers < text < blobs.
- Collations: `BINARY` (bytes, the default), `NOCASE` (ASCII letters without case),
  `RTRIM` (trailing spaces ignored), from `COLLATE` or the column's declaration, whichever side
  it is on; two sides with different ones are [an error](functions.md#collations). `SET COLLATION`
  sets one for all of a session's comparisons, and `CREATE COLLATION` makes
  [your own](functions.md#your-own-collations).
- `x IS [NOT] [NFC | NFD | NFKC | NFKD] NORMALIZED` is whether a text is in that normal form of
  Unicode (`NFC` when none is written), and `NORMALIZE(x, NFC)` brings it there. An `é` of one
  character and one of an `e` and an accent look the same but are not equal: a
  `CHECK (name IS NORMALIZED)` keeps the second out.
- `"name"` is a column, or a string when no column has that name (SQLite's default);
  `'text'` is always a string. `TRUE` and `FALSE` are booleans, and `UNKNOWN` the
  boolean `NULL`, unless a column has that name.
- Names of tables, columns and functions are case-insensitive (for ASCII letters).
- `CASE x WHEN y` compares as `x = y` does, with its conversions and collation.
- `CAST` to a number takes text that is a number, all of it but spaces around it; other
  text is an error, as in the standard (`invalid input syntax for type integer: "12abc"`).
  To `INTEGER` it cuts the fraction (`3.9` and `'3.9'` are 3), and fails beyond ±(2⁵³−1)
  (`integer out of range`); to `DECIMAL(p, s)` it rounds (`CAST(2.345 AS DECIMAL(5, 2))` is
  2.35), and fails beyond the precision (`numeric field overflow`); to
  `BOOLEAN` it takes `'true'`, `'false'` (any case) and numbers (0 is false); to `TEXT` and
  `BLOB` it gives the text. JSON's `null` is `NULL`. The type name decides as in a column
  (`CAST(x AS VARCHAR(5))` is `TEXT` of at most 5 characters; to `ANY` and
  unknown names it gives an INTEGER when the text is one, else a REAL). A `CAST` keeps its
  operand's collation, but one to `CHAR(n)` compares without the spaces at the end.
- `/` and `%` by zero are an error (`division by zero`), also for REALs, and for a `%` of REALs
  whose divisor's integer part is 0 (`5 % 5e-1`); with a `NULL` operand they are `NULL`. `x /
  NULLIF(y, 0)` gives `NULL` instead. The same holds for [math
  functions](functions.md#math-functions) outside their domain (`sqrt(-1)`).
- An error of a part that is not computed is none: a `CASE` computes the branch it takes,
  `COALESCE` and `IFNULL` stop at the first value, `AND` and `OR` at the first operand that
  decides (`y <> 0 AND x / y > 2`). A view's columns are all computed, asked for or not.
- Row values compare element by element: `=` is every pair equal, `<` decides by the
  first pair that differs (`NULL` when that pair has a `NULL`), `IS` takes `NULL` as a
  value. They go in comparisons, `IN`, `BETWEEN` and `CASE x WHEN`, with the same number
  of elements on each side. A subquery of several columns is one ([Subqueries](#subqueries)), and
  so is any expression that gives a [row](#rows).

### Period predicates

`PERIOD (a, b)` is the time from `a` up to `b`, `b` not in it: two dates, or two timestamps of one
type; `p` or `t.p` is the [period of a table](#periods). PostgreSQL and SQLite have no such
predicates (the standard's T502).

```sql
SELECT PERIOD (DATE '2024-01-01', DATE '2024-02-01') CONTAINS DATE '2024-01-15';           -- 1
SELECT PERIOD (DATE '2024-01-01', DATE '2024-02-01')
  OVERLAPS PERIOD (DATE '2024-02-01', DATE '2024-03-01');                                  -- 0
SELECT PERIOD (DATE '2024-01-01', DATE '2024-02-01')
  IMMEDIATELY PRECEDES PERIOD (DATE '2024-02-01', DATE '2024-03-01');                      -- 1
```

| Predicate | True when |
|---|---|
| `p OVERLAPS q` | they have a time in common |
| `p EQUALS q` | they start and end alike |
| `p CONTAINS q`, `p CONTAINS t` | all of `q` is in `p`; the date or timestamp `t` is |
| `p PRECEDES q`, `p SUCCEEDS q` | `p` ends when `q` starts, or before; starts when it ends, or after |
| `p IMMEDIATELY PRECEDES q`, `p IMMEDIATELY SUCCEEDS q` | `p` ends just when `q` starts; starts just when it ends |

- A `NULL` start, end or time makes the predicate `NULL`; else a period that does not start before
  it ends is an error (`22020`).
- A date beside a timestamp is its midnight, in the session's time zone.
- A table's period is read where its columns can be, `NEW.p` and `OLD.p` in a trigger too: not
  through a view or a subquery, which have columns only.
- None of the words is reserved: without a predicate after it, `PERIOD (a, b)` calls a function of
  that name.

## Types

A column's declared type decides what it stores, for every table: values are converted
when nothing is lost and refused otherwise, as in SQLite's `STRICT` tables (`STRICT` is
accepted and changes nothing).

| Declared type | Stores | Converts | Refuses |
|---|---|---|---|
| contains `INT` | INTEGER | `'12'`, `3.0`, booleans | `'abc'`, `1.5`, blobs |
| contains `CHAR`, `CLOB`, `TEXT` | TEXT | numbers, booleans to their text | blobs |
| contains `BLOB`; `BINARY`, `VARBINARY`, `BINARY VARYING`, `BINARY LARGE OBJECT` | BLOB | — | anything else |
| contains `REAL`, `FLOA`, `DOUB` | REAL | integers, numeric text, booleans | other text |
| `DECIMAL`, `DEC`, `NUMERIC`, with `(p, s)` or without ([below](#exact-decimals)) | DECIMAL | integers, REALs, numeric text, booleans | other text, too many digits before the point |
| `DECFLOAT`, `DECFLOAT(16)`, `DECFLOAT(34)` ([below](#decimal-floating-point)) | DECFLOAT | integers, decimals, REALs, numeric text, booleans | other text, a number beyond its exponents |
| `BOOLEAN`, `BOOL` | BOOLEAN | `1` / `0`, `'true'` / `'false'` | other values |
| `JSON`, `JSONB` | JSON | text that is JSON, numbers, booleans | other text, blobs; with a length (`JSON(100)`), a longer text |
| `XML`, `XML(DOCUMENT)`, `XML(SEQUENCE)` ... | [XML](#xml) | text that is well-formed XML | other text, anything else |
| `DATE`, `TIME`, `TIMETZ`, `TIMESTAMP`, `TIMESTAMPTZ`, `INTERVAL` ([Dates and times](#dates-and-times)) | a date, time, ... | text it reads as one; a date to a timestamp, a timestamp to `TIMESTAMPTZ` and back | other text, numbers, other kinds |
| `ANY` or none | anything, as it is | — | — |
| a data type of an enabled extension (`semver`, `decimal(10, 2)`) | its storage type | as its storage type, then its `input` | what its `input` refuses |
| a [domain](#domains)'s name (`posint`) | its base type's values | as its base type | what its base type or its constraints refuse |
| any other name (SQLite's `DATETIME`) | INTEGER or REAL | numeric text | other text |

A type's length and range are checked when a value is written:

- `VARCHAR(n)` and `CLOB(n)` (`CHARACTER VARYING`, `NVARCHAR`, `CHARACTER LARGE OBJECT`, ...)
  hold n characters. A longer text is an error (`value too long for type character
  varying(3)`), unless it only has spaces too many, which are cut. `JSON(n)` holds n
  characters.
- `VARBINARY(n)` (`BINARY VARYING`) and `BLOB(n)` hold n bytes; of a longer blob only zero
  bytes at its end are cut. `BINARY(n)` (`BINARY` is `BINARY(1)`) fills a shorter one with zero
  bytes, which count in comparisons, unlike `CHAR(n)`'s spaces: `x'0a'` stored in a `BINARY(2)`
  equals `x'0a00'`, not `x'0a'`.
- `VARCHAR(20 OCTETS)`, `CHAR(5 OCTETS)`, `CLOB(100 OCTETS)` count bytes of UTF-8, or of the
  [character set](#character-sets) the type names;
  `CHARACTERS`, the default, may be written too. A `CAST` that cuts keeps whole characters.
- The length of a `BLOB` or `CLOB` may have a multiplier: `BLOB(16K)`, `CLOB(2M OCTETS)`; K is
  1024, and M, G, T and P are each 1024 times the one before.
- `CHAR(n)` (`CHARACTER`, `NCHAR`; `CHAR` is `CHAR(1)`) pads a shorter text with spaces, and
  they are part of the value: `length(c)` is n, `c || '|'` is `'ab  |'`, and a `LIKE` sees
  them (write `rtrim(c)` without them). Comparisons, `GROUP BY`, `UNIQUE` and joins do not:
  `c = 'ab'` finds it, as with [`RTRIM`](functions.md#collations), unless the column declares
  another collation.
- `SMALLINT` (`INT2`) holds −32768 to 32767 (`smallint out of range`); the other integer types
  hold any [integer](#where-flatql-differs-from-sqlite).
- A length of 0, a precision out of range (`DECIMAL(0)`, `FLOAT(54)`) or a `DECFLOAT(20)` is an
  error where a column, a domain or a distinct type is declared (`22023`). A table made before
  0.13.0 with one still opens.
- A `CAST` cuts a text or a blob to its length without an error, and pads for `CHAR(n)` and
  `BINARY(n)`. The
  text of a number, a date or a boolean is not cut but an error, as in the standard
  (`CAST(12345 AS VARCHAR(2))`; PostgreSQL gives `'12'`), and so is a number beyond
  `SMALLINT`.
- The arguments and results of functions and procedures, and domains, are checked as columns.
- Only what is written is checked. A file's values are read as they are (longer ones, and
  `CHAR(n)`'s and `BINARY(n)`'s without what fills them), and an
  `UPDATE` of other columns keeps them; `PRAGMA integrity_check` lists them. `ALTER COLUMN ...
  TYPE` checks every row of its column. Foreign tables' values are not checked when read.

Other names with a length (`TEXT(5)`, `TINYINT`) hold what the table says.

### Character sets

A character type may say of which characters its values are made (the standard's F461):

```sql
CREATE TABLE labels (code VARCHAR(5) CHARACTER SET latin1, note TEXT CHARACTER SET utf8);
INSERT INTO labels VALUES ('né', '中');
INSERT INTO labels (code) VALUES ('中');
-- error: character U+4E2D is not in the character set LATIN1
SELECT CAST('né' AS VARCHAR(5) CHARACTER SET graphic_irv);
-- error: character U+00E9 is not in the character set GRAPHIC_IRV
SELECT _latin1'né', _latin1'né' = code FROM labels;      -- né, 1
SELECT OCTET_LENGTH(code), OCTET_LENGTH(note) FROM labels;   -- 2, 3
```

| Character set | Characters |
|---|---|
| `UTF8`, `UTF16`, `UTF32`, `SQL_TEXT`, `SQL_IDENTIFIER` | Unicode's, all of them |
| `ISO8BIT`, or `ASCII_FULL` | U+0001 to U+00FF |
| `LATIN1` | U+0020 to U+007E and U+00A0 to U+00FF: no line feed, which is `ISO8BIT`'s |
| `GRAPHIC_IRV`, or `ASCII_GRAPHIC` | U+0020 to U+007E |
| `SQL_CHARACTER` | the 88 SQL is written with: letters and digits of ASCII, space, `"%&'()*+,-./:;<=>?[]^_\|{}` |

- It stands after the length and before `ARRAY`, `COLLATE` and the constraints, wherever a type
  does: columns, domains, distinct types, fields, `CAST`, `RETURNING`, parameters and results.
  Its name is taken in any case, with the schema it is in (`flatql.latin1`) or without. `NCHAR`
  and `NATIONAL CHARACTER` take none: they are Unicode's, as are types that name none.
- A string has one with `_` and its name before the quote, nothing between: `_latin1'né'`,
  `_flatql.latin1'né'`, `_latin1U&'n\00e9'`. With a space, `_latin1 'né'` is a column named
  `_latin1` and its alias, as in PostgreSQL and SQLite. A string without one is of the character
  set `SET NAMES 'latin1'` gave (`2C000` for a name there is not), Unicode's before; `N'...'` is
  Unicode's always. `SET NAMES` is for the statements given, prepared ones too: what a view, a
  routine or another object says is Unicode's, whatever the session's is when it is made.
- Files are UTF-8 with every character set: it says what a value may have, not how it is stored.
  It is looked at as a [length](#types) is, when a value is written (`22021`) and by a `CAST`,
  after that has cut it; `PRAGMA integrity_check` lists what a file has besides.
- Where bytes are counted they are those of the character set: `OCTET_LENGTH`, [`USING
  OCTETS`](functions.md#places-in-characters-or-bytes) and a length in `OCTETS`. A character has
  one in `LATIN1`, `ISO8BIT`, `GRAPHIC_IRV` and `SQL_CHARACTER`, two in `UTF16` (four beyond
  U+FFFF), four in `UTF32`, and one to four, UTF-8's, in the others and without a character set.
- An expression is of the character set of the column, `CAST`, string, parameter or function result
  it is; `upper`, `trim`, `substring` and the like keep their first argument's; `CASE`, `COALESCE`,
  `||` and `UNION` have one when all their values do, else Unicode's: `OCTET_LENGTH(code || 'é')` of
  a `latin1` column counts UTF-8, `OCTET_LENGTH(code || _latin1'é')` does not.
- Texts of different character sets compare, by code points unless a collation says otherwise,
  and `||` joins them; the standard leaves that to the implementation.
- `CREATE TABLE ... AS` and `LIKE` and views keep it; of [one of your
  own](#character-sets-of-your-own) `AS` takes the built-in one it is made from, and `LIKE` too
  from another directory. It is no part of a routine's [signature](#overloading): two functions do
  not differ by it only.

PostgreSQL has one encoding for a database, and SQLite `PRAGMA encoding`; neither has the clause,
nor strings with a character set.

### Character sets of your own

`CREATE CHARACTER SET` (the standard's F451) gives one there is another name, and may give its texts
a [collation](functions.md#collations):

```sql
CREATE CHARACTER SET label AS GET latin1 COLLATE nocase;
CREATE TABLE parts (code VARCHAR(5) CHARACTER SET label, note TEXT CHARACTER SET label ARRAY);
INSERT INTO parts VALUES ('Bolt', ARRAY['né']);
SELECT code = 'bolt', _label'A' = 'a', OCTET_LENGTH(code) FROM parts;   -- 1, 1, 4
DROP CHARACTER SET label;
-- error: cannot drop character set label because other objects depend on it
```

- It has the characters and the octets of the one it is made from, which may be one of your own too.
  A `COLLATE` where a column is declared, or in an expression, goes before its collation.
- It stands wherever a built-in one does: in types, before strings, in `SET NAMES`, `SET COLLATION
  ... FOR` and `CREATE COLLATION ... FOR`. Its name is looked for as a [collation's
  is](functions.md#your-own-collations), `db.name` says which; a built-in name cannot be taken.
- `CREATE SCHEMA app DEFAULT CHARACTER SET label` makes it that of the character types which the
  columns, domains, distinct types and attributes made in the database are declared with, when they
  name none: it is written into their types. `NCHAR` is Unicode's still, and so are the parameters
  and variables of routines, and the columns of `CREATE TABLE ... AS` and `LIKE` stay what they are.
- `DROP CHARACTER SET` has no `CASCADE`, as in the standard: a column, a domain, a type, a
  collation, a schema's default, a view, a condition, a trigger or a routine that names it keeps it
  (`2BP01`), and so does the session's `SET NAMES` (`2C001`). `IF EXISTS` is flatql's.
- They are kept in [`flatql.character_sets`](metadata.md#stored-flatql).

PostgreSQL's `CREATE CONVERSION` is another thing, a function between two encodings; SQLite has
nothing like it.

### Transliterations

`CREATE TRANSLATION` (the standard's F695) gives a function that makes the texts of a character set
those of another a name, and `TRANSLATE(x USING name)` calls it:

```sql
CREATE FUNCTION plain (s VARCHAR(99)) RETURNS VARCHAR(99) CHARACTER SET graphic_irv DETERMINISTIC
  RETURN replace(replace(s, 'é', 'e'), 'ü', 'ue');
CREATE TRANSLATION to_plain FOR latin1 TO graphic_irv FROM FUNCTION plain;
SELECT TRANSLATE('née für' USING to_plain);    -- nee fuer
SELECT TRANSLATE('中' USING to_plain);
-- error: character U+4E2D is not in the character set LATIN1
SELECT OCTET_LENGTH('né'), OCTET_LENGTH(CONVERT('né' USING latin1));   -- 3, 2
```

- The function takes one character string and returns one. Where it names character sets they are
  those of `FOR` and `TO`; one that names none is for any. It is of the same database as the
  transliteration, and not called for a NULL.
- What is given must be of the first character set, and what the function returns of the second
  (`22021`). The result is of that one: it has its octets, and its collation.
- `FROM` another transliteration, for the same two character sets, takes its function: the other may
  be dropped then.
- Its name is looked for as a [collation's is](functions.md#your-own-collations). It may be used
  where its function may: in an index or a generated column when that is `DETERMINISTIC`.
- `DROP TRANSLATION` has no `CASCADE`, as in the standard: a view, a condition, a trigger or a
  routine that names it keeps it (`2BP01`). It keeps its function; `DROP FUNCTION ... CASCADE`
  drops it with what names it. `IF EXISTS` is flatql's.
- `CONVERT(x USING c)`, the standard's transcoding, is x as a text of the built-in character set c,
  as `CAST(x AS TEXT CHARACTER SET c)`; the standard has it in a select list only.
- They are kept in [`flatql.translations`](metadata.md#stored-flatql).

PostgreSQL and SQLite have neither; PostgreSQL's `translate(s, from, to)` and `convert(bytes, from,
to)` are functions of those names, which flatql does not have.

### Exact decimals

`DECIMAL(p, s)`, `DEC` and `NUMERIC` (one type) hold decimal numbers exactly, as the
standard's and PostgreSQL's do:

```sql
CREATE TABLE bills (id INTEGER PRIMARY KEY, amount DECIMAL(7, 2));
INSERT INTO bills VALUES (1, 0.1), (2, 0.2), (3, 12.345);
SELECT sum(amount), sum(amount) = 12.65, 0.1 + 0.2 FROM bills;   -- 12.65, 1, 0.3
```

- p is the number of digits, s those after the point: a value written is rounded to s,
  halves away from zero, and one with more than p − s digits before the point is an error
  (`numeric field overflow`). `DECIMAL(p)` is `DECIMAL(p, 0)`. Without parameters any number
  is kept with the digits it has, as in PostgreSQL (the standard would make it an integer).
- A value shows all its digits: 12.5 in a `DECIMAL(7, 2)` is `12.50`. `typeof()` is `'decimal'`.
- A number written with a point is a decimal (`0.1`, `1.50`), one with an exponent a REAL
  (`1e-1`). An integer beyond ±(2⁵³−1), written so or the result of `+`, `-`, `*`, `sum()` or a
  bitwise operator, is a decimal too: `9007199254740991 + 2` is `9007199254740993`. An
  `INTEGER` column does not take it (`integer out of range`).
- With another decimal or an integer, `+`, `-`, `*` and `%` are exact: the sum has the digits
  after the point of the longer operand, the product those of both (`1.10 * 3` is `3.30`). A
  quotient is rounded to at least 16 significant digits, zeros kept (PostgreSQL's rule:
  `10.0 / 4` is `2.5000000000000000`, `1.0 / 3` is `0.33333333333333333333`), so multiply
  before you divide. Two integers divide to an INTEGER (`7 / 2` is 3).
- With a REAL the result is a REAL. For a long chain of products use REALs (`x * 1e0`): each
  exact one has more digits than the last.
- Comparisons go by value (1.5 equals 1.50), beside a REAL as REALs. So do `GROUP BY`,
  `DISTINCT`, `UNIQUE` and joins, but that in a column of type `ANY` a decimal and the REAL
  nearest to it are two when a shorter decimal gives that REAL.
- `sum`, `min`, `max` and `avg` give decimals, `avg` of integers too (`avg` of 1 and 2 is
  `1.5000000000000000`), and so do `round`, `trunc`, `ceil`, `floor`, `abs` and `mod` of
  decimals. `total`, `median` and the other [functions of numbers](functions.md#math-functions)
  give REALs.
- A file has the [digits](schema-and-types.md#in-the-files), and Lua gets [text](lua-api.md#values).
- Until 0.12.0 such a column held INTEGERs and REALs: a table made then is read as decimals
  now. For a REAL declare the column `REAL`.

### Decimal floating point

`DECFLOAT(16)` and `DECFLOAT(34)` hold that many decimal digits and an exponent; `DECFLOAT` is
`DECFLOAT(34)`. The standard has the type since 2016, PostgreSQL and SQLite have none: its rules
here are those Db2's and Firebird's manuals agree on.

```sql
CREATE TABLE stars (name TEXT, mass DECFLOAT(16));
INSERT INTO stars VALUES ('sun', '1.988e33'), ('moon', '7.35e25');
SELECT name, mass, mass / 3 FROM stars;
-- sun | 1.988E+33 | 6.626666666666667E+32
-- moon | 7.35E+25 | 2.45E+25
SELECT CAST(1 AS DECFLOAT) / 3, CAST('0.1' AS DECFLOAT) + 0.2;
-- 0.3333333333333333333333333333333333 | 0.3
```

- A value of more digits is rounded, halves away from zero. The first digit's exponent is at
  most 384 and 6144 (a larger number is an error, `value overflows decfloat format`, `22003`);
  at least -383 and -6143, below which a number loses digits, down to 0. There is no `NaN` and
  no infinity.
- It shows the digits it has (`1.50`), with an exponent where they do not reach the point
  (`1E+2`) or begin more than six places after it (`1E-7`). `typeof()` is `'decfloat'`.
- A literal is none: write `CAST('1e400' AS DECFLOAT)`, as a text; `1e400` is a REAL, and
  infinite. A text beside a `DECFLOAT` is read as one.
- `+`, `-`, `*`, `/` and `%` with one give one: of 34 digits when one operand has 34, is a
  decimal of more than 16 digits or is a REAL, else of 16. A quotient has the digits it needs
  (`10 / 4` is `2.5`), all of them when they do not end. A REAL counts as the shortest number
  that gives it back, `0.1e0` as 0.1.
- Comparisons go by the exact value, a REAL's again the shortest's; `GROUP BY`, `DISTINCT`, `UNIQUE`
  and joins agree with them.
- `sum` and `avg` give a `DECFLOAT(34)`; `min`, `max`, `abs`, `round`, `trunc`, `ceil`, `floor` and
  `mod` keep the type, and the other [functions of numbers](functions.md#math-functions) give
  REALs. JSON has its digits as a number.
- In a call of a [routine with several definitions](#routines) it has precedence after the other
  numbers: a REAL goes to a `DECFLOAT` parameter, not the other way.
- Until 0.12.0 such a column held REALs: a table made then is read as `DECFLOAT` now.

A [data type from an extension](extensions.md#data-types) also orders and groups its
values (as a collation does) and makes constants compared with them its values; a name
it does not provide is an ordinary type name.

A type's name is free, as in SQLite, but for the standard's constructors flatql has not: a name
with the word `REF`, `ROW` or `DATALINK` is `UNSUPPORTED`, where SQLite makes it an ordinary type
name, but for [`REF(t)`](#references) and [`ROW(...)`](#rows). `ARRAY` and brackets (`INT[3]`) make
an [array type](#arrays), `MULTISET` a [multiset type](#multisets).

`NULL` goes in any column without `NOT NULL`; `PRIMARY KEY` columns are `NOT NULL`. An
`INTEGER PRIMARY KEY` given `NULL` takes the largest value plus one (with
`AUTOINCREMENT`, never a value used before). As SQLite's `sqlite_sequence`, the largest id
an `AUTOINCREMENT` table ever had is kept, in `.flatql/sequence_values.json`
([Metadata](metadata.md#stored-flatql)), written by the commit: a rolled back `INSERT`'s
id is taken again, a deleted row's is not, after the database is opened again too. An id
written into the file by hand counts once a statement writes the table.

`WITHOUT ROWID` (SQLite's options separated by commas: `STRICT, WITHOUT ROWID`) makes a
table as SQLite does:

- It must have a `PRIMARY KEY` (`PRIMARY KEY missing on table t`), and `AUTOINCREMENT`
  is refused.
- An `INTEGER PRIMARY KEY` is a key like any other: `NULL` is refused, no number is
  taken.
- Its rows change no `last_insert_rowid()`, and `PRAGMA foreign_key_check` gives no
  `rowid` (`NULL`).
- `PRAGMA table_info` shows its key's columns `NOT NULL`.
- `flatql.tables` records it (`without_rowid`), and the CREATE TABLE text has it.

Its rows stay in the order of their file, where SQLite keeps them in the key's order: a
query without `ORDER BY` gives them in file order.

### Arrays

```sql
SELECT ARRAY[4, 5, 6][2], CARDINALITY(ARRAY[1, NULL]), ARRAY[1, 2] || ARRAY[3];
-- 5 | 2 | [1,2,3]
SELECT CAST('[1,2]' AS INTEGER ARRAY), CAST(ARRAY[1.5, 2] AS INTEGER ARRAY[5]);
-- [1,2] | [1,2]
SELECT TRIM_ARRAY(ARRAY['a', 'b', 'c'], 1), ARRAY[ARRAY[1, 2], ARRAY[3]][1][2];
-- ["a","b"] | 2

CREATE TABLE plan (day INTEGER PRIMARY KEY, stops VARCHAR(10) ARRAY[4], km DECIMAL(5, 1) ARRAY);
INSERT INTO plan VALUES (1, ARRAY['Bonn', 'Koblenz'], ARRAY[0, 62.5]), (2, NULL, ARRAY[]);
UPDATE plan SET stops[2] = 'Mainz', km[3] = 91 WHERE day = 1;
SELECT stops, km, km[3] FROM plan WHERE day = 1;
-- ["Bonn","Mainz"] | [0.0,62.5,91.0] | 91.0
SELECT day, stop, n FROM plan, UNNEST(stops) WITH ORDINALITY AS s (stop, n) ORDER BY n DESC;
-- 1 | Mainz | 2
-- 1 | Bonn  | 1
SELECT ARRAY(SELECT day FROM plan ORDER BY day DESC), ARRAY_AGG(day ORDER BY day) FROM plan;
-- [2,1] | [1,2]
```

The standard's arrays (`S090`, `S091`, `S095` to `S099`, `S301`, `S403`, `S404`): elements of one
type, numbered from 1.

- **The type** is `T ARRAY` or `T ARRAY[n]`, of `n` elements at most; PostgreSQL's `T[]` and
  `T[n]` are the same. T may be an array type too, and such arrays need not be of one length, as
  in the standard (PostgreSQL's are matrices).
- **`ARRAY[x, ...]`** has elements of the type the values have in common, as `CASE` and `UNION`
  find it: a string literal beside numbers is read as one. Without such a type it is an error
  (`ARRAY types integer and date cannot be matched`, `42804`). `ARRAY[]` needs a `CAST` around it.
- **`x[i]`** is the i-th element, of any expression that gives an array; NULL when the array or
  `i` is. An `i` below 1 or beyond the last element is an error, as in the standard (`2202E`;
  PostgreSQL gives NULL).
- **`ARRAY(SELECT ...)`** has the rows of a query of one column, in its `ORDER BY`'s order; without
  rows it is empty. **`ARRAY_AGG(x [ORDER BY ...])`** collects a group's values, NULLs too, with
  `DISTINCT`, `FILTER` and `OVER` like any aggregate; without rows it is NULL.
- **`UNNEST(a [, b, ...]) [WITH ORDINALITY] [AS t (x, ...)]`** in `FROM` has a row for each element:
  a column for each array, NULLs where one is shorter, then the element's number. A NULL array has
  no elements. The arrays may be of the tables before it: `FROM t, UNNEST(t.a) AS u (x)`. Without
  names, the column of a single array is called as the alias, else `unnest`, as in PostgreSQL; an
  array of arrays gives its arrays (PostgreSQL the elements in them). It is not for the select list.
- **`CARDINALITY(x)`** counts the elements, NULLs too; **`ARRAY_MAX_CARDINALITY(x)`** is the most
  the declared type allows (134217727 without `[n]`, PostgreSQL's limit); **`TRIM_ARRAY(x, n)`**
  leaves out the last `n` (`2202E` when there are not so many).
- **`a || b`** joins two arrays, and is NULL when one is NULL, as in the standard (PostgreSQL takes
  a NULL array as an empty one, and joins an element too).
- **A column** stores each element as a column of its type would (`'3'` in an `INTEGER ARRAY` is 3,
  a text too long for a `VARCHAR(5) ARRAY` an error). More elements than `T ARRAY[n]` has are an
  error (`2202F`) unless the ones beyond are NULL, which are left out. `ARRAY[]` may stand alone in
  `VALUES`, `SET` and `DEFAULT`. An array can be a key, be indexed and joined by. In a `TEXT`
  column it is its text, in a `JSON` one a JSON array; one without a type takes none. In a file it
  is a [JSON array](schema-and-types.md#in-the-files).
- **`SET x[i] = v`** changes one element, in `UPDATE`, `MERGE` and `ON CONFLICT DO UPDATE`; those
  between the last and `i` are NULL. It is an error when `i` is NULL, below 1 or beyond the type's
  `n` (`2202E`), or when `x` is NULL (`2200E`; PostgreSQL makes an array of it). A column may be
  assigned once: `SET x[1] = 1, x[2] = 2` is an error, as in the standard.
- **`=`** is true for the same elements in the same order, false when two elements or the lengths
  differ, and else, with a NULL element, unknown, as for rows (PostgreSQL's is true).
  `IS NOT DISTINCT FROM`, `DISTINCT`, `GROUP BY` and `UNION` take NULL elements as equal.
- **Order**: the standard has none. As in PostgreSQL, arrays compare by the first elements that
  differ, NULL ones last, then by length, in `<`, `ORDER BY`, `min` and `max`.
- **`CAST`** converts each element; too many for the type are an error (`2202F`). A JSON array
  can be cast to an array and back.
- **As text** an array is JSON, as in the files: `[1,null,"a b"]`, a JSON object in it an object
  (`[{"a":1}]`), a blob in base64. Such text is read as an array by `CAST`, by an array column and
  beside an array in a comparison. PostgreSQL's `{1,NULL}` is not (`22P02`).
- `typeof()` is `'array'`. In Lua an array is a table ([Values](lua-api.md#values)).
- SQLite's `[name]` is still a name: `SELECT x [1]` is `x` under the name `1` unless `x` is an
  array.

```sql
CREATE FUNCTION middle (x INTEGER ARRAY) RETURNS INTEGER RETURN x[(CARDINALITY(x) + 1) / 2];
SELECT middle(ARRAY[4, 7, 9]);
-- 7
CREATE TYPE celsius AS DECIMAL(4, 1);
CREATE TABLE weeks (n INTEGER, highs celsius ARRAY[7]);
INSERT INTO weeks VALUES (1, ARRAY[4, 5.5]);
SELECT highs, highs[2] = celsius(5.5) FROM weeks;
-- [4.0,5.5] | 1
```

Routines have parameters and results that are arrays, and are [overloaded](#overloading) by the
elements' type; `FETCH ... INTO p[i]` sets one element of a parameter. A [domain](#domains) may be
of an array type: its `CHECK`s hold when an element is assigned too. A
[distinct type](#distinct-types) may be made of an array type (`CREATE TYPE list AS INTEGER
ARRAY[3]`): `x[i]`, `SET x[i] = v`, `||`, `UNNEST` and the functions above take its values as
arrays, and `||` gives an array (9075-2 6.36); it is compared with its own type only. An array of a
distinct type's values, an `ARRAY(SELECT ...)` too, is compared, joined and stored as they are: with
its own type only. The elements may be of a [domain](#domains) (`posint ARRAY`), not of an
extension's type (`UNSUPPORTED`).

### Multisets

```sql
SELECT MULTISET[1, 2, 2] = MULTISET[2, 1, 2], MULTISET[1, 1] = MULTISET[1];
-- 1 | 0
SELECT 2 MEMBER OF MULTISET[1, 2], MULTISET[2, 2] SUBMULTISET OF MULTISET[1, 2];
-- 1 | 0
SELECT MULTISET[1, 2, 2] MULTISET UNION MULTISET[2, 3],
  MULTISET[1, 2, 2] MULTISET INTERSECT MULTISET[2, 3],
  MULTISET[1, 2, 2] MULTISET EXCEPT MULTISET[2, 3];
-- [1,2,2,2,3] | [2] | [1,2]
SELECT SET(MULTISET[1, 2, 2]), MULTISET[1, 2, 2] IS A SET, ELEMENT(MULTISET[7]);
-- [1,2] | 0 | 7
```

```sql
CREATE TABLE baskets (id INTEGER PRIMARY KEY, fruit VARCHAR(9) MULTISET DEFAULT MULTISET[]);
INSERT INTO baskets VALUES (1, MULTISET['fig', 'kiwi', 'fig']), (2, MULTISET['kiwi', 'fig', 'fig']);
UPDATE baskets SET fruit = fruit MULTISET EXCEPT MULTISET['fig'] WHERE id = 2;
SELECT id, fruit FROM baskets WHERE fruit = MULTISET['fig', 'kiwi'];
-- 2 | ["kiwi","fig"]
SELECT id FROM baskets ORDER BY fruit; -- error: ORDER BY cannot be used with a multiset
```

```sql
SELECT MULTISET(SELECT x FROM (VALUES (1), (2), (1)) AS v (x) WHERE x < 2);
-- [1,1]
SELECT f.one, count(*) FROM baskets, UNNEST(fruit) AS f (one) GROUP BY f.one;
-- fig | 3
-- kiwi | 2
SELECT COLLECT(id), FUSION(fruit), INTERSECTION(fruit) FROM baskets;
-- [1,2] | ["fig","kiwi","fig","kiwi","fig"] | ["fig","kiwi"]
```

The standard's multisets (`S202`, `S271`, `S275`, `S281`, `S402`; PostgreSQL and SQLite have
none): an array's elements without an order, each as often as it was put in.

- **The type** is `T MULTISET`, without a maximum. T may be an array or a multiset type too.
- **`MULTISET[x, ...]`** has elements of the type the values have in common, as `ARRAY[...]` has;
  `MULTISET[]` needs a `CAST` around it, except as a column's value or `DEFAULT`. The elements are
  shown in the order they came in.
- **Columns** are JSON arrays in the files, the elements in the order they came in. A multiset is
  stored in a column of a multiset type, element by element converted as an array's; an array
  only by a `CAST`. `ALTER COLUMN ... TYPE` from the one to the other takes `USING CAST(...)`.
- **`=`** is true when both have the same values, each equally often. When only a NULL element
  could make the difference it is unknown: `MULTISET[1, NULL] = MULTISET[1, 2]` is NULL, and
  `= MULTISET[2, 3]` false. `IS NOT DISTINCT FROM` takes NULL elements as equal.
- **`x [NOT] MEMBER [OF] m`** is `x = ` one of the elements, as `IN` is: unknown when `x` or an
  element that could be it is NULL. Nothing is a member of an empty multiset, not even NULL.
- **`a [NOT] SUBMULTISET [OF] b`**: b has every value of a at least as often. An empty a is in any
  b, NULL too.
- **`m IS [NOT] A SET`** says whether no value is there twice, **`SET(m)`** leaves the duplicates
  out; both take NULLs as duplicates of each other.
- **`a MULTISET UNION | INTERSECT | EXCEPT [ALL | DISTINCT] b`**: a value has as many places as in
  both together, in the one that has fewer, or in a beyond those in b; at most one with
  `DISTINCT`. `ALL` is meant when neither is written, unlike a query's `UNION`. `INTERSECT` binds
  tighter. NULL when a or b is.
- **`MULTISET(SELECT x ...)`** has the values of a query of one column, which may not have an
  `ORDER BY` of its own (6.41); without rows it is empty.
- **`TABLE(SELECT x, y ...)`** (`T326`) has the query's rows, each a [row](#rows) even of one
  column: `CARDINALITY(TABLE(SELECT * FROM t))`. The fields have the columns' names, but `f1`,
  `f2`, ... where two columns have the same. It may not have an `ORDER BY` either. In `FROM`,
  `TABLE(f())` calls a [table function](#routines).
- **`UNNEST(m)`** in `FROM` has a row for each element, as for an array, but only of one multiset
  and not `WITH ORDINALITY` (7.6).
- **`COLLECT(x)`** is the multiset of a group's values, NULLs too, and NULL without rows.
  **`FUSION(m)`** has the elements of all of a group's multisets, **`INTERSECTION(m)`** each value
  as often as in the multiset that has it least; both leave out NULL multisets, give NULL when
  there is no other, and take no `DISTINCT`. `FILTER` and `OVER` are as for any aggregate.
- **`ELEMENT(m)`** is the only element, NULL when there is none; more are an error (`21000`), as in
  the standard. **`CARDINALITY(m)`** counts the elements, NULLs too.
- **No order**: `<`, `BETWEEN` and the like are errors (`42804`), and so are `m[1]`, `||`,
  `TRIM_ARRAY` and `ARRAY_MAX_CARDINALITY`, which are for arrays. An array and a multiset are not
  compared either: `CAST` makes one of the other, `CAST(m AS INTEGER ARRAY)`.
- **No grouping** (9075-2 9.12): `ORDER BY`, `GROUP BY`, `DISTINCT`, `PARTITION BY`, `min`, `max`,
  `UNION`, `INTERSECT` and `EXCEPT` of queries (but not `UNION ALL`), `UNIQUE`, `PRIMARY KEY`,
  `FOREIGN KEY`, an index and `SEARCH` are errors for a multiset and for an array with multisets
  in it. `=`, `IN`, `IS DISTINCT FROM`, `USING`, `NATURAL` and `CYCLE` take them.
- **Other types**: a [domain](#domains) may be of a multiset type, and a
  [distinct type](#distinct-types) made of one (`CREATE TYPE bag AS INTEGER MULTISET`, `S402`): its
  values are operands as they are, and `=` takes only its own. A multiset of a distinct type's
  values has only such members. [Routines](#routines) have parameters and results of multisets,
  overloaded by the elements' type, and apart from arrays. The elements may be of a domain, not of
  an extension's type.
- Elements that are arrays or multisets are kept and joined by `MULTISET UNION`, but whatever would
  compare them is an error, as in the standard (9075-2 9.13).
- Text is JSON, read and written as an [array's](#arrays); `typeof()` is `'multiset'`.
- `multiset`, `member` and the other words are still names: `SELECT x multiset` is an alias, before
  `UNION SELECT` too.

### Rows

```sql
CREATE TABLE people (id INTEGER PRIMARY KEY, home ROW(street VARCHAR(20), city VARCHAR(20)));
INSERT INTO people VALUES (1, ROW('Main St', 'Bonn')), (2, ('Elm St', NULL)), (3, NULL);
SELECT home, people.home.city, (home).street FROM people WHERE home.city = 'Bonn';
-- {"street":"Main St","city":"Bonn"} | Bonn | Main St
UPDATE people SET home.city = 'Mainz' WHERE id = 2;
SELECT id FROM people WHERE home = ('Elm St', 'Mainz');
-- 2
SELECT ROW(1, 'a'), (1, 2).f2, (SELECT 1 AS x, 2 AS y).y;
-- {"f1":1,"f2":"a"} | 2 | 2
SELECT CAST((1, 2.5) AS ROW(x INTEGER, y TEXT)), CAST('{"y":"b"}' AS ROW(x INTEGER, y TEXT)).y;
-- {"x":1,"y":"2.5"} | b
SELECT id, people.home.* AS (street, town) FROM people WHERE id = 1;
-- 1 | Main St | Bonn
```

The standard's row types (`T051`, `T053`). PostgreSQL's nearest are the composite types that
`CREATE TYPE` names; SQLite has rows only in comparisons.

- **The type** is `ROW(name type, ...)`: a column's, a `CAST`'s, a routine's result. The fields may
  be arrays and rows. Two fields of one name are an error.
- **A row** is `ROW(x, ...)`, `(x, y, ...)` or a [subquery](#subqueries) of several columns. Its
  fields have no names of their own but `f1`, `f2`, ... as in PostgreSQL; a subquery's have the
  columns' names.
- **A field** is `t.a.x`, `a.x` or `(a).x`, in a row in a row `t.a.x.y`; of any other expression
  `(...).x`. The field of a NULL row is NULL. A column `x` of a table `a` is meant before a field
  `x` of a column `a`. PostgreSQL has the form with parentheses only.
- **All fields** are `t.a.*`, `a.*` or `(...).*`, a column for each in the select list and in
  `RETURNING`, named as the fields or by `AS (name, ...)`, one for each. `a.*` is the table `a`'s
  if `FROM` has one; a table's columns take names too: `t.* AS (p, q)`. Of a JSON column `t.j.*` is
  [its members](#the-simplified-accessor). A view's column that is a field cannot be written.
- **Rows of several expressions**, of `CASE`, `UNION` or `VALUES`, have the fields' types in
  common, and a field's name if all have it, else `f1`, `f2`, ...
- **`UNNEST`** of an array or a multiset of rows has a column for each field, as in the standard and
  in PostgreSQL: `UNNEST(ARRAY[(1, 'a'), (2, 'b')]) AS u (n, s)`; of a NULL row each is NULL.
- **A column** stores each field as a column of its type would, by position: the names need not
  agree. Its `DEFAULT` can only be NULL, as in the standard. A row can be a key, be indexed (a field
  too: `CREATE INDEX i ON people ((home).city)`, which `home.city = 'Bonn'` uses) and joined by.
- **`NOT NULL`** refuses NULL in place of the row, not a row with NULL fields, as in PostgreSQL. In
  the standard it is `CHECK (a IS NOT NULL)`, which refuses a row with any NULL field; written
  out, that check does so here too.
- **`IS NULL`** is true when every field is NULL, `IS NOT NULL` when none is. A row in a row counts
  as a value there, as in PostgreSQL.
- **`SET a.x = v`** sets one field, in `UPDATE`, `MERGE` and `ON CONFLICT DO UPDATE`, or several:
  `SET a.x = 1, a.y = 2`; those of a NULL row become a row whose other fields are NULL. It is
  PostgreSQL's, not the standard's ([Flagging](#flagging)). `INSERT INTO t (a.x)` is an error.
- **Comparisons** are those of [row values](#expressions), field by field, with a
  NULL field unknown when it decides. `DISTINCT`, `GROUP BY` and `UNION` take NULL fields as equal.
  Rows of another number of fields are an error.
- **`ORDER BY a`** orders by each field in turn, a NULL field as a NULL is sorted (PostgreSQL has
  it last).
- **`CAST`** converts each field by position; another number of fields is an error (`42846`).
- **As text** a row is a JSON object, as in the [files](schema-and-types.md#in-the-files).
  Such text is read by `CAST`, by a row column and beside a row in a comparison: a field it does not
  name is NULL, a name the type has not an error (`22P02`). PostgreSQL's `(1,a)` is not read.
- `typeof()` is `'row'`. In Lua a row is a table by field name ([Values](lua-api.md#values)).
- A `?` in a row of a [prepared statement](#dynamic-sql) is of the field's type: `a = (?, ?)`,
  `CAST((?, ?) AS ROW(...))`. `INFORMATION_SCHEMA.FIELDS` has the fields of each row type.
- **Arrays and multisets** have rows as elements: `ROW(x INTEGER, y TEXT) ARRAY`, `ARRAY[(1, 'a'),
  (2, 'b')]`, `array_agg((x, y))`; `t.r[1].x` is a field of one.
- **A field of a [distinct type](#distinct-types)**, `ROW(price usd, item TEXT)`, keeps it: `a.price
  + 1` is an error, and two rows are compared, joined and converted as their fields are, by [casts
  of your own](#casts-of-your-own) too. `DROP TYPE` finds the columns and routines that have one.
- A routine's parameter cannot be of a row type, as in the standard, but an array of rows can.
  A [domain](#domains) or a distinct type cannot be made of one. A field may be of a domain, not
  of an extension's type (`UNSUPPORTED`).

### XML

```sql
CREATE TABLE letters (id INTEGER PRIMARY KEY, body XML);
INSERT INTO letters VALUES (1, XMLPARSE(DOCUMENT '<letter><to>Ann</to></letter>')),
  (2, 'just &lt;text&gt;'), (3, NULL);
SELECT id, body, body IS DOCUMENT FROM letters;
-- 1 | <letter><to>Ann</to></letter> | 1
-- 2 | just &lt;text&gt; | 0
-- 3 | NULL | NULL
SELECT XMLSERIALIZE(DOCUMENT body AS VARCHAR(80) INDENT) FROM letters WHERE id = 1;
-- <letter>
--   <to>Ann</to>
-- </letter>
UPDATE letters SET body = '<letter>' WHERE id = 1;
-- error: invalid XML content: the element "letter" has no end at line 1
```

The standard's SQL/XML (ISO/IEC 9075-14): the type, `XMLPARSE`, `XMLSERIALIZE` and `IS DOCUMENT`
(`X010`, `X060` to `X078`, `X090`), [the functions that make XML of rows and
values](#xml-of-rows-and-values) and [those that look into it](#looking-into-xml). PostgreSQL has
most of it but XQuery, SQLite nothing.

- **A value of the type `XML`** is a document, or content: texts, elements, comments and processing
  instructions, in any number. Its text is kept as it was written, as in PostgreSQL (`<a ></a>`
  stays so, a `<![CDATA[...]]>` too), where the standard would write it anew. It is a string in the
  files, and what a file has is read whatever it is: an error comes where it is used as XML.
- **`XML(DOCUMENT)`** takes only documents (one element, with comments and processing instructions
  beside it; else error `2200L`), **`XML(CONTENT)`**, which `XML` alone is, those and other
  content; `(ANY)` or `(UNTYPED)` may follow the word, `XML(DOCUMENT(UNTYPED))`, or
  [an XML schema](#xml-schemas), `XML(DOCUMENT(XMLSCHEMA ID orders))`.
  **`XML(SEQUENCE)`** takes any sequence of nodes and of values such as `xs:integer`s
  (`XMLCAST(1 AS XML(SEQUENCE))`) too, as `RETURNING SEQUENCE` makes them:
  `XMLFOREST(1 AS "a", 2 AS "b" RETURNING SEQUENCE)` is two elements, without it (or with
  `RETURNING CONTENT`) one document node with them in it. **`x IS CONTENT`** tells the two apart
  (8.2, `X091`), and a sequence is no value of the other types (`2200U`); `XMLDOCUMENT(x)` makes
  content of it. Where types meet, in `CASE`, `COALESCE`, `ARRAY[...]`, the result is a sequence
  when one is.
- **`XMLPARSE({DOCUMENT | CONTENT} x [{PRESERVE | STRIP} WHITESPACE])`** makes XML of a text, or of
  a binary string, whose encoding is found by its byte order mark or its declaration: UTF-8,
  UTF-16, ISO-8859-1 or US-ASCII. What is not well-formed is an error, `2200M` for a document,
  `2200N` for content, with the line. `STRIP WHITESPACE` takes the texts away that are only spaces,
  but where `xml:space="preserve"` says otherwise; PostgreSQL keeps them. Without either words
  (PostgreSQL's) they stay.
- **What is read**: XML 1.0 and, where the declaration says so, 1.1, with namespaces (a prefix must
  be declared; in PostgreSQL it need not) and a document type declaration's own entities and
  default values. An external entity or DTD is never looked for, in no file and no network: a
  reference to one is an error. A document is at most 2000 elements deep, and its entities may not
  make it grow without end.
- **`XMLSERIALIZE([DOCUMENT | CONTENT] x AS type ...)`** is its text, as a character string type, or
  its bytes, as a binary one; a longer one than the type has is an error, and so is `DOCUMENT` for
  what is none (`2200L`). After the type may stand, in this order:
  - `ENCODING name`, for a binary string: `UTF8` (as without), `UTF16`, `UTF16BE`, `UTF16LE`,
    `LATIN1`, `ASCII`. A character the encoding has not becomes a reference: `&#8364;`.
  - `WITH [NO] BOM`: with a byte order mark; `UTF16` has one without these words.
  - `VERSION '1.0'` or `'1.1'`.
  - `{INCLUDING | EXCLUDING} XMLDECLARATION`: with `<?xml version="1.0"?>` before it, or without.
    When neither is written, a text has the declaration it was read with, and bytes have one when
    a reader needs it.
  - `[NO] INDENT`: each element on a line of its own, but where there is text beside it.
- **`x IS [NOT] DOCUMENT`**: whether it is one element, with at most comments, processing
  instructions and spaces around it.
- **Text becomes XML** where it is stored in a column, given to a parameter or `CAST` to the type;
  `xml '<a/>'` is such a `CAST` too (PostgreSQL's). It is read as content, or after
  **`SET XML OPTION DOCUMENT`** as a document; `SET XML OPTION CONTENT` goes back. A `CAST` of XML
  to a character string gives the text. Numbers and other values are not converted (`42846`, for a
  column `42804`), but by [`XMLCAST`](#looking-into-xml).
- **XML values are not compared** (4.2.4): `=`, `<`, `IN`, `ORDER BY`, `GROUP BY`, `DISTINCT`,
  `min`, `UNION` (but not `UNION ALL`), `UNIQUE`, a key or an index of them is an error (`42883`).
  Compare or index their text: `CAST(x AS VARCHAR(100))`. `IS NULL` and `count()` take them.
- **Other types** may have XML in them: [arrays](#arrays), [multisets](#multisets) and
  [rows](#rows), [distinct](#distinct-types) and [structured types](#structured-types),
  [domains](#domains) (`CREATE DOMAIN doc AS XML CHECK (VALUE IS DOCUMENT)`), and
  [routines](#routines) take and return it. `ALTER COLUMN ... TYPE XML` reads the texts of a
  character string column (`X410`). In JSON it is a string. `typeof()` is `'xml'`.

#### XML of rows and values

```sql
CREATE TABLE staff (id INTEGER PRIMARY KEY, name VARCHAR(9), team VARCHAR(9), born DATE);
INSERT INTO staff VALUES (1, 'Ann', 'red', '1990-05-01'), (2, 'Bob & Co', 'blue', NULL),
  (3, 'Cid', 'red', '1985-12-24');
SELECT XMLELEMENT(NAME "person", XMLATTRIBUTES(id, team AS "in"), name) FROM staff;
-- <person id="1" in="red">Ann</person>
-- <person id="2" in="blue">Bob &amp; Co</person>
-- <person id="3" in="red">Cid</person>
SELECT XMLFOREST(name, born AS "birthday") FROM staff WHERE id < 3;
-- <name>Ann</name><birthday>1990-05-01</birthday>
-- <name>Bob &amp; Co</name>
SELECT XMLELEMENT(NAME "team", XMLATTRIBUTES(team AS "name"),
  XMLAGG(XMLELEMENT(NAME "p", name) ORDER BY name DESC)) FROM staff GROUP BY team ORDER BY team;
-- <team name="blue"><p>Bob &amp; Co</p></team>
-- <team name="red"><p>Cid</p><p>Ann</p></team>
```

- **`XMLELEMENT(NAME n [, XMLNAMESPACES(...)] [, XMLATTRIBUTES(x [AS n], ...)] [, content, ...]
  [OPTION ...])`** is one element. Its name is written as it is, `NAME item` as `item`, and must be
  one that XML has: `"a b"` is an error (`42601`), where PostgreSQL would change it. An attribute
  that is NULL is left out, a content too.
- **`XMLFOREST([XMLNAMESPACES(...),] x [AS n], ... [OPTION ...])`** is an element of each value that
  is not NULL, and NULL when all are.
- **A name that is not written** is the column's (only a column has one): what XML does not allow in
  a name becomes `_xHHHH_`, the column `"unit price"` the element `unit_x0020_price` (9.1).
- **`OPTION`** says what an element whose values are all NULL is: `NULL ON NULL` (`XMLFOREST`'s,
  when there is none), `EMPTY ON NULL` (`XMLELEMENT`'s: `<a/>`), `ABSENT ON NULL` (nothing), `NIL ON
  NULL` (`<a xsi:nil="true"/>`), `NIL ON NO CONTENT` (that too for one with neither element nor
  text in it).
- **`XMLAGG(x [ORDER BY ...])`** puts the values of a group one after the other, **`XMLCONCAT(x, y,
  ...)`** those of a list; NULLs are left out, and NULL is the result when there is nothing else.
- **`XMLCOMMENT(text)`**, **`XMLPI(NAME n [, text])`** and **`XMLTEXT(text)`** are a comment, a
  processing instruction and a text; `XMLDOCUMENT(x)` is a document with x in it. `--` in a comment
  is an error (`2200S`), `?>` in an instruction and the name `xml` too (`2200T`).
- **Values** are written as XML Schema has them (9.8): booleans `true` and `false`, dates
  `2024-01-02`, timestamps `2024-01-02T03:04:05` with the session's offset if they have one,
  intervals `P1DT2H`, binary strings in base64, JSON as its text. XML goes in as the nodes it is,
  text as text: `<` becomes `&lt;`. An array, a multiset or a row (`ROW(a INTEGER)`) has an element
  for each of its own, `<element>1</element>` or `<a>1</a>`; a NULL in an array is an `<element
  xsi:nil="true"/>`, which PostgreSQL leaves out. A [distinct type's](#distinct-types) value is its
  source type's; a [structured type](#structured-types) has no XML. A comparison is 1 or 0, as
  everywhere here, `TRUE` is `true`. An infinite date is an error (`22008`).
- **`XMLNAMESPACES('uri' AS prefix, ... , DEFAULT 'uri' | NO DEFAULT)`** declares prefixes, and the
  namespace of names without one, for the element or forest it is in and all that is written there.
  A name's prefix must be declared, but for `xml`, `xs`, `xsi` and `sqlxml`. The result has the
  declarations its names need:

  ```sql
  SELECT XMLELEMENT(NAME "p:a", XMLNAMESPACES('http://x.y' AS "p", 'http://z' AS "q"),
    XMLELEMENT(NAME "p:b", 1));
  -- <p:a xmlns:p="http://x.y"><p:b>1</p:b></p:a>
  ```

- **For a whole statement** these stand after `WITH` (11.3), and `XMLBINARY [USING] HEX | BASE64`,
  how binary strings are written (base64 without it). The innermost one counts:

  ```sql
  WITH XMLNAMESPACES('http://x.y' AS "p"), XMLBINARY HEX, c (n) AS (VALUES (1))
  SELECT XMLELEMENT(NAME "p:a", n, x'0aff') FROM c;
  -- <p:a xmlns:p="http://x.y">10AFF</p:a>
  INSERT WITH XMLNAMESPACES(DEFAULT 'http://x.y') INTO t VALUES (XMLELEMENT(NAME "a"));
  CREATE TABLE u (b BLOB, CHECK (WITH XMLBINARY HEX XMLELEMENT(NAME "b", b) IS DOCUMENT));
  CREATE FUNCTION f () RETURNS XML BEGIN ATOMIC
    DECLARE XMLNAMESPACES('http://x.y' AS "p");
    RETURN XMLELEMENT(NAME "p:a");
  END;
  ```

  Their scope is the query, the statement (`UPDATE WITH ... t SET`, `DELETE WITH ... FROM`, `MERGE
  WITH ... INTO`), the `CHECK` or generated column, the routine's body. A `CHECK`'s text in
  `INFORMATION_SCHEMA` has them. PostgreSQL has neither.
- **The result is written anew**: XML that goes into one of these loses what makes no difference,
  `<b ></b >` becomes `<b/>`.

#### Looking into XML

```sql
CREATE TABLE orders (id INTEGER PRIMARY KEY, doc XML);
INSERT INTO orders VALUES
  (1, '<order day="2024-05-01"><item price="2.50">tea</item><item price="8">pot</item></order>'),
  (2, '<order day="2024-06-01"><item price="3">jam</item></order>');
SELECT id FROM orders WHERE XMLEXISTS('/order/item[@price > 5]' PASSING BY REF doc);
-- 1
SELECT id FROM orders
  WHERE XMLEXISTS('$d/order/item[. = $what]' PASSING BY REF doc AS "d", 'jam' AS "what");
-- 2
SELECT XMLCAST(XML '<n>12</n>' AS INTEGER) + 1, XMLCAST('a < b' AS XML);
-- 13 | a &lt; b
SELECT id, XMLQUERY('for $i in /order/item order by $i return <i p="{$i/@price}">{string($i)}</i>'
  PASSING BY REF doc RETURNING CONTENT NULL ON EMPTY) FROM orders;
-- 1 | <i p="8">pot</i><i p="2.50">tea</i>
-- 2 | <i p="3">jam</i>
```

- **`XMLEXISTS('query' [PASSING BY {REF | VALUE} x [AS name], ...])`** is true when an XQuery
  expression gives any item, false when it gives none (8.4, `X096`). The one value without `AS` is
  the context item, which paths begin at; NULL as such makes the result NULL. The others are the
  expression's variables, a NULL no item. Any value but an array, a multiset or a row can be passed:
  a number is an `xs:integer` or `xs:decimal`, a date an `xs:date`. After each value may stand `BY
  REF` or `BY VALUE` of its own, for XML: `BY VALUE` its nodes are copies, others than those of
  another value (`$a is $b` is false). PostgreSQL ignores the words, and has neither variables nor
  XQuery.
- **`XMLQUERY('query' [PASSING ...] [RETURNING {CONTENT | SEQUENCE [BY {REF | VALUE}]}] {NULL |
  EMPTY} ON EMPTY)`** is what the expression gives (6.18, `X200` to `X206`): with `CONTENT`, or
  without the clause, in a document node, where values such as numbers become texts with spaces
  between them; with `SEQUENCE` as it is, of the type `XML(SEQUENCE)`. `BY REF` its nodes are those
  of what was passed, with what they are in: `..` goes up from them. No item is NULL, or with `EMPTY
  ON EMPTY` a value without any. PostgreSQL has nothing like it.
- **`XMLCAST(x AS type)`** is a value of XML as one of SQL, or the reverse (6.6, `X025`): the text
  of its nodes read as XML Schema writes the type's values, without the spaces around it. No node is
  NULL, more than one an error, and so is what is no value of the type (`10000`): `1.5` as an
  `INTEGER`. A `TIMESTAMP`, a `TIME` or a `DATE` with an offset is the one in UTC. A `CAST` from
  XML, PostgreSQL's, gives the XML's own text instead, tags and all.
- **`BY REF`** and **`BY VALUE`** may also follow the type of a `CAST` or an `XMLCAST` to XML, that
  of a routine's parameter or result (`CREATE FUNCTION f (x XML BY VALUE) RETURNS XML BY REF ...`)
  and a target of `FETCH ... INTO` (`X221`, `X222`). `BY REF` is what there is without them. A
  column has copies always.

**The expressions** are a subset of XQuery 1.0, which has XPath 2.0 in it:

| Part | What there is |
|---|---|
| paths | `/a/b`, `//b`, `@x`, `.`, `..`, `*`, `p:*`, `*:b`, all axes but `namespace`, `[predicates]`, the tests `node()`, `text()`, `comment()`, `processing-instruction()`, `element()`, `attribute()`, `document-node()` |
| operators | `=` `!=` `<` `<=` `>` `>=` (some pair of the items), `eq` `ne` `lt` `le` `gt` `ge` (one value each), `is` `<<` `>>`, `and` `or`, `+` `-` `*` `div` `idiv` `mod`, `to`, `union` `\|` `intersect` `except`, `instance of`, `treat as`, `cast as`, `castable as` |
| other forms | `for $x at $i in ... let $y := ... where ... order by ... return ...`, `some` and `every ... satisfies`, `if (...) then ... else ...`, sequences `(1, 2)`, comments `(: ... :)` |
| constructors | `<a b="{1 + 1}">text {//x}</a>`, `<!-- -->`, `<?pi ?>`, `<![CDATA[ ]]>`, `element n { }`, `attribute n { }`, `text { }`, `comment { }`, `processing-instruction n { }`, `document { }` |
| types | the atomic ones of XML Schema: `xs:integer("1")`, `xs:date`, `xs:dayTimeDuration` ... |
| functions | those of XPath 2.0: `count` `sum` `avg` `min` `max`, `position` `last`, `string` `data` `number` `name` `local-name`, `contains` `substring` `concat` `string-join` `matches` `replace` `tokenize`, `not` `empty` `exists` `distinct-values` `deep-equal`, `round` `floor`, `year-from-date` `current-date` ... |
| before it | `declare namespace p = "uri";`, `declare default element namespace "uri";`, `declare boundary-space preserve;` |

- What XQuery has and is not there is an error that says so: functions and variables of one's own,
  `typeswitch`, `validate`, modules, `doc()` and what else reads a file or an address.
- An expression is a literal, read with the statement: one that is no XQuery is an error before
  anything runs (`10608`), one that fails while it is evaluated is `10000`. The message has XQuery's
  own code: `division by zero (FOAR0001)`.
- What a node has is untyped: compared with a number it is one, compared with a text a text. Two
  nodes are compared as texts, where XPath 1.0 has numbers for `<` (PostgreSQL's `xpath()`):
  `@a < @b` finds `"10"` less than `"9"`. Write `number(@a) < number(@b)`.
- Integers and decimals are exact, as SQL's; a text's order is that of its characters.
- The prefixes `xs`, `xsi`, `fn`, `xml`, `local` and `sqlxml` are declared, and those of
  [`XMLNAMESPACES`](#xml-of-rows-and-values) around it; its default is that of elements' names:

  ```sql
  WITH XMLNAMESPACES('http://x.y' AS "p", DEFAULT 'http://z')
  SELECT XMLEXISTS('/a/p:b' PASSING BY REF XML '<a xmlns="http://z"><b xmlns="http://x.y"/></a>');
  -- 1
  ```

#### Tables as XML

```sql
CREATE TABLE city (id INTEGER PRIMARY KEY, name VARCHAR(9), pop INTEGER);
INSERT INTO city VALUES (1, 'Rome', 28), (2, 'Oslo', NULL);
SELECT table_to_xml('city', TRUE, FALSE, '');
-- <city xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
--
-- <row>
--   <id>1</id>
--   <name>Rome</name>
--   <pop>28</pop>
-- </row>
--
-- <row>
--   <id>2</id>
--   <name>Oslo</name>
--   <pop xsi:nil="true"/>
-- </row>
--
-- </city>
SELECT query_to_xml('SELECT name FROM city WHERE id = 1', FALSE, TRUE, 'http://x.y');
-- <row xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns="http://x.y">
--   <name>Rome</name>
-- </row>
```

The standard has rules for this mapping and no syntax; the functions are PostgreSQL's.

| Function | Gives |
|---|---|
| `table_to_xml(table, nulls, tableforest, targetns)` | the rows of a table or view, its name a text as SQL writes it: `'main.city'`, `'"a b"'` |
| `query_to_xml(query, nulls, tableforest, targetns)` | the rows of a `SELECT`, which sees the tables, not the statement around it, and has no parameters |
| `cursor_to_xml(cursor, count, nulls, tableforest, targetns)` | the next `count` rows of an open cursor |
| `table_to_xmlschema`, `query_to_xmlschema`, `cursor_to_xmlschema` `(x, nulls, tableforest, targetns)` | the XML Schema of that |
| `table_to_xml_and_xmlschema`, `query_to_xml_and_xmlschema` `(x, nulls, tableforest, targetns)` | both, the data naming the schema as `#` |
| `schema_to_xml`, `schema_to_xmlschema`, `schema_to_xml_and_xmlschema` `(schema, nulls, tableforest, targetns)` | the tables and views of a database, each in an element of its own or its rows so (`tableforest`), in one named after the database |
| `database_to_xml`, `database_to_xmlschema`, `database_to_xml_and_xmlschema` `(nulls, tableforest, targetns)` | all databases of the session so, in an element `flatql`; without `temp`, `flatql` and `information_schema` |

- `nulls`: a NULL is an element with `xsi:nil="true"`, else no element. `tableforest`: each row is
  an element named after the table (a query's `row`), else all are `<row>` in one (a query's
  `table`).
  `targetns`: the namespace of the elements, `''` for none. A NULL argument gives NULL.
- Values are written as in [`XMLELEMENT`](#xml-of-rows-and-values), and so are names, their `:` and
  all escaped. `WITH XMLBINARY HEX` around the call is for its binary strings and their type.
  An array's, a multiset's elements are `<element>`, a NULL among them always `xsi:nil`; a row's are
  its fields.
- The schema has the types with their lengths, as the standard says: `VARCHAR_9`, `NUMERIC_5_2`,
  `TIMESTAMP_WTZ_3`, `Array_3.INTEGER`, `Domain.flatql.main.pos`, `UDT.flatql.main.usd`. An
  `INTEGER` is an `xsd:long` up to 9007199254740991, what the column can have. PostgreSQL's
  schemas have no lengths and no `NOT NULL`, and with a `targetns` they do not find their own types.
- Columns of structured types, of references, of `XML(SEQUENCE)`, and of collections or rows with
  one, have no mapping: they are left out, with the warning event `column cannot be mapped to XML`
  (`01010`). A table with no other column is left out of its schema, a schema with no table out of
  the catalog.

#### XML schemas

```sql
CREATE XMLSCHEMA orders AS '
  <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="http://x.y/orders">
    <xs:element name="order">
      <xs:complexType>
        <xs:sequence><xs:element name="item" maxOccurs="unbounded"/></xs:sequence>
        <xs:attribute name="id" type="xs:positiveInteger" use="required"/>
      </xs:complexType>
    </xs:element>
  </xs:schema>';
SELECT xml_schema_name, xml_schema_element FROM information_schema.xml_schema_elements
WHERE xml_schema_target_namespace = 'http://x.y/orders';                       -- orders|order
DROP XMLSCHEMA orders;
```

The standard has registered XML Schemas and leaves how one is registered to the implementation; the
two statements are flatql's. PostgreSQL and SQLite have no such thing.

- The document is checked against the [XML Schema](https://www.w3.org/TR/xmlschema-1/) of schemas
  and by its rules: `invalid XML schema: ...` (`2200M`) says what is wrong. It is kept as written,
  in [`flatql.xmlschemas`](metadata.md#stored-flatql); its name is an object's of its database, in a
  transaction as any other, and may be an element of `CREATE SCHEMA`.
- `LOCATION` is a URI it is known by, never read: neither a file nor the network is looked at.
- `xs:import` and `xs:include` mean schemas registered before in the same database: an import the
  first one of that namespace, an include the first one with that `LOCATION`. One that is not there
  is an error for an include, and for an import once something of it is named. `DROP XMLSCHEMA` is
  refused while another schema uses it (`2BP01`); `CASCADE` drops that too.
- Always registered, in `information_schema`, are `xs` (`http://www.w3.org/2001/XMLSchema`, the
  schema of schemas), `xsi` (`http://www.w3.org/2001/XMLSchema-instance`) and `sqlxml`
  (`http://standards.iso.org/iso/9075/2003/sqlxml`).
- Supported is XML Schema 1.0: elements, attributes, groups, simple types with all facets, complex
  types with extension and restriction, substitution groups, wildcards, `xs:key`, `xs:keyref`,
  `xs:unique`. `xs:redefine` is an error that says so; what 1.1 adds (`xs:assert`,
  `xs:alternative`) is not known.
- `INFORMATION_SCHEMA` has them in [`XML_SCHEMAS`](metadata.md#information_schema),
  `XML_SCHEMA_NAMESPACES` and `XML_SCHEMA_ELEMENTS`. An element is not deterministic there when what
  is in it may depend on other schemas: it, or one below it, has a wildcard for any or other
  namespaces that is not `skip`, as each element of `xs:anyType` has.

`XMLVALIDATE` (6.20) checks a value against one, and gives the value with what the schema adds:

```sql
CREATE XMLSCHEMA stock LOCATION 'http://x.y/stock.xsd' AS '
  <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
    <xs:element name="item"><xs:complexType>
      <xs:attribute name="n" type="xs:integer" use="required"/>
      <xs:attribute name="unit" default="kg"/>
    </xs:complexType></xs:element>
  </xs:schema>';
SELECT XMLVALIDATE(DOCUMENT XML '<item n=" 5 "/>' ACCORDING TO XMLSCHEMA ID stock);
-- <item n="5" unit="kg"/>
SELECT XMLVALIDATE(DOCUMENT XML '<item/>');
-- validation failure: element "item": it has no attribute "n"
```

```
XMLVALIDATE(DOCUMENT | CONTENT | SEQUENCE x [according])
according: ACCORDING TO XMLSCHEMA {URI 'uri' | NO NAMESPACE} [LOCATION 'uri'] [element]
         | ACCORDING TO XMLSCHEMA ID [db.]name [element]
element:   [NAMESPACE 'uri' | NO NAMESPACE] [ELEMENT name]
```

- `DOCUMENT` wants one element, `CONTENT` any number of them, `SEQUENCE` a sequence of documents and
  elements; comments and processing instructions may be beside them, a text may not (`2201K`,
  `2201J`). `ID` and `IDREF` are looked at with `DOCUMENT` only.
- Without `ACCORDING TO` each element is checked by the schema of its namespace, the first one
  registered; without one it is an error (`2201L`). `URI` means a target namespace, `NO NAMESPACE` a
  schema that has none. `NAMESPACE` and `ELEMENT` say what the element is to be: another is an
  error (`2201Q`, `2201P`), and so is one the schema does not have (`2201M`, `2201N`).
- `validation failure: ...` (`2201R`) says what is wrong. A valid value to which nothing is added is
  the one given, its text as it was; else default attributes and texts are in it, and values have
  their spaces as their types want. The types found are not kept: XQuery sees text.
- A name is looked for in the current database and `temp`, in a view, a trigger, a routine or a
  `CHECK` in its own, as other names; `information_schema` has the ones always there. `DROP
  XMLSCHEMA` is refused while one of them names the schema, with `CASCADE` it drops it.

`x IS [NOT] VALID` (8.5) asks the same, with the same words after it:

```sql
CREATE TABLE goods (x XML CHECK (x IS VALID DOCUMENT ACCORDING TO XMLSCHEMA ID stock));
SELECT XML '<item n="5"/>' IS VALID DOCUMENT, XML '<item n="a"/>' IS VALID DOCUMENT;   -- 1, 0
SELECT XML '<a xmlns="http://no.schema"/>' IS VALID DOCUMENT;                           -- NULL
```

What `XMLVALIDATE` has an error for is false; but it is unknown when no schema is registered for a
namespace (and nothing else is wrong), as of a NULL. A schema, a namespace or an element named by
`ACCORDING TO` that is not there is an error here too.

A type may name a schema (6.1), with what `ACCORDING TO XMLSCHEMA` has, for a document or a content:

```sql
CREATE TABLE stored (id INTEGER, x XML(DOCUMENT(XMLSCHEMA ID stock)));
INSERT INTO stored VALUES (1, '<item n="5"/>');                        -- kept as it is written
INSERT INTO stored VALUES (2, '<item n="a"/>');
-- validation failure: attribute "n" of the element "item": "a" is no value of the type "integer"
SELECT CAST('<item n="5"/>' AS XML(DOCUMENT(XMLSCHEMA ID stock ELEMENT item)));
-- <item n="5" unit="kg"/>
```

- It may be wherever a type is: of a column, an element, a field, a domain, a distinct type, an
  attribute, a parameter, a result. The schema, and the element, must be there when the type is
  named; for a column, a domain or a type, in its own database.
- `CAST` gives what `XMLVALIDATE` does, and so do a parameter and a result; a value stored is
  checked by the same rules and its text left alone. The standard takes only values of the same
  type there (4.2.4), so that one is to be cast or validated first; here any XML is looked at.
- What a file has already is read as it is, and `ALTER COLUMN TYPE` looks at every row.
- `DROP XMLSCHEMA` is refused while something is declared with such a type; with `CASCADE` its
  columns, domains and types go too.

### Dates and times

```sql
CREATE TABLE events (name TEXT, day DATE, at TIMESTAMPTZ, length INTERVAL);
INSERT INTO events VALUES ('launch', '2024-01-31', '2024-01-31 08:00+08', '90 minutes');
SELECT at, at + length, day - DATE '2024-01-01' FROM events WHERE day > '2024-01-01';
-- 2024-01-31 00:00:00+00 | 2024-01-31 01:30:00+00 | 30
```

PostgreSQL's types (`date.c`, `timestamp.c`, `datetime.c`), with no time zone database: the
session's [time zone](#the-sessions-time-zone) is a fixed offset, UTC until it is set.

| Type | Holds | Its text |
|---|---|---|
| `DATE` | a day, 4713 BC to 5874897 AD | `2024-01-31`, `0044-03-15 BC` |
| `TIME [WITHOUT TIME ZONE]` | a time of day, to the microsecond (`24:00:00` too) | `08:05:00.5` |
| `TIMETZ`, `TIME WITH TIME ZONE` | a time of day and its offset from UTC | `08:05:00.5+05:30` |
| `TIMESTAMP [WITHOUT TIME ZONE]` | a day and a time, 4713 BC to 294276 AD | `2024-01-31 08:00:00` |
| `TIMESTAMPTZ`, `TIMESTAMP WITH TIME ZONE` | a point in time, kept in UTC | `2024-01-31 08:00:00+00` |
| `INTERVAL` | months, days and microseconds, each of its own sign | `1 year 2 mons -3 days +04:05:06.5` |

- A value is of its own type (`typeof()` gives `date`, `time`, `timestamp`,
  `timestamptz`, `interval`); its text is PostgreSQL's (`DateStyle` ISO, `IntervalStyle`
  postgres). The Lua API gives it as that text and takes text, which the column reads.
- Literals: `DATE '2024-01-31'`, `TIME '08:00'`, `TIMESTAMP '...'`, `TIMESTAMP WITH TIME ZONE
  '...'`, `TIMESTAMPTZ '...'`, `TIME WITH TIME ZONE '08:00+05:30'`, `INTERVAL '1 day'`,
  `INTERVAL '3' DAY`, `INTERVAL '1 day 2:03:04' DAY TO HOUR` (no field below `HOUR` kept;
  `MINUTE TO SECOND` reads `1:30` as minutes and seconds). `CAST` reads text the same way.
- `INTERVAL` takes its fields and the digits of its seconds as a type too: `INTERVAL YEAR TO
  MONTH`, `INTERVAL DAY`, `INTERVAL DAY TO SECOND(3)`, `INTERVAL(2)`. A column of it, or a
  `CAST`, reads a number without a unit as its smallest field (`'5'` into `INTERVAL DAY` is
  5 days) and cuts a value to its fields: none below the smallest is kept, those above are.
- The first field takes its most digits (the standard's F052): `INTERVAL '100' DAY(3)`,
  `INTERVAL DAY(3) TO SECOND(2)`, `SECOND(3, 2)` with those of the fraction second. A value
  that needs more is an error (`interval field value out of range: "100 days" has more than 2
  digits`). Without them nothing is checked, as in PostgreSQL (the standard has 2 then).
  `SECOND(p)` alone is the digits of the fraction, on purpose, as in PostgreSQL; in the standard
  it is those before the point.
- `(a - b) DAY TO SECOND` is the difference of two datetimes in these fields, cut to the
  smallest: `(TIMESTAMP '2020-01-03 12:30:00' - TIMESTAMP '2020-01-01 10:00:00') DAY TO HOUR`
  is `2 days 02:00:00`. In `YEAR`, `MONTH` or `YEAR TO MONTH` it is that between their years
  or months, whatever the days: `(DATE '2020-03-01' - DATE '2020-01-31') MONTH` is 2 months.
  The parentheses are needed. After any other expression in parentheses the fields cut an
  interval, but a single word that ends a select list's item is an alias: `SELECT (x) DAY`
  names the column, `SELECT (a - b) DAY` is a difference in days (an error for numbers; write
  `AS day` for the name).
- Text read: an ISO 8601 date (`2024-01-31`, `20240131`), a time (`08:05`, `08:05:30.25`, `8:5`;
  `05:30.25` is minutes and seconds; past six digits a fraction is rounded half to even), both
  (separated by `T` or a space), an offset (`Z`, `UTC`, `+08`, `+08:00`, `-0330`), `BC`;
  `epoch`, `infinity`, `-infinity`; for a time `allballs`. A `TIMESTAMP` ignores an offset, as
  PostgreSQL's; a `TIMESTAMPTZ` or a `TIMETZ` without one is in the session's zone. A zone's
  name is `time zone "Europe/Paris" not recognized`; text that is none is `invalid input syntax
  for type date: "x"`, a field out of range `date/time field value out of range: "2024-02-30"`.
- Intervals read numbers with units (`1 year 2 mons`, `1.5 hours`, `3d`: microseconds to
  millennia, PostgreSQL's names), a time (`-01:30:00`), SQL's years-months (`1-2`, 1 year
  2 months), `@` first and `ago` last, or ISO 8601's `P1Y2M3DT4H5M6S`. A number without
  a unit is days before a time or a number of hours (`'3 4:05:06'`, `'2 3 hours'`), else
  the qualifier's smallest field (`INTERVAL '3 4' DAY TO HOUR` is 3 days 4 hours), else
  seconds; a field given twice is an error. A fraction goes down: half a month is 15
  days, half a day 12 hours; a fraction of a year is months.
- A column of one stores its values and reads text as one: `'2024-01-31'` into a `DATE`
  is a date; text that is none, a number, or a value of a kind it would lose (a
  `TIMESTAMP` into a `DATE`) is refused (`cannot store TEXT value in date column t.d`). A
  file holds the text PostgreSQL's JSON gives (`2024-01-31T08:00:00`, `...+00:00`): see
  [Schema and types](schema-and-types.md#dates-and-times-in-the-files).
- `CAST` converts text, and between the kinds as PostgreSQL: a date to a timestamp, a timestamp
  to a date or a time, a timestamp to `TIMESTAMPTZ` and back (in the session's zone), a time to
  an interval and back; to `TEXT` its text, to `JSON` a string of its ISO 8601 text
  (`2024-01-31T08:00:00`). An infinite timestamp has no time (NULL). A number is none (`cannot
  cast type integer to date`), nor is one of them a number.
- Comparisons: a `DATE`, a `TIMESTAMP` and a `TIMESTAMPTZ` are on one time line (a date is
  its midnight); text beside one reads as its type, so `day = '2024-01-31'` works, with
  an index too, and `make_date(2024, 1, 31) = '2024-01-31'`: text that is none is an error
  beside a column, a literal or a `CAST`, and equals no other date/time value. An
  interval's month is 30 days (`INTERVAL '1 mon' = INTERVAL '30 days'`). `ORDER BY`,
  `GROUP BY`, `DISTINCT`, `min`, `max` and indexes use that order.
- Operators (PostgreSQL's): `date ± integer` (days), `date - date` (an integer), `date +
  time`, a date, timestamp or time `±` an interval (months on the calendar: `DATE
  '2024-01-31' + INTERVAL '1 month'` is February 29), `timestamp - timestamp` (an
  interval of days and time), `time - time`, `interval ± interval`, `- interval`,
  `interval * number`, `interval / number`. Text beside one is read as PostgreSQL reads
  an unknown literal: as the other side's type when the operator takes two of it, else
  as an interval (`TIMESTAMP '2024-01-31' + '1 day'`). Others are `operator does not
  exist: date + date`. `sum` and `avg` of intervals give an interval.
- All of it is exact: days, microseconds and months are integers, never a REAL. An
  interval's microseconds are limited to ±(2^53−1), some 285 years (PostgreSQL's go to
  292 thousand): past them, `interval out of range`.
- Functions (PostgreSQL's; [Functions](functions.md#postgresqls-datetime-functions)):
  `EXTRACT(field FROM x)`, `date_part`, `date_trunc`, `age`, `justify_days`,
  `justify_hours`, `justify_interval`, `make_date`, `make_time`, `make_timestamp`,
  `make_timestamptz`, `make_interval`; `x AT TIME ZONE zone` and `x AT LOCAL`, a zone
  being UTC, a fixed offset or an interval (`'+08'` is POSIX's, UTC−8; `INTERVAL
  '+08:00'` is UTC+8).
- `CURRENT_DATE` is a `DATE`, `CURRENT_TIME` a `TIME WITH TIME ZONE` and `CURRENT_TIMESTAMP` a
  `TIMESTAMPTZ`, with the clock's milliseconds unless a precision is given
  (`CURRENT_TIMESTAMP(0)`). A `TEXT` column stores SQLite's text of them, to the second and in
  UTC (`2024-01-31 08:00:00`): a `DEFAULT CURRENT_TIMESTAMP`, an `INSERT` or an `UPDATE` writes
  what the rows from before have. With a precision, or in any other expression
  (`CURRENT_TIMESTAMP || ''`), the text is the value's (`2024-01-31 08:00:00.123+00`).
- SQLite's `date()`, `time()`, `datetime()`, `julianday()` and `strftime()` stay SQLite's:
  they give TEXT, and read a date/time value as its text.
- A precision (`TIME(0)`, `TIMESTAMP(3)`, `INTERVAL(1)`, 0 to 6; above 6 is 6) rounds the fractional
  seconds halfway away from zero, as PostgreSQL's, in `CAST`, a typed literal and a
  column of that type: `CAST(TIME '23:59:59.9' AS TIME(0))` is `24:00:00`.
- Not taken: an infinite interval (PostgreSQL 17's) is not; time zones' names and abbreviations
  other than UTC's are not (no time zone database); `now()` and the input `'now'`, `'today'` are
  not (`CURRENT_TIMESTAMP` is the statement's time); SQLite's `DATETIME` holds an INTEGER or a
  REAL, as there.

### The session's time zone

```sql
SET TIME ZONE INTERVAL '+05:30' HOUR TO MINUTE;
SELECT TIMESTAMPTZ '2024-01-31 20:00', CAST(TIMESTAMPTZ '2024-01-31 20:00Z' AS DATE);
-- 2024-01-31 20:00:00+05:30 | 2024-02-01
SET TIME ZONE LOCAL;
SELECT TIMESTAMPTZ '2024-01-31 20:00+05:30';         -- 2024-01-31 14:30:00+00
```

`SET TIME ZONE` (the standard's F411) gives the session an offset, at most 14 hours from UTC
(else `time zone displacement out of range`, `22009`); `LOCAL` is the one it began with, UTC.
PostgreSQL's other forms are taken too: `DEFAULT`, a number of hours (`5.5`, `'+08'`), and a text
as `AT TIME ZONE` takes it (`'UTC'`; `'+08:00'` is POSIX's, UTC−8). There are no names
(`'Europe/Paris'`), so no daylight saving time.

- A `TIMESTAMPTZ` is a point in time and keeps no offset of its own, as PostgreSQL's (the
  standard's would keep the one it was written with). The session's zone decides its text, its
  fields (`EXTRACT`, `date_trunc`, `age`, `CAST ... FORMAT`), its date and time in a `CAST`,
  what day it is when months or days are added, and what a `DATE` or a `TIMESTAMP` beside it
  means.
- A `TIME WITH TIME ZONE` (`TIMETZ`) does keep its offset, and every operation keeps it: `TIMETZ
  '23:00+05' + INTERVAL '3' HOUR` is `02:00:00+05`. Two of them compare by their time in UTC, then,
  as PostgreSQL's, by the offset, the one farther west being the greater: `TIMETZ '10:00+05' =
  TIMETZ '05:00+00'` is false (true in the standard). A `TIME` beside one, or `CAST` to one, is in
  the session's zone; `CAST` to `TIME` takes the offset away. A date plus a `TIMETZ` is a
  `TIMESTAMPTZ`; the difference of two is taken only with an interval's fields, `(a - b) HOUR TO
  MINUTE`; `x AT TIME ZONE zone` is the same time at that zone's offset.
- `x AT TIME ZONE zone` is PostgreSQL's: it gives a `TIMESTAMP` for a `TIMESTAMPTZ` and the other
  way round; in the standard the result has a time zone always.
- `CURRENT_DATE`, `CURRENT_TIME`, `LOCALTIME` and `LOCALTIMESTAMP` are in it, and so are a
  `CHECK` and a `DEFAULT`. A row given to a program or shown keeps the zone of the statement
  that made it.
- It is the session's alone: another one of the same directory is not changed, and
  `ROLLBACK` does not undo it (nor `SET PATH`).
- Files do not depend on it: they hold a `TIMESTAMPTZ` in UTC. A generated column, an index's
  expression and its `WHERE` are always computed in UTC (PostgreSQL refuses those that depend on
  the zone), and a query in another zone does not use such an index. The text of a `TIMESTAMPTZ`
  stored in a `TEXT` column is the session's.
- SQLite's `date()`, `datetime()` and the like stay in UTC.

### CAST ... FORMAT

```sql
CAST('02.01.2024' AS DATE FORMAT 'DD.MM.YYYY')                       -- 2024-01-02
CAST(DATE '2024-01-02' AS VARCHAR(10) FORMAT 'DD.MM.YYYY')           -- 02.01.2024
CAST('2:05 P.M.' AS TIME FORMAT 'HH12:MI A.M.')                      -- 14:05:00
CAST(TIMESTAMP '2024-01-02 03:04:05.25' AS TEXT FORMAT 'HH24:MI:SS.FF3')   -- 03:04:05.250
```

The standard's datetime templates read a text as a date or time, and write one as text (the
[path language](functions.md#the-path-language)'s `datetime('...')` takes them too).

| In a template | |
|---|---|
| `YYYY`, `YYY`, `YY`, `Y` | the year, or its last digits |
| `RRRR`, `RR` | the year; read with two digits, of the century nearest to now |
| `MM`, `DD`, `DDD` | month, day of the month, day of the year |
| `HH24`; `HH12` or `HH`, with `A.M.` or `P.M.` | hour |
| `MI`, `SS`, `SSSSS`, `FF1` to `FF9` | minute, second, second of the day, fraction of a second |
| `TZH`, `TZM` | the time zone's hours (with a sign) and minutes |
| `-` `.` `/` `,` `'` `;` `:` space, `"text"` | themselves (`"text"` is PostgreSQL's) |

- The case of the elements is free. The template is a literal. An element cannot be there
  twice, or with one that says the same (`DDD` with `MM`), or be of what the type has not
  (`HH24` for a `DATE`): an error, as is a text that does not match.
- Digits of the year that are not there are the current year's, a month that is not there the
  current one, a day the first, a time midnight. Such a template is an error in a `CHECK`, a
  generated column and an index.
- Before a delimiter a number may have fewer digits (`2.1.2024`); before another number it has
  all.
- Fractions keep 6 digits. A `TIMESTAMP WITH TIME ZONE` is written in UTC, the session's
  zone.
- SQLite and PostgreSQL have no `CAST ... FORMAT` (PostgreSQL has `to_char`, `to_date` and
  `to_timestamp`, whose templates have more elements).

### UPDATE ... FROM, ORDER BY and LIMIT

```sql
UPDATE stock SET qty = qty + d.qty
  FROM deliveries AS d WHERE d.item = stock.item;
DELETE FROM log ORDER BY at LIMIT 100;     -- the 100 oldest
UPDATE queue SET taken = TRUE WHERE NOT taken ORDER BY id LIMIT 1 RETURNING id;
```

- `UPDATE ... FROM` joins the target with the tables of `FROM` (tables, views,
  subqueries, CTEs, joins); `WHERE` and `SET` see them all, `RETURNING` only the target.
  A target row the join finds twice changes once, with one of its rows (SQLite: an
  arbitrary one; flatql: the last). Several tables in `FROM` are joined first, the target
  after them, as SQLite does: their `ON` clauses do not see the target, and a `RIGHT
  JOIN` among them keeps its rows. The target may not be in `FROM` again under the same
  name (`target object/alias may not appear in FROM clause: t`); with an alias it may.
- `ORDER BY` and `LIMIT` (SQLite's, when compiled with
  `SQLITE_ENABLE_UPDATE_DELETE_LIMIT`) pick the rows to change: those `WHERE` keeps,
  sorted, then `LIMIT` and `OFFSET` as a `SELECT`'s. They come after `RETURNING`. The
  rows are then changed (and returned) in the table's order, not the `ORDER BY`'s. With
  `FROM`, each target row counts once. A number in `ORDER BY` is a column of SQLite's
  `SELECT rowid, set values ...`: 1 is the `INTEGER PRIMARY KEY` (the row's place in
  the table without one).
- Errors as SQLite's: `ORDER BY without LIMIT on DELETE`, `datatype mismatch` for a
  `LIMIT` that is not an integer, `misuse of aggregate: count()` in `ORDER BY`.

## The standard's syntax

SQLite refuses the statements below; flatql runs them as PostgreSQL does (its `gram.y`, its
executor and its regression tests are the reference). Everything else in them (names,
types, comparisons, collations) behaves as in the rest of flatql.

### OFFSET and FETCH FIRST

```sql
SELECT title FROM posts ORDER BY at DESC OFFSET 20 ROWS FETCH NEXT 10 ROWS ONLY;
SELECT name, score FROM runs ORDER BY score DESC FETCH FIRST 3 ROWS WITH TIES;
SELECT * FROM log ORDER BY at LIMIT ALL OFFSET 100;
```

- A `SELECT` ends with SQLite's `LIMIT n [OFFSET m | , m]`, or with the standard's
  `OFFSET m [ROW | ROWS]` and `FETCH FIRST | NEXT [n] ROW | ROWS ONLY | WITH TIES`, each
  optional and in either order. `LIMIT n` may stand for the `FETCH` clause, and
  `LIMIT ALL` is no limit, as in PostgreSQL. `FIRST` and `NEXT`, `ROW` and `ROWS` are
  the same; `FETCH`'s count left out is 1. A count behaves as `LIMIT`'s: an integer, a
  negative limit is none and a negative offset 0 (PostgreSQL refuses negative counts), a
  value that is not an integer is `datatype mismatch`.
- `WITH TIES` also gives the rows after the last that are equal to it in every `ORDER BY`
  term; it needs an `ORDER BY` (`WITH TIES cannot be specified without ORDER BY
  clause`), and is refused in a recursive CTE's query with `UNSUPPORTED`.
- `UPDATE` and `DELETE` keep SQLite's `LIMIT` only.
- Without an `ORDER BY` or a window function the rows after the limit are not computed, also
  those of a subquery in `FROM`, of a view and of a `DISTINCT`, as in SQLite and PostgreSQL:
  `SELECT i FROM (SELECT id AS i, 1 / (3 - id) FROM t) LIMIT 1` gives a row though the third
  would divide by zero.
- `FROM t OFFSET 5` reads `OFFSET` as the clause, not as an alias of `t`, when an
  expression follows it; so does `FETCH` before `FIRST` or `NEXT`. SQLite fails on both
  (a name after an alias), so nothing it runs changes.

### Column names in FROM

```sql
SELECT n, sq FROM (VALUES (1, 1), (2, 4), (3, 9)) AS squares (n, sq);
SELECT k, v FROM json_each('{"a": 1}') AS j (k, v);
SELECT r.runner, b.best FROM runs AS r
  JOIN (SELECT course, min(seconds) FROM runs GROUP BY course) AS b (course, best) USING (course);
```

- `AS alias (names)` after a table, a view, a CTE, a subquery, `VALUES`, a table-valued
  function or joins in parentheses renames its columns, in order: the query sees them by
  those names only. Fewer names than columns leave the rest as they were; more fail
  (`table "s" has 1 columns available but 2 columns specified`), as in PostgreSQL. The
  alias is required (`AS` is not).
- A table so named is read as `(SELECT * FROM table) AS alias (names)`, its `INDEXED BY`
  inside; `ALTER TABLE ... RENAME COLUMN` still renames a column that the list leaves its
  name.

### The simplified accessor

```sql
SELECT o.doc.customer.name, o.doc.lines[0].sku, o.doc.lines.qty FROM orders o
WHERE o.doc.total.decimal() > 100;
```

The standard's short form for what is in a JSON column, after the column's name with its
table's: `.member`, `.'any text'`, `.*` (every member), `[0]`, `[1 to last]`, `[*]`
(elements, from 0), `.method()`.

- It is `JSON_QUERY(o.doc, 'lax $."customer"."name"' WITH CONDITIONAL WRAPPER)`: JSON; an
  array when the path finds several items; NULL when it finds none.
- An item method at the end gives a value of its type, as `JSON_VALUE` does, NULL when it
  cannot: `integer()`, `bigint()`, `decimal(5, 2)`, `number()`, `double()`, `string()`,
  `boolean()`, `date()`, `time()`, `timestamp()`, `size()`, `type()`
  ([all of them](functions.md#the-path-language)).
- A member's name is taken as it is written, quoted or not: `t.doc.Name` is not
  `t.doc.name`. A keyword is quoted (`t.doc."order"`). The column is a name as elsewhere.
- `doc.name` is the column `name` of a table `doc`: the table's name is needed. `a.b.c` is the
  column `c` of the table `b` in the database `a` if there is one, else the member `c` of
  `a.b`; `main.t.doc.name` works too.
- `SELECT t.c [1]` is a subscript when `c` is JSON, else the alias `1`, as in SQLite.
- The result column's name is that of the last member.
- It only reads: `UPDATE ... SET` takes `json_set`. An index's expression has no table's name:
  there it is `JSON_VALUE(doc, '$.name')`.

### LATERAL and WITH ORDINALITY

```sql
SELECT t.team, f.runner FROM teams AS t,
  LATERAL (SELECT runner FROM runs WHERE runs.team = t.team ORDER BY seconds LIMIT 2) AS f;
SELECT t.team, f.runner FROM teams AS t
  LEFT JOIN LATERAL (SELECT runner FROM runs WHERE runs.team = t.team LIMIT 1) AS f ON true;
SELECT place.ordinality, place.value FROM json_each('["cho", "ben"]') WITH ORDINALITY AS place;
```

- `LATERAL (SELECT ...)` (or `(VALUES ...)`) reads the FROM terms before it, as a
  correlated subquery reads its outer query: its rows are made again for each row of
  those it reads, and joined with that row. A name is looked for in the subquery, then in
  those terms, then in the queries outside (PostgreSQL's order). Without `LATERAL`, a
  subquery in FROM sees only the queries outside (`no such column: t.a`, SQLite's error;
  PostgreSQL's is `invalid reference to FROM-clause entry`).
- An aggregate in it of only the query's own columns is refused (`aggregate functions are
  not allowed in FROM clause of their own query level`, PostgreSQL's); one of an outer
  query's columns is that query's, as in any subquery.
- `LEFT JOIN LATERAL ... ON true` keeps the rows it gives none for, with `NULL`s.
  `RIGHT` and `FULL` joins may not have a lateral term read their left side (`invalid
  reference to FROM-clause entry for table "t"`, PostgreSQL's).
- `LATERAL f(args)`: a table-valued function reads the terms before it already, so
  `LATERAL` changes nothing there.
- `LATERAL` is a word: a table named `lateral` is still one, unless a subquery or a
  function's call follows it (`FROM lateral f(a)` is no longer the table `lateral` with
  the alias `f` naming its column `a`).
- `f(args) WITH ORDINALITY` adds a last column, `ordinality`, numbering the function's rows
  from 1 for each call (as PostgreSQL's): `AS alias (names)` can name it with the others.
  The numbers count every row the function makes, so `WHERE` gives no comparison of its
  columns to the function to make fewer with ([Table-valued
  functions](#table-valued-functions)).
- `EXPLAIN QUERY PLAN` shows a lateral subquery as `CORRELATED MATERIALIZE`.

### Row pattern recognition

`MATCH_RECOGNIZE` in FROM (the standard's, SQL:2016; Oracle's and Trino's too, neither
SQLite's nor PostgreSQL's) finds runs of consecutive rows that match a pattern, as a regular
expression finds text, and gives a row for each:

```sql
SELECT * FROM ticker MATCH_RECOGNIZE (
  PARTITION BY symbol ORDER BY day
  MEASURES match_number() AS n, a.price AS start, last(b.price) AS low, last(c.price) AS high
  ONE ROW PER MATCH
  AFTER MATCH SKIP PAST LAST ROW
  PATTERN (a b+ c+)
  DEFINE b AS b.price < prev(b.price), c AS c.price > prev(c.price)
) AS v;   -- each fall of a price and the rise after it
```

```
t [AS a [(columns)]] MATCH_RECOGNIZE (
  [PARTITION BY column, ...] [ORDER BY column [ASC | DESC] [NULLS FIRST | LAST], ...]
  [MEASURES expr AS name, ...]
  [ONE ROW PER MATCH
   | ALL ROWS PER MATCH [SHOW EMPTY MATCHES | OMIT EMPTY MATCHES | WITH UNMATCHED ROWS]]
  [AFTER MATCH SKIP PAST LAST ROW | TO NEXT ROW | TO [FIRST | LAST] variable]
  PATTERN (pattern) [SUBSET variable = (variable, ...), ...] DEFINE variable AS condition, ...
) [[AS] alias [(columns)]]

pattern:  element ...  |  pattern | pattern
element:  (variable | (pattern) | () | {- pattern -} | ^ | $ | PERMUTE(pattern, ...))
          [quantifier [?]]
quantifier:  *  +  ?  {n}  {n,}  {n,m}  {,m}
```

- The rows of each partition are read in their order. From a row on, the pattern gives
  consecutive rows to its variables; a row can be a variable's when the variable's `DEFINE`
  condition is true for it, or it has none. Of several ways to match, the preferred is taken:
  the alternative written first, the most repetitions (with `?` after the quantifier the
  fewest), the order in which `PERMUTE` lists its elements. `^` and `$` are the partition's
  start and end.
- `ONE ROW PER MATCH`, the default, gives the columns of `PARTITION BY`, then the measures.
  `ALL ROWS PER MATCH` gives each row of a match: the columns of `PARTITION BY` and `ORDER BY`,
  the measures, the other columns. Two columns of one name are an error.
- What is in `{- -}` is matched, and counted by the measures, but `ALL ROWS PER MATCH` leaves its
  rows out.
- `AFTER MATCH SKIP` says where the next match may start: after the match's last row (the
  default), at its second row, or at the first or last (the default) row of a variable. To go
  to a variable without a row, or to the match's first row, is an error when it happens.
- A pattern may match no row (`x*`): such an empty match has a number and a row in the result,
  its measures are NULL and its counts 0. The search goes on at the next row. `ALL ROWS PER
  MATCH` shows the row it starts at, unless `OMIT EMPTY MATCHES`; `WITH UNMATCHED ROWS` also shows
  each row that is in no match, with all measures NULL (not with `{- -}`).
- In conditions and measures `x.c` is the column `c` of the last row given to `x` so far, and `c`
  of the last row of the match: in `DEFINE` the row in question. NULL without such a row.
  `first(x.c [, n])` and `last(x.c [, n])` count `n` rows (default 0) from the first or back from
  the last row of `x`; `prev(x.c [, n])` and `next(x.c [, n])` go `n` rows (default 1) back or on in
  the partition from the last row of `x`, `prev(first(x.c), 2)` from its first. The first
  argument is an expression over one variable's columns, `n` a constant.
- Any aggregate is over the rows of the variable its arguments name so far: `sum(x.c)`,
  `count(x.*)`; without a name, `count(*)`, over the match. `DISTINCT`, `FILTER`, `ORDER BY` and
  `WITHIN GROUP` go with it, and name the same variable. `classifier()` may be in it
  (`count(*) FILTER (WHERE classifier() = 'x')`); `prev`, `first` or another aggregate may not, nor
  it in one of them.
- `RUNNING` and `FINAL` before an aggregate, `first` or `last` say whether it sees the rows up to
  the one in question (the default) or the whole match: with `ALL ROWS PER MATCH`, `count(*)`
  numbers a match's rows and `FINAL count(*)` is their number. `FINAL` is not for `DEFINE`.
- `match_number()` counts the matches of a partition from 1. `classifier()` is the name of the
  variable a row was given to, `classifier(u)` that of `u`'s last row, spelled as in `PATTERN`.
  (The standard has it in upper case unless quoted: `'A'` for `a`.)
- `SUBSET u = (x, y)` names the rows of `x` and `y` together.
- Subqueries may be in conditions and measures; they and the clause itself do not see the
  variables, nor the columns of queries outside: these may be in the input, `(SELECT ... WHERE
  i = o.i) MATCH_RECOGNIZE (...)`. A join is taken as a query in parentheses.
- None of the words is reserved. `PATTERN`'s `{`, `}`, `^` and `$` are tokens only there.
- A pattern that does not match is given up in a time that grows with the rows when the
  conditions read their own row, `prev` and `next` only; with aggregates, `first` or other
  variables in them, a pattern of nested repetitions may try very many ways. `{n,m}` and
  `PERMUTE` are written out: a pattern of over 100,000 steps is an error (`the row pattern is
  too large`).

#### In a window

```sql
SELECT day, price, low OVER w AS low, count(*) OVER w AS days FROM ticker
WINDOW w AS (
  PARTITION BY symbol ORDER BY day
  MEASURES last(b.price) AS low
  ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING
  AFTER MATCH SKIP PAST LAST ROW
  PATTERN (a b+) DEFINE b AS b.price < prev(b.price)
);   -- at the first day of a fall its lowest price and its days, at the others NULL and 0
```

```
(... [ORDER BY ...] [MEASURES expr AS name, ...]
  ROWS BETWEEN CURRENT ROW AND CURRENT ROW | n FOLLOWING | UNBOUNDED FOLLOWING
  [AFTER MATCH SKIP ...] [INITIAL | SEEK]
  PATTERN (pattern) [SUBSET ...] DEFINE ...)
```

- From each row of a partition a match is looked for among the rows of its frame: one that begins
  at the row (`INITIAL`, the default) or the first there is (`SEEK`). `prev` and `next` do not
  leave the frame.
- Aggregates, `first_value`, `last_value` and `nth_value` over the window then read the rows of the
  match only; without a match, no row. `rank`, `lag` and the others that read no frame are as ever.
- `m OVER w` is the measure `m` at the match's last row, NULL without a match. It stands where a
  window function may.
- `AFTER MATCH SKIP` leaves rows out as in `MATCH_RECOGNIZE`: they have no match. With `TO NEXT ROW`
  every row is tried.
- The frame starts at `CURRENT ROW`, counts `ROWS`, and takes no `EXCLUDE`. `match_number()`,
  `^`, `$`, `()` and `ONE` or `ALL ROWS PER MATCH` are not for a window.
- With `n FOLLOWING`, or `prev` in a condition, each row's frame is searched anew.

The standard's text of these rules is not public as a whole. flatql follows ISO/IEC TR
19075-5:2016 as far as it is, and Oracle's and Trino's manuals. Not checked against the standard:
that two columns or measures of one name are an error; in a window, that `()` is refused, that
`{- -}` is taken without effect, that a match without rows has its measures computed (`count(*)` is
0), and that `SKIP TO NEXT ROW` with `SEEK` goes on after the row the search began at.

### IS JSON

```sql
x IS [NOT] JSON [VALUE | OBJECT | ARRAY | SCALAR] [{WITH | WITHOUT} UNIQUE [KEYS]]
```

Whether a text (or a blob's bytes) is JSON, of that kind, and without an object that has a
key twice (T821, T822; PostgreSQL's). NULL gives NULL; a number or another value is an
error.

```sql
CREATE TABLE raw (doc TEXT CHECK (doc IS JSON OBJECT WITH UNIQUE KEYS));
SELECT '[1, 2]' IS JSON ARRAY, '[1, 2,]' IS JSON, 'x' IS NOT JSON;   -- 1 | 0 | 1
```

- The text must be JSON as RFC 8259 defines it: no comments, no trailing commas, though a
  JSON column takes them. A value that is JSON already (such a column's) always is JSON.
- A column named `json` on the right of `IS` is written `"json"` or `t.json`; `json(...)`
  there is still the function.

### String forms and SIMILAR TO

```sql
SELECT substring(code FROM 4 FOR 3), trim(LEADING '0' FROM serial), position('-' IN code),
  overlay(phone PLACING '****' FROM 5 FOR 4) FROM parts;
SELECT name FROM parts WHERE code SIMILAR TO '(AB|CD)-[0-9]{3}%';
SELECT substring(code SIMILAR '%-#"[0-9]+#"%' ESCAPE '#') FROM parts;
```

- `SUBSTRING(s FROM a [FOR b])` (and `(s FOR b)`, `FROM` then 1) is PostgreSQL's: the
  characters from the a-th that exist up to the (a+b−1)-th, so `FROM -1 FOR 3` is the
  first character, where `substr(s, -1, 3)` counts from the end; a negative `b` is
  `negative substring length not allowed`. Text where a number goes is PostgreSQL's
  regular-expression and `SIMILAR` forms, refused (`UNSUPPORTED`): write `SIMILAR`, below.
- `TRIM([LEADING | TRAILING | BOTH] [chars] FROM s)` is `ltrim`, `rtrim` or `trim` of `s`
  and `chars`; `TRIM(LEADING s [, chars])` too. `POSITION(a IN b)` is `instr(b, a)`.
  `OVERLAY(s PLACING r FROM a [FOR b])` is `overlay(s, r, a [, b])`
  ([Functions](functions.md#scalar-functions)). `LEADING`, `TRAILING` and `BOTH` are words:
  a column of that name is one where no expression or `FROM` follows.
- `x [NOT] SIMILAR TO pattern [ESCAPE c]` matches all of `x` with PostgreSQL's
  meaning (regexp.c `similar_escape`): `%` any text, `_` any character, `|`, `*`, `+`,
  `?`, `{m}`, `{m,}`, `{m,n}`, `( )` and `[...]` (ranges, `^`, `[:alpha:]` and the other
  classes, ASCII) as in a regular expression; `.`, `^` and `$` are themselves. The escape
  is `\` unless given (`ESCAPE ''`: none); an escaped character is itself, or `\d`,
  `\s`, `\w` (and `\D`, `\S`, `\W`), `\n`, `\t`... as PostgreSQL's. It is case-sensitive
  whatever the collation, gives 1 / 0 as `LIKE`, and runs in time linear in the text (a
  matcher of flatql's own, no backtracking). A bad pattern is PostgreSQL's error
  (`invalid regular expression: parentheses () not balanced`).
- `SUBSTRING(s SIMILAR pattern ESCAPE c)` takes a part of `s`: the text of the pattern's part
  between two escaped double quotes, `'%#"[0-9]+#"%'` with `ESCAPE '#'`. The whole of `s` must
  match, else it is `NULL`; the part before is as short, then the middle as long as it can be.
  Without the quotes it is all of `s`, with one the rest of it (PostgreSQL's).

### Regular expressions

```sql
SELECT code FROM parts WHERE code LIKE_REGEX '^(AB|CD)-\d+$' FLAG 'i';
```

`x [NOT] LIKE_REGEX pattern [FLAG flags]` is true when the pattern matches a part of `x` (1 / 0,
as `LIKE`; `NULL` when one of the three is). The pattern is any text, a column too. The same
patterns are in a [JSON path's](functions.md#the-path-language) `like_regex`. They are the
standard's, which are [XQuery's](https://www.w3.org/TR/xpath-functions-31/#regex-syntax):

| | |
|---|---|
| `.` | any character but a newline |
| `a\|b`, `(...)`, `(?:...)` | one or the other (the first that matches), a group, one that is not counted |
| `*` `+` `?` `{n}` `{n,}` `{n,m}` | how often: as much as possible; with a `?` after it as little |
| `^`, `$` | the text's beginning and end |
| `[a-z_]`, `[^a-z]`, `[a-z-[aeiou]]` | one of these, none of these, these without those |
| `\d`, `\s`, `\w` | a decimal digit, white space, a character that is not punctuation, a separator or a control; `\D`, `\S`, `\W` the others |
| `\i`, `\c` | what an XML name begins with, what is in one; `\I`, `\C` |
| `\p{Lu}`, `\p{IsGreek}` | a Unicode category (`L`, `Lu`, `Nd`, ...) or block; `\P{...}` the others |
| `\n`, `\r`, `\t`; `\.`, `\(` ... | a newline, return, tab; the character itself, of `\ \| . ? * + ( ) { } $ - [ ] ^` |
| `\1` | the text of the group 1 again |

The flags, in any order: `i` letters in either case; `s` `.` matches newlines too; `m` `^` and
`$` at every line; `x` white space in the pattern (outside brackets) is not part of it; `q` the
pattern is plain text.

- Four [functions](functions.md#functions-of-regular-expressions) count, find, take and replace
  what matches.
- Characters are Unicode's (17.0), also for `i`, whatever the collation is.
- Newlines are `\n`, `\r`, `\r\n` (one for `.` and `\s`), U+0085, U+2028 and U+2029.
- PostgreSQL's (`~`, and its `like_regex`) differ: there `_` is in `\w` and `+` is not; there
  are `\b`, `(?=...)` and `[[:alpha:]]`, errors here, no `[a-z-[aeiou]]`, `\p{...}` or flag `x`;
  the longest alternative matches.
- Time grows with the text's length times the pattern's, whatever the pattern; only one with a
  back-reference may take more, and stops with an error after 5 million steps
  ([limits](performance-and-limits.md#limits)).
- `REGEXP` is SQLite's operator for a function an application gives it: `no such function`.

### ANY, SOME and ALL

```sql
SELECT name FROM items WHERE price > ALL (SELECT price FROM items WHERE kind = 'tool');
SELECT name FROM items WHERE price <= ANY (SELECT budget FROM orders);
```

- `x op ANY (SELECT ...)` (`SOME` is the same) compares `x` with each row of the subquery
  by `op` (`=`, `<>`, `<`, `<=`, `>`, `>=`): true when one comparison is, else `NULL`
  when one is `NULL`, else false. `x op ALL (SELECT ...)`: false when one comparison is
  false, else `NULL` when one is `NULL`, else true. Without rows, `ANY` is false and
  `ALL` true. `x` may be a row value with as many columns as the subquery.
- Each comparison is `x op column` as written out: the affinities and collations of
  [Expressions](#expressions). `= ANY` is `IN` and `<> ALL` is `NOT IN`, and use their
  indexes.
- The subquery may be correlated, and `VALUES` or a `WITH` query. A list, `x = ANY (1,
  2)`, is not the standard's (PostgreSQL takes an array there): it is a call of a
  function `any`. `ANY` and `SOME` stay names elsewhere.

### INTERSECT ALL and EXCEPT ALL

```sql
SELECT item FROM ordered INTERSECT ALL SELECT item FROM shipped;  -- shipped, counted
SELECT item FROM ordered EXCEPT ALL SELECT item FROM shipped;     -- still to ship
```

- Of a row that the left side has m times and the right side n times, `INTERSECT ALL`
  keeps min(m, n) copies and `EXCEPT ALL` max(m − n, 0), as PostgreSQL. Rows are equal
  as for `INTERSECT` (`NULL` equal to `NULL`, each column's collation), and come sorted
  as theirs do; of equal rows, the left side's first ones are kept.
- `UNION DISTINCT`, `INTERSECT DISTINCT` and `EXCEPT DISTINCT` are `UNION`, `INTERSECT`
  and `EXCEPT`.

### Grouping sets

```sql
SELECT region, product, sum(amount) FROM sales GROUP BY ROLLUP (region, product);
SELECT region, product, sum(amount), grouping(region, product) FROM sales
  GROUP BY CUBE (region, product) ORDER BY grouping(region, product), region, product;
SELECT region, product, sum(amount) FROM sales
  GROUP BY GROUPING SETS ((region, product), (region), ());
```

- `GROUP BY GROUPING SETS (s1, s2, ...)` groups the rows once by each set of terms and
  gives the groups of each set in turn: in a row of a set, the `GROUP BY` terms the set
  does not have are `NULL`, and [`grouping()`](functions.md#aggregates) says which.
  `()` is the set of no terms: one group of all the rows, a row even without rows.
- `ROLLUP (a, b, c)` is `GROUPING SETS ((a, b, c), (a, b), (a), ())`; `CUBE (a, b)` is
  `GROUPING SETS ((a, b), (a), (b), ())`, every subset. In them, `(a, b)` is one unit.
  `GROUPING SETS` may hold `ROLLUP`, `CUBE` and `GROUPING SETS` again, their sets one
  after the other.
- Several items multiply: `GROUP BY a, ROLLUP (b, c)` is `GROUPING SETS ((a, b, c), (a,
  b), (a))`. A set seen twice gives its groups twice, unless `GROUP BY DISTINCT`. At most
  4096 sets (`too many grouping sets present (maximum 4096)`), as PostgreSQL.
- In the result, `HAVING` and `ORDER BY`, an expression that is a `GROUP BY` term (the
  same text, or the same column: `a` and `t.a`) is the group's value, `NULL` in a set
  without it, and so is such a column read by a subquery there; inside an aggregate's
  arguments it is each row's. A result column that a term names by its number or alias
  is that term's value. Other columns outside aggregates come from a row of the group, as
  in a plain `GROUP BY` (PostgreSQL refuses them).
- Without `ORDER BY`, the sets come in order and each set's groups sorted, as a plain
  `GROUP BY` gives them. Windows, `DISTINCT`, `ORDER BY` and `LIMIT` apply to all the
  rows.
- `ROLLUP`, `CUBE`, `GROUPING` and `SETS` are not keywords: they stay names elsewhere
  (`GROUP BY rollup` is a column).

### MERGE

```sql
MERGE INTO stock s USING delivery d ON s.item = d.item
WHEN MATCHED AND s.qty + d.qty = 0 THEN DELETE
WHEN MATCHED THEN UPDATE SET qty = s.qty + d.qty
WHEN NOT MATCHED THEN INSERT VALUES (d.item, d.qty)
WHEN NOT MATCHED BY SOURCE AND s.qty = 0 THEN DELETE
RETURNING merge_action(), s.*, d.qty;
```

PostgreSQL's (20devel's `NOT MATCHED BY SOURCE` and `RETURNING` included):

- The source (a table, a table-valued function, a subquery, a CTE) is read first, then
  joined with the target's rows by `ON`. A target row no source row matches is a `NOT
  MATCHED BY SOURCE` pair (only when the statement has such clauses), a source row no
  target row matches a `NOT MATCHED [BY TARGET]` one.
- Each pair takes the first `WHEN` clause of its kind whose `AND` condition holds, and
  none when none does. Its conditions and values read the pair as the join found it: the
  table as it was, not as earlier pairs left it. Rows inserted are not matched again.
- A target row matched by two source rows may be acted on once: a second `UPDATE` or
  `DELETE` of it is `MERGE command cannot affect row a second time` (`DO NOTHING` is no
  act).
- A clause sees both tables, but `NOT MATCHED [BY TARGET]` only the source and `NOT
  MATCHED BY SOURCE` only the target: a column of the other is `invalid reference to
  FROM-clause entry for table "t"`, and a name both have is the visible one's.
- Each act is an `INSERT`, `UPDATE` or `DELETE` of its row: constraints (each one's `ON
  CONFLICT`), defaults, generated columns, foreign keys and their actions, and the row
  triggers of that statement. A failure undoes the whole statement. `changes()` is the
  rows inserted, updated and deleted.
- `RETURNING` gives a row for each act: the target's columns as written (deleted), then
  the source's (NULL for `NOT MATCHED BY SOURCE`); `*` both tables', `t.*` one's;
  `merge_action()` is `'INSERT'`, `'UPDATE'` or `'DELETE'`, and elsewhere an error.
- Errors as PostgreSQL's: a clause after one of its kind without a condition
  (`unreachable WHEN clause specified after unconditional WHEN clause`), both tables of
  one name (`name "t" specified more than once`), `WITH RECURSIVE`, a view, a foreign or
  a system table as the target (`cannot execute MERGE on relation "v"`).
- Not taken: `OVERRIDING`, `RETURNING old.*` / `new.*`
  (PostgreSQL 18), an updatable view as the target.

### TRUNCATE

```sql
TRUNCATE orders, order_lines;
TRUNCATE customers RESTART IDENTITY CASCADE;
```

PostgreSQL's (`ExecuteTruncate`):

- Every row of each table goes at once; no `DELETE` trigger fires, and `changes()` stays
  as it was. A `ROLLBACK` brings the rows back.
- A table another table's foreign key names is truncated with it, else `cannot truncate a
  table referenced in a foreign key constraint`: the tables are checked, not their rows (an
  empty one counts). `CASCADE` adds those tables, and the tables that name them, with a
  notice for each (`truncate cascades to table "t"`). With foreign keys off nothing is
  checked.
- An `AUTOINCREMENT` table's next id follows its largest one, as after `DELETE FROM t`
  (`CONTINUE IDENTITY`, the default); `RESTART IDENTITY` starts it again at 1, and
  restarts the [sequences](#sequences) its columns own (identity and `SERIAL` ones) at
  their `START`, in the transaction: a `ROLLBACK` takes that back too.
- A table's [subtables](#subtables) are emptied with it, but for `ONLY (t)`; `*` changes nothing.
- Refused: a view (`"v" is not a table`), a foreign table (`cannot truncate foreign table
  "t"`: no wrapper truncates), a system table (`permission denied: "tables" is a system
  catalog`).

### CREATE TABLE ... LIKE

```sql
CREATE TABLE orders_2025 (LIKE orders INCLUDING DEFAULTS);
CREATE TABLE audit (at TIMESTAMP, LIKE orders, who TEXT);
```

The standard's `<like clause>` (PostgreSQL's `LIKE`): the columns of a table or view where
the clause stands, among the others, with their types, `NOT NULL` and collations. Options
add more:

- `INCLUDING DEFAULTS`: their `DEFAULT`s;
- `INCLUDING IDENTITY`: their identity, a new [sequence](#sequences) with the same options;
- `INCLUDING GENERATED`: their expressions (without it a generated column is an ordinary
  one).

`EXCLUDING` takes one back; the last one said holds. A view's columns are typed as `CREATE TABLE
... AS` types them. A domain, a type or a character set of the table's database stays that one,
`sales.price` in another database of the directory; from an attached one a domain gives way to its
base type, a character set to the built-in one, and a type is an error. Keys, `CHECK`s, indexes and
comments are not copied, and PostgreSQL's other options (`INCLUDING ALL`, `CONSTRAINTS`, `INDEXES`,
...) are `UNSUPPORTED`. A name met twice is `column "a" specified more than once`. Where SQLite
reads `LIKE t` as a column named `like` of type `t`, flatql reads the clause: such a column is
written `"like"`.

### COMMENT ON

```sql
COMMENT ON TABLE orders IS 'one row per order';
COMMENT ON COLUMN orders.total IS 'in cents';
SELECT obj_description('orders'), col_description('orders', 'total');
-- one row per order | in cents
```

PostgreSQL's (`comment.c`): a comment on a table, a view, a [materialized
view](#materialized-views), a foreign table, a column (of any of them), an index, a
trigger, a [sequence](#sequences), a [domain](#domains), a server or a foreign-data
wrapper. They are kept in
[`flatql.comments`](metadata.md#stored-flatql), and read there or with `obj_description`
and `col_description` ([Functions](functions.md#catalog-functions)).

- A comment replaces the object's last one; `IS NULL` or `IS ''` drops it. `ROLLBACK`
  undoes it.
- It goes with its object: renamed with it (`ALTER TABLE ... RENAME`, `RENAME COLUMN`,
  `ALTER SERVER ... RENAME TO`), dropped with it (`DROP`, `DROP COLUMN`, a `CASCADE`).
  A view's column is known by its name: after a `RENAME COLUMN` of its table changes that
  name, the comment no longer applies.
- The kind named must be the object's: `"v" is not a table`, `"t" is not a view`, `"t" is
  not a materialized view`, `"t" is not a foreign table`. A trigger is named with its
  table, as in PostgreSQL: `trigger "tr" for table "t" does not exist`. Not found: `no
  such table: t`, `no such index: i`, `column "c" of relation "t" does not exist`,
  `server "s" does not exist`.
- Of PostgreSQL's other objects, those flatql has not (a schema, a function, a type that
  is no domain, a constraint...) are a syntax error.

### Sequences

```sql
CREATE SEQUENCE order_no START WITH 1000;
CREATE TABLE orders (no INTEGER DEFAULT (nextval('order_no')), item TEXT);
INSERT INTO orders (item) VALUES ('tea'), ('cake');   -- no 1000, 1001
SELECT currval('order_no'), setval('order_no', 5000), nextval('order_no');
-- 1001 | 5000 | 5001
```

PostgreSQL's (`sequence.c`), with its messages: a counter that hands out each value once.
Read and set it with `nextval`, `currval`, `setval` and `lastval`
([Functions](functions.md#sequence-functions)), or take the next value with the standard's
`NEXT VALUE FOR order_no`; list the sequences in
[`flatql.sequence_list`](metadata.md#computed).

- **`NEXT VALUE FOR s`** takes one value for a row, however often the row has it: each
  `nextval('s')` is another value. A row is one of a `SELECT`'s result, of a `VALUES`, or one
  an `UPDATE`, a `MERGE` or `ON CONFLICT DO UPDATE` writes; the `DEFAULT`s of an inserted row
  share its value with its `VALUES`. A subquery's row is another row. In a `WHERE`, `GROUP
  BY`, `HAVING`, `ORDER BY` or `RETURNING`, where the standard has none, it is `nextval('s')`.

- **Options**: `AS` is `smallint`, `integer` or `bigint` (the default), whose range is
  flatql's integers', ±(2^53 − 1), not 64 bits. `INCREMENT` is 1 by default, and not 0.
  The bounds are 1 and the type's largest for an increasing sequence, the type's smallest
  and −1 for a decreasing one. `START` is the first bound by default. Past its last bound
  a sequence is an error (`nextval: reached maximum value of sequence "s" (n)`), or with
  `CYCLE` starts again at the other.
- **Outside transactions**: a value `nextval` hands out is committed at once, and
  `ROLLBACK` does not take it back, so a rolled back `INSERT` leaves a gap. `setval` is
  committed at once too. So two connections, or two processes, never get the same value.
  Each is a commit of one small file
  ([Transactions](transactions-and-concurrency.md#sequences)).
- **`CACHE n`** takes n values a commit; the connection hands them out, and those it did
  not hand out when it closes are skipped. Another connection's values are then not in
  order with its own.
- **ALTER SEQUENCE** changes the definition in the transaction. Its options other than
  `OWNED BY`, `RESTART` included, are undone by `ROLLBACK`, and so is what `nextval` and
  `setval` did after them in the transaction (alter_sequence.sgml: PostgreSQL makes the
  sequence a new file). After a committed change, every connection's `CACHE`d values are
  dropped. `RESTART` starts again at `START`, or at `WITH n`.
- **`OWNED BY table.column`** ties the sequence to a column of a table of its database:
  `DROP TABLE` and `DROP COLUMN` drop it, renaming them renames the link.
- **`DROP SEQUENCE`** is refused while a view, a function, a procedure, a trigger, a `CHECK` or a
  column's `DEFAULT` takes its values by name (`cannot drop sequence s because other objects depend
  on it`); `CASCADE` drops these, of a column the `DEFAULT` only. So is the `DROP` of the table or
  column that owns it. A name that is computed, `nextval('s' || 1)`, is not seen.
- **Names**: a sequence's name is a relation's, which no table, view or index may take
  (`relation "s" already exists`). `nextval('s')` looks in `temp`, then the current
  database; `'db.s'` names one, `'"S"'` keeps case as written. A table's name is `"t" is
  not a sequence`.
- **`TEMP`** sequences, and those of a `:memory:` database, keep their values in memory.
- A column's `DEFAULT` that calls `nextval` is written in parentheses, as SQLite's
  grammar wants a non-constant default. There, `nextval('s')` looks for `s` in the
  table's database first (PostgreSQL's default names the sequence by its oid).
- `CREATE SEQUENCE` takes `RESTART [WITH n]` too, as PostgreSQL does: the first value.

### Identity columns and SERIAL

```sql
CREATE TABLE tickets (id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY, what TEXT);
INSERT INTO tickets (what) VALUES ('leak'), ('noise');   -- ids 1, 2
INSERT INTO tickets VALUES (9, 'x');
-- cannot insert a non-DEFAULT value into column "id"
INSERT INTO tickets OVERRIDING SYSTEM VALUE VALUES (9, 'x');
CREATE TABLE notes (id serial PRIMARY KEY, body TEXT);
```

PostgreSQL's (the standard's `GENERATED ... AS IDENTITY`; `SERIAL` is PostgreSQL's own):

- An identity column has a [sequence](#sequences) of its own, made with it:
  `table_column_seq` (with 1, 2... after it when the name is taken), or its `SEQUENCE NAME`
  option; of the column's type, which must be `smallint`, `integer` or `bigint` (`int`,
  `int2`, `int4`, `int8`); with the options in parentheses, as `CREATE SEQUENCE`'s. The
  column is `NOT NULL` and has no `DEFAULT`. A row inserted without a value gets the
  sequence's next one.
- `GENERATED ALWAYS` takes no value from an `INSERT` (`cannot insert a non-DEFAULT value
  into column "id"`) unless `OVERRIDING SYSTEM VALUE`, nor from an `UPDATE` or `DO UPDATE`
  (`column "id" can only be updated to DEFAULT`). `GENERATED BY DEFAULT` takes one;
  `OVERRIDING USER VALUE` ignores the values given to either kind. `DEFAULT` among
  `VALUES` (in every row) and `SET id = DEFAULT` (the sequence's next value) are taken
  by both kinds.
- The sequence goes with the column: renamed with it, dropped with it or its table; `DROP
  SEQUENCE` refuses it (`cannot drop sequence t_id_seq because column id of table t
  requires it`), `ALTER SEQUENCE ... OWNED BY` too (`cannot change ownership of identity
  sequence`). `ALTER SEQUENCE` its other options.
- `ALTER COLUMN c ADD GENERATED ... AS IDENTITY [(options)]` makes a `NOT NULL` column
  without a default one (`column "c" of relation "t" must be declared NOT NULL before
  identity can be added`); `SET GENERATED ALWAYS | BY DEFAULT`, `SET` an option and
  `RESTART [WITH n]`, in any number, change it and its sequence; `DROP IDENTITY [IF EXISTS]`
  drops its sequence. Its `DEFAULT` and `NOT NULL` cannot be changed (`column "id" of
  relation "t" is an identity column`).
- `serial`, `bigserial` and `smallserial` (`serial4`, `serial8`, `serial2`) make an
  `integer`, `bigint` or `smallint` column, `NOT NULL`, with `DEFAULT
  (nextval('t_c_seq'))` and that sequence, owned by it. Unlike an identity column's, it
  may be dropped (its `DEFAULT` then fails), and the column takes any value.
- `ADD COLUMN` of either fills the rows there from the sequence, in their order.
- `TRUNCATE ... RESTART IDENTITY` restarts both kinds.

### Domains

```sql
CREATE DOMAIN posint AS integer CHECK (VALUE > 0);
CREATE DOMAIN tag AS text COLLATE nocase DEFAULT 'none' NOT NULL;
CREATE TABLE stock (item tag, qty posint);
INSERT INTO stock (qty) VALUES (-1);
-- value for domain posint violates check constraint "posint_check"
```

PostgreSQL's (`typecmds.c`, `domains.c`): a named type over a base type, with a
`DEFAULT`, a collation and constraints.

- A column declared with a domain's name stores its base type's values and takes its
  collation, which a `UNIQUE` and a `PRIMARY KEY` on it have too, and its `DEFAULT`, unless it
  has its own. Every value written to it passes the
  domain's constraints: `NOT NULL` (`domain tag does not allow null values`), then its
  `CHECK`s of `VALUE`, by name (`value for domain posint violates check constraint
  "posint_check"`; a `CHECK` that gives NULL passes). `CAST(x AS posint)` checks them too.
- A `CHECK` with a subquery (the standard's; not PostgreSQL's), such as `CHECK (VALUE IN
  (SELECT code FROM currencies))`, is computed as the others when a value is written or
  `CAST`; a statement that writes a table the subquery reads fails when a value stored in a
  column of the domain no longer passes. A constraint `NOT VALID` is not checked again so.
  The rest is as for [a table's](#check-constraints): its own database's tables, `DROP`,
  renames.
- They are no conflicts: `INSERT OR IGNORE` and `ON CONFLICT` do not skip them (the value
  fails as it is made one of the domain's, as in PostgreSQL). Rows read from a file are
  not checked, as a table's `CHECK`s are not; `CREATE TABLE` over an existing file
  checks them.
- A domain over a domain has its base's constraints too, checked first, and takes its
  `DEFAULT` and collation when it gives none.
- **In an array, a multiset or a row**: `posint ARRAY`, `ROW(n posint)`, `CAST(x AS posint
  ARRAY)`, a routine's parameter or result. Each element and field passes the domain's
  constraints, and one that is NULL its `NOT NULL`, as in PostgreSQL; the standard has only data
  types there, no domains (9075-2 6.1). The values are of the base type, without the domain's
  collation. A domain may be over such an array.
- A constraint without a name is `posint_check` (with 1, 2... after it when the name is
  taken) or `posint_not_null`. `CREATE DOMAIN` refuses what PostgreSQL does, with its
  messages: `UNIQUE`, `PRIMARY KEY`, `REFERENCES`, `GENERATED`, `DEFERRABLE`, `NO
  INHERIT`, two `DEFAULT`s, `NOT NULL` with `NULL` (`conflicting NULL/NOT NULL
  constraints`); a `CHECK` names only `VALUE`, but for the tables
  of a subquery (below).
- A domain is of a database, as its tables are. Its name is a type's there: not another
  domain's, a table's or a view's (PostgreSQL gives those a row type of their name), not
  one of flatql's types (`integer`, `text`, `date`...: a type is not qualified), not a type
  a column there already declares (the column would become one of the domain):
  `type "posint" already exists`. A table takes the domains of its database; a TEMP
  table TEMP's (`CREATE DOMAIN temp.d`), then main's. A statement's `CAST` takes TEMP's,
  then the current database's; one in a view, a routine or a trigger, and the types of a
  routine's parameters and result, those of the object's database, whichever is current.
  Another database's is named with it, wherever a type is: `CAST(5 AS shop.posint)`,
  `CREATE TABLE t (n shop.posint)` (not an attached file's in main's tables: `type
  "o.posint" is of another database`). No other type has a database: `type "shop.integer"
  does not exist`. `DROP SCHEMA` is refused while another schema's object names one of its
  domains; `CASCADE` drops that object.
- `ALTER DOMAIN ... ADD` a constraint checks the rows of every column of the domain and of
  the domains over it (`column "qty" of table "stock" contains values that violate the
  new constraint`), unless `NOT VALID`: `VALIDATE CONSTRAINT` checks them later. `SET NOT
  NULL` checks them too (`... contains null values`). They look into arrays, multisets and rows
  with the domain in them, where PostgreSQL refuses the `ALTER`. `SET DEFAULT` and `DROP DEFAULT`
  change the rows inserted later: a JSON or YAML record without the key, which read as the
  old `DEFAULT`, gets the key with that value.
- `RENAME TO` renames it where it is named: the columns' types, the domains over it, a `CAST`
  to it or a `RETURNING` in a view, a trigger, a routine, a `CHECK`, a `DEFAULT` or an index,
  and the types of a routine's parameters and result (PostgreSQL names a type by its oid).
- `DROP DOMAIN` is refused while a column or a domain uses it (`cannot drop type posint
  because other objects depend on it`); `CASCADE` drops those columns, as `ALTER TABLE ...
  DROP COLUMN` does (not a table's last), and those domains. A view, a trigger, a
  routine, a `CHECK`, a `DEFAULT` or an index that names it keeps it, `CASCADE` or not.
- `ALTER COLUMN ... TYPE posint` and `ADD COLUMN ... posint` check the rows there. An
  identity column cannot be of a domain (`identity column type must be smallint,
  integer, or bigint`, as in PostgreSQL).
- `CREATE TABLE ... AS` gives the column of a domain's values the domain's data type, without its
  constraints, as the standard says (PostgreSQL's has the domain); so does `LIKE` of a view. `LIKE`
  of a table keeps the domain.
- Domains are kept in [`flatql.domains` and
  `flatql.domain_constraints`](metadata.md#stored-flatql); `COMMENT ON DOMAIN`, read with
  `obj_description('posint', 'pg_type')`.

### Distinct types

```sql
CREATE TYPE usd AS decimal(10, 2);
CREATE TYPE eur AS decimal(10, 2)
  CAST (SOURCE AS DISTINCT) WITH to_eur CAST (DISTINCT AS SOURCE) WITH amount;
CREATE TABLE prices (item text, price usd, abroad eur);
INSERT INTO prices VALUES ('tea', 5, 4.5), ('pot', usd(20), to_eur(18));
SELECT item FROM prices WHERE price > usd(10);                -- pot
SELECT decimal(price) + 1, amount(abroad) FROM prices;        -- 6.00 | 4.50, 21.00 | 18.00
SELECT price + 1 FROM prices;    -- operator does not exist: usd + integer
SELECT price = 5 FROM prices;    -- operator does not exist: usd = integer
```

The standard's S011 (PostgreSQL and SQLite have none): a type of its own with the values of
a built-in one, its source, that is not mixed up with it. A [domain](#domains) is its base
type with constraints; a distinct type has no constraints, and is not its source.

- **Made of its source**: `usd(5)`, a function of the type's name, or the one `CAST (SOURCE
  AS DISTINCT) WITH` names instead; `CAST(5 AS usd)`. **Back**: a function of the source
  type's name (`decimal(price)`), or the one `CAST (DISTINCT AS SOURCE) WITH` names;
  `CAST(price AS decimal(10, 2))`. Another type is neither way (`cannot cast type usd to
  text`, `42846`) without [a cast of your own](#casts-of-your-own), but that any
  number makes a type over a number, and any string one over a string: laxer than the standard,
  where `usd(5)` would need a `decimal` argument.
- **Its values** compare with, and are sorted and grouped among, those of the type only, in
  its source's order. `NULL`, a parameter (`?`) and a column without a type go with every one.
  `count`, `grouping`, `min`, `max`, `any_value`, `coalesce`, `nullif`, `greatest`, `least`, `CASE`,
  `lag`, `lead`, `first_value`, `last_value`, `nth_value` and `percentile_disc` take them and
  give the type; every other operator and built-in function refuses them (`function sum(usd)
  does not exist`, `42883`): `sum(decimal(price))`; but one over an [array](#arrays) or a
  [multiset](#multisets) is one to what takes one. The arguments of `coalesce` and the like are
  of one type, also when they are arrays, multisets or rows with the type in them. `typeof` is
  that of the source's value.
- **Written to a column** of the type, a value of another type is converted, as to the source
  type; a value of a distinct type goes to a column of its own or of its source type only
  (`42804`). So does one a `DEFAULT` or a generated column gives, which `CREATE TABLE` checks,
  one written to a view, and one that goes to a column of `RETURNS TABLE`, an `OUT` parameter
  or the target of `FETCH ... INTO`; and `ALTER COLUMN price TYPE eur` needs a `USING` that
  makes an `eur` of a `usd`: `USING to_eur(decimal(price))`. A foreign key between columns of
  different ones is a mismatch.
- **Functions and procedures** have parameters and results of them, and are
  [overloaded](#overloading) by them. Such a parameter takes the type's values only, also
  when the function is the only one: `function with_tax(integer) does not exist`.
- **The name** is found as a domain's, then along the [SQL path](#sql-paths); `shop.usd` is
  the one of a database, `shop.usd(5)` its function. A table may have the name of a type, a
  domain not. A column's type is not an attached file's in main's tables (`type "o.usd" is of
  another database`).
- `CREATE TABLE ... AS`, `LIKE`, views, subqueries and the columns of `RETURNS TABLE` and
  `JSON_TABLE` keep the types. The files have the source's values.
- `DROP TYPE` is refused while something names the type or calls its function (`cannot drop
  type usd because other objects depend on it`, `2BP01`); `CASCADE` drops that: columns (not
  a table's last, a key's or an index's: it fails), views, triggers, routines, `DEFAULT`s and
  `CHECK`s, casts. `DROP SCHEMA` does the same for what other databases have of its types.
- The source is a built-in type or an [array](#arrays) of one: not a domain, nor a distinct
  type. `FINAL` may be written, as every one is; `ALTER TYPE usd RENAME TO eur` is the only
  [`ALTER TYPE`](#alter-type), and there is no `COMMENT ON TYPE`. `CREATE TYPE point AS (x integer,
  ...)` makes a [structured type](#structured-types).
- They are kept in [`flatql.types`](metadata.md#stored-flatql), and shown by
  `INFORMATION_SCHEMA.USER_DEFINED_TYPES`.

### Structured types

```sql
CREATE TYPE addr AS (street varchar(20), zip integer DEFAULT 1000) NOT FINAL;
CREATE TABLE people (name text, home addr);
INSERT INTO people VALUES ('Ann', NEW addr().street('Main').zip(1234)), ('Bob', addr());
SELECT name, home.zip(), home.street() FROM people;       -- Ann | 1234 | Main, Bob | 1000 | NULL
SELECT home FROM people WHERE name = 'Ann';               -- {"street":"Main","zip":1234}
UPDATE people SET home.street = 'Side' WHERE name = 'Bob';
SELECT name FROM people WHERE home = NEW addr().street('Side');                       -- Bob
```

The standard's S023, S025, S027, S028, S151, S161 and S261: a type whose values have attributes.
PostgreSQL's composite types are these without methods; SQLite has none. A [row type](#rows) is
written where it is used and is its fields; a structured type has a name, and is mixed up with no
other type.

- **`CREATE TYPE t AS (name type [DEFAULT x] [COLLATE c], ...)`**: the attributes, then, in any
  order and each once, `FINAL` or `NOT FINAL`, `INSTANTIABLE` or `NOT INSTANTIABLE`. The standard
  wants one of the first two, PostgreSQL has neither; a type without is `FINAL`. An attribute is of
  any built-in type, an array, a multiset or a row, or of a domain, a distinct or a structured type
  of the same database, not of a type of an extension. Its default is a literal, `NULL` or a value
  function such as `CURRENT_DATE`.
- **A value** is made by `NEW addr()`, or `addr()`: its attributes are their defaults, `NULL`
  without one. `NEW` finds the type also when a function has its name. A type `NOT INSTANTIABLE` has
  no values (`0A000`).
- **`x.zip()`** is an attribute, `NULL` when `x` is; **`x.zip(5)`** is `x` with another one, and of
  the type again, so that they follow one another. `x` is any expression: a column (`home.zip()`,
  `people.home.zip()`), an element of an array (`l[1].zip()`), a call, `(SELECT ...)` or another
  expression in parentheses. `x.zip` is the same as `x.zip()`, and `(x).*` all attributes, as of a
  row. `home.zip(...)` is a function of the database `home` when that has one named `zip`; the
  attribute is `(home).zip(...)` then.
- **`SET home.zip = 5`** is `SET home = home.zip(5)`. Both are an error when `home` is `NULL`: `null
  value substituted for mutator subject parameter` (`2202D`), where PostgreSQL's `SET` makes a value
  whose other attributes are `NULL`.
- **`IS NULL`** is true of `NULL` only, not of a value whose attributes are all `NULL` (in
  PostgreSQL it is, as of a row).
- **Compared** attribute by attribute, in their order, each by its type and collation; a `NULL`
  attribute equals another and comes after the others, as in PostgreSQL. So they have an order, are
  grouped and made `DISTINCT`, and may be a key's or an index's column. The standard has none of
  this for a type without an [ordering](#orderings) of its own. Another type beside one is an error
  (`operator does not exist: addr = integer`, `42883`), and the functions that take a value are
  those that take one of a [distinct type](#distinct-types).
- **`CAST`** makes one of a row with as many fields, each by its place (`CAST(ROW('Main', 5) AS
  addr)`), and of JSON or its text, by the attributes' names, the missing ones `NULL`; and JSON or
  text of one. A column takes the same. [Casts of your own](#casts-of-your-own) go to and from them
  too.
- **Columns, domains and others**: `addr ARRAY`, `addr MULTISET` and `ROW(a addr)` are types;
  [`UNNEST`](#arrays) gives the values as one column, where PostgreSQL gives one for each attribute.
  A domain is not made of one. Parameters and results of routines, `CREATE TABLE ... AS`, views and
  `DROP TYPE [CASCADE]` are as of distinct types; an attribute of a type keeps that, too, and a
  domain.
- A file has the value as a JSON object; Lua gets and gives a table by the attributes' names.
- An attribute may refer to a row of a table, `REF(t)`: [references](#references).
- They are kept in [`flatql.types`](metadata.md#stored-flatql), and shown by
  `INFORMATION_SCHEMA.USER_DEFINED_TYPES` and `ATTRIBUTES`.

#### Subtypes

```sql
CREATE TYPE person AS (name varchar(20)) NOT FINAL;
CREATE TYPE student UNDER person AS (school text) FINAL;
CREATE TABLE members (id integer PRIMARY KEY, who person);
INSERT INTO members VALUES (1, NEW person().name('Ann')),
  (2, NEW student().name('Bob').school('MIT'));
SELECT id, who.name() FROM members WHERE who IS OF (student);                       -- 2 | Bob
SELECT TREAT(who AS student).school() FROM members WHERE id = 2;                    -- MIT
SELECT who.SPECIFICTYPE FROM members WHERE id = 1;                -- "flatql"."main"."person"
```

`UNDER` makes a subtype of a type that is `NOT FINAL`, of the same database, with the attributes of
that type and its own after them, whose names must be others. PostgreSQL and SQLite have none.

- **A value of a subtype goes wherever its supertype is declared**: a column, an element, an
  attribute, a parameter. It stays what it is, with all its attributes, and `SET who.name = 'x'`
  keeps them. Of an expression only the attributes of its declared type are read: `who.school()` is
  an error (`42883`). A type `NOT INSTANTIABLE` is for that: it has values of its subtypes only.
- **`TREAT(x AS t)`** is `x` declared as the subtype `t`: an error when its value is not of `t` or a
  subtype of it (`0D000`). `CAST` goes the other way, and changes no value.
- **`x IS [NOT] OF (t, ONLY u, ...)`**: whether the value is of the type `t` or a subtype of it, or
  of `u` itself; `NULL` when `x` is. Each is the declared type of `x` or a subtype of it, or it is
  an error (`42809`).
- **`x.SPECIFICTYPE`**, or `x.SPECIFICTYPE()`, is the name of its value's own type, with the
  catalog's and the database's: text.
- `CASE`, `COALESCE`, `ARRAY[...]`, `UNION` and others over several types give the nearest supertype
  they share. Of two functions, `f(person)` and `f(student)`, a call takes the nearest to the
  declared type of its argument.
- **Two values of different types are not equal**, whatever their attributes. They are ordered by
  the attributes they share, then the one of the supertype comes first, then by the names of the
  types.
- In a file such a value has a member more with its type's name, where another type is declared:
  `{"_flatql_type":"student","name":"Bob","school":"MIT"}`. JSON that is cast, stored or a parameter
  may have it too; `CAST(who AS json)` and Lua's tables have the attributes only. Names that start
  with `_flatql_` are no attribute's.
- `DROP TYPE student` is an error while a type is under it, `CASCADE` drops that too; also, with
  `CASCADE` as well, while a column of a supertype has a value of it (`cannot drop type student
  because column who of table members has values of it`, `2BP01`).
- `INFORMATION_SCHEMA.DIRECT_SUPERTYPES` has the type each is under.

#### Methods

```sql
CREATE TYPE shape AS (name varchar(10)) NOT FINAL
  METHOD area () RETURNS decimal(8, 2),
  METHOD label (unit text) RETURNS text;
CREATE TYPE square UNDER shape AS (side integer) NOT FINAL
  CONSTRUCTOR METHOD square (s integer) RETURNS square SELF AS RESULT,
  STATIC METHOD unit () RETURNS square,
  OVERRIDING METHOD area () RETURNS decimal(8, 2);
CREATE METHOD area () FOR shape RETURN 0;
CREATE METHOD label (unit text) FOR shape RETURN SELF.name || ' ' || SELF.area() || unit;
CREATE METHOD area () FOR square RETURN SELF.side * SELF.side;
CREATE CONSTRUCTOR METHOD square (s integer) FOR square RETURN SELF.side(s).name('square');
CREATE STATIC METHOD unit () FOR square RETURN NEW square(1);
CREATE TABLE shapes (id integer PRIMARY KEY, s shape);
INSERT INTO shapes VALUES (1, NEW square(3)), (2, square::unit());
SELECT s.label('m') FROM shapes WHERE shapes.s.area() > 1;                 -- square 9.00m
SELECT (s AS shape).area() FROM shapes WHERE id = 1;                       -- 0.00
```

A method is a function that belongs to a structured type. PostgreSQL and SQLite have none.

- **`CREATE TYPE` specifies it**, last, after the other options: `[INSTANCE | STATIC | CONSTRUCTOR |
  OVERRIDING] METHOD name (param type, ...) RETURNS type`, then `SPECIFIC name`, `SELF AS RESULT`
  and the characteristics of a [function](#functions). Parameters have names and no defaults.
- **`CREATE METHOD` gives it its body**, that of a function: `RETURN expr` or `BEGIN ATOMIC ...
  END`. It names the specification by the parameters, whose names and types are the same, and `FOR
  type`, or `CREATE SPECIFIC METHOD` by its specific name. Until then a call is an error (`method
  shape.area has no body: CREATE METHOD makes it`, `42883`). `CREATE OR REPLACE METHOD` is flatql's.
- **`x.m(...)`** calls an instance method of the type of `x`, or of a supertype; `x.m` does without
  arguments. In the body `SELF` is `x`. A `NULL` gives `NULL`, and the body does not run. As with
  attributes, `x` is any expression.
- **`OVERRIDING`**: a subtype's own body for a method of its supertype, with the same parameters.
  The value's own type decides which one runs, whatever type `x` is declared of. **`(x AS
  t).m(...)`** is the one of the supertype `t`, and `f(x AS t)` calls the function `f` for a `t`.
- **`t::m(...)`** calls a `STATIC` method, which has no `SELF`.
- **`NEW t(...)`** with arguments calls a `CONSTRUCTOR` method: it has the type's name, returns it,
  is `SELF AS RESULT`, and its `SELF` is a new value of the defaults. `NEW t()` needs none.
- **`SELF AS RESULT`**: the result is of the type `x` is declared of, so that a method of the
  supertype gives a `student` for a `student`. A body that gives a value of another type than
  `SELF`'s is an error (`2200G`).
- **Several of a name** differ in their parameters' types, and a call takes one as of
  [functions](#overloading). None may be like another of the type or its supertypes, an attribute's
  own `zip()` and `zip(5)` included, nor like a function whose first parameter is the type
  (`42723`).
- **`DROP METHOD name (types) FOR t`** takes the body away, the specification stays. It is an error
  while something calls the method, `CASCADE` drops that. `DROP TYPE` is refused while its methods
  have bodies, `CASCADE` drops them.
- A [cast](#casts-of-your-own) may be one: `CREATE CAST (square AS integer) WITH METHOD m () FOR
  square`.
- They are kept in [`flatql.types` and `flatql.routines`](metadata.md#stored-flatql), and shown by
  `INFORMATION_SCHEMA.ROUTINES` and `PARAMETERS`; `METHOD_SPECIFICATIONS` and
  `METHOD_SPECIFICATION_PARAMETERS` have what the types specify, with a body or without.

#### Orderings

```sql
CREATE TYPE version AS (major integer, minor integer, note text) NOT FINAL;
CREATE FUNCTION version_number (v version) RETURNS integer DETERMINISTIC
  RETURN v.major * 1000 + v.minor;
CREATE ORDERING FOR version ORDER FULL BY MAP WITH FUNCTION version_number (version);
CREATE TABLE releases (id integer PRIMARY KEY, v version UNIQUE);
INSERT INTO releases VALUES (1, NEW version().major(2).minor(10)),
  (2, NEW version().major(2).minor(9).note('old'));
SELECT id FROM releases ORDER BY v;                                                 -- 2, 1
SELECT id FROM releases WHERE v = NEW version().major(2).minor(9);                  -- 2
DROP ORDERING FOR version CASCADE;
```

`CREATE ORDERING` (the standard's S251) says how the values of a structured type are compared, by
every operator, `ORDER BY`, `GROUP BY`, `DISTINCT`, `max()`, key and index. PostgreSQL has operator
classes for that. Without one they are compared attribute by attribute, as above.

- **`BY MAP WITH FUNCTION f`**: `x < y` is `f(x) < f(y)`. `f` takes one value and returns a built-in
  type. It may be a method without arguments: `WITH METHOD area () FOR shape`.
- **`BY RELATIVE WITH FUNCTION f`**: `f(x, y)` returns an `integer`: negative when `x` comes first,
  0 when they are equal, positive otherwise.
- **`BY STATE`**, with `EQUALS ONLY`: attribute by attribute, but a `NULL` attribute makes `=`
  unknown. It makes the function `equals(x, y)`, which `DROP ORDERING` drops. An attribute of a
  structured type needs an ordering too. Two values of a subtype are equal when the attributes of
  the type with the ordering are, whatever their others.
- **`ORDER FULL`** orders the values. **`EQUALS ONLY`** leaves them `=` and `<>`, also in `IN` and
  joins: `<`, `ORDER BY`, `GROUP BY`, `DISTINCT`, `UNION`, `max()`, `UNIQUE` and an index are errors
  (`42883`).
- The function is `DETERMINISTIC` and writes nothing (`42P17`). One that reads tables is taken, but
  no index and no key is over the type then. Where it gives `NULL` the comparison is unknown.
- **Subtypes** are compared by the ordering of their supertype. One has its own only when that is
  `BY MAP`, and then it is `BY MAP` too, `EQUALS ONLY` or `ORDER FULL` as that one.
- Tables may have values already: their indexes are made again, and a `UNIQUE` one whose values are
  equal now is an error. So is `CREATE OR REPLACE` of the function.
- `DROP ORDERING` is refused while a view, a routine, a trigger, a `CHECK` or an assertion compares
  by it (`2BP01`), `CASCADE` drops that; so are `DROP FUNCTION` of its function and an `EQUALS ONLY`
  over what orders the type.
- A [distinct type](#distinct-types) keeps the ordering of its source type (`0A000`), on purpose, as
  PostgreSQL's domains do; the standard lets it have another. A structured type with one attribute
  takes a `CREATE ORDERING`.

#### ALTER TYPE

```sql
CREATE TYPE place AS (street text) NOT FINAL;
ALTER TYPE place ADD ATTRIBUTE zip integer DEFAULT 1000;
ALTER TYPE place ADD METHOD label () RETURNS text;
CREATE METHOD label () FOR place RETURN SELF.street || ' ' || SELF.zip;
CREATE TABLE shops (id integer, at place);
INSERT INTO shops VALUES (1, NEW place().street('Main'));
ALTER TYPE place RENAME TO site;                                 -- the method and the table follow
SELECT id, shops.at.label() FROM shops;                          -- 1 | Main 1000
ALTER TYPE site DROP ATTRIBUTE zip;
-- error: cannot alter type "site" because column "shops.at" uses it
```

`ALTER TYPE` (the standard's S024) changes the attributes and the methods of a structured type;
`RENAME` and `ALTER ATTRIBUTE` are PostgreSQL's.

- **`ADD ATTRIBUTE`, `DROP ATTRIBUTE`, `ALTER ATTRIBUTE`** are refused while a column may have
  values of the type (`0A000`): one of the type, of a supertype or a subtype, or of a type, an array
  or a row with one of these in it; so while an index or a generated column computes one. PostgreSQL
  refuses only the last of the three.
- The subtypes have the change too. An attribute is dropped, altered and renamed in the type that
  defines it (`42P16`), and is not the last one dropped. Its name is no other attribute's nor a
  method's in the types above and below (`42701`, `42723`).
- **`DROP ATTRIBUTE`** is refused while a view, a routine, a trigger, a `CHECK` or an assertion uses
  the attribute (`2BP01`), also the function `equals` of an ordering `BY STATE`. The other changes
  are refused when one of these would no longer be valid (`0A000`): `RENAME ATTRIBUTE` does not
  rewrite what uses the old name.
- **`RENAME TO`** and **`RENAME ATTRIBUTE`** are for types in use too: the files with values of the
  type are written with the new names. `RENAME TO` rewrites what names the type, its constructor's
  calls and its constructor methods; a distinct type's function has the new name as well, unless
  `CREATE TYPE` gave it one.
- **`ADD METHOD`**, with `STATIC`, `CONSTRUCTOR` or `OVERRIDING` as in `CREATE TYPE`, is followed by
  `CREATE METHOD`. **`DROP METHOD`** is refused while there is a method made of it, or one that
  overrides it (`2BP01`): `DROP METHOD m FOR t` comes first.
- Several changes but `RENAME` may be in one statement, with commas.
- A type with a [typed table](#typed-tables) keeps its attributes (`2BP01`): `CASCADE` after the
  change, PostgreSQL's, changes the columns of these tables too, also of those of the subtypes. It
  drops nothing: a view that uses the column refuses it.

#### Typed tables

```sql
CREATE TYPE book AS (title varchar(40), pages integer DEFAULT 100) NOT FINAL;
CREATE TABLE books OF book (title WITH OPTIONS PRIMARY KEY, CHECK (pages > 0));
INSERT INTO books (title) VALUES ('Faust');
SELECT * FROM books;                                  -- Faust | 100
ALTER TABLE books ADD COLUMN isbn text;               -- error: cannot add column to typed table
ALTER TYPE book ADD ATTRIBUTE isbn text CASCADE;
SELECT title, isbn FROM ONLY (books);                 -- Faust | NULL
```

`CREATE TABLE t OF type` (the standard's S051) makes a table with a column for each attribute of a
structured type, inherited ones first: its type, `DEFAULT` and collation.

- After the type come, in parentheses, options of the columns (`zip WITH OPTIONS DEFAULT 5 NOT
  NULL`; `WITH OPTIONS` may be left out, as in PostgreSQL) and table constraints. A `DEFAULT`
  replaces the attribute's. No column is generated or an identity (`0A000`).
- Its rows are those of any table: an `INSERT` has a value for each column, not one of the type.
- `ALTER TABLE` does not add, drop or rename its columns, nor change their types (`42809`): `ALTER
  TYPE ... CASCADE` does. Constraints and defaults are the table's own.
- `DROP TYPE` is refused while the type has a table (`2BP01`); `CASCADE` drops it.
- `INFORMATION_SCHEMA.TABLES` has `is_typed` and the type's name, `flatql.tables` the `of_type`.
- `REF IS c` makes a column of [references](#references) to its rows; the standard asks for one,
  PostgreSQL has none.
- A table of a type `NOT INSTANTIABLE` has no rows of its own: no `INSERT`, `UPDATE`, `DELETE` or
  `MERGE` (`55000`). Its subtables have.

`ONLY (t)` (S111) in `FROM`, `UPDATE`, `DELETE`, `MERGE` and `TRUNCATE` is the table without the
rows of its [subtables](#subtables). `ONLY t` is PostgreSQL's. A table may still be named `only`,
but `FROM only x` is the table `x`, not `only` with an alias.

#### Subtables

```sql
CREATE TYPE player AS (name varchar(20), since integer DEFAULT 2020) NOT FINAL;
CREATE TYPE coach UNDER player AS (sport text) NOT FINAL;
CREATE TABLE players OF player (REF IS oid SYSTEM GENERATED);
CREATE TABLE coaches OF coach UNDER players (sport WITH OPTIONS DEFAULT 'chess');
INSERT INTO players (name) VALUES ('Ann');
INSERT INTO coaches (name) VALUES ('Bob');
SELECT * FROM players;                                -- 1 | Ann | 2020, 2 | Bob | 2020
SELECT * FROM ONLY (players);                         -- 1 | Ann | 2020
UPDATE players SET since = 2021;
SELECT * FROM coaches;                                -- 2 | Bob | 2021 | chess
DROP TABLE players;                                   -- error: other objects depend on it
```

The standard's S081. `CREATE TABLE t OF type UNDER s` makes a subtable: its rows are rows
of the supertable `s` too, which shows them with its own columns. PostgreSQL's `INHERITS` is alike
in reading and writing, but has no types or references; SQLite has neither.

- **The type** is directly under that of the supertable, which has a self-referencing column
  (`REF IS`) and is of the same database; a family has one table of a type.
- **The columns**: the [self-referencing](#references) one is that of the supertable, its scope
  the table itself; the inherited ones have the defaults and scopes the supertable's have now. A
  subtable has no `REF IS` and no `PRIMARY KEY`. Options of an inherited column (but `SCOPE`) are
  flatql's, so that `.schema` can show a default changed since.
- **The rows** of each table are in its own file, with all its columns. References that the system
  generates are numbered together in all tables of a family.
- **A query** of a table reads its subtables too, so do its views, assertions, functions and
  `COUNT(*)`; an index of the table serves them. The order is that of the tables, the supertable
  first.
- **`INSERT`** is into the table it names. **`UPDATE`**, **`DELETE`** and **`MERGE`** change a row
  in the table it is in, and know the columns of the table they name; so `TRUNCATE`. `WHERE CURRENT
  OF` has `ONLY` when the cursor's query has.
- **`DEREF(r)`** has the type of the table the row is in, so a [method](#methods) called by `r->m()`
  is that type's, and `TREAT(r AS REF(coach))` is right for a row of `coaches`.
- **`DROP TABLE`** is refused while there are subtables; `CASCADE` drops them. `ADD SCOPE` and
  `DROP SCOPE` for a column of the supertable change the subtables' columns.
- `flatql.tables` has the supertable's name in `under`, `INFORMATION_SCHEMA.DIRECT_SUPERTABLES`
  the two.
- **Constraints** of a table hold for the rows of its subtables too: a `CHECK`, a `NOT NULL` and a
  `FOREIGN KEY` for each, a `PRIMARY KEY` or `UNIQUE` over all of them together. A `FOREIGN KEY` to
  the table finds the rows of its subtables, and its actions follow them. (In PostgreSQL's
  `INHERITS` a key and a foreign key see one table.) A subtable may have constraints of its own.
  - A foreign key to a subtable needs a key declared there, not one of the supertable.
  - `ON CONFLICT` and `INSERT OR IGNORE` leave a row whose key another table of the family has;
    `DO UPDATE` and `OR REPLACE` do not change that table's row: it is an error.
  - An `INTEGER PRIMARY KEY` of the supertable numbers its own rows only; a row of a subtable gives
    its number.
- **Triggers** of a table fire for the rows of its subtables too, `NEW` and `OLD` being rows of the
  table the trigger is of. One `FOR EACH STATEMENT` fires when a statement names its table, a
  subtable of it, or, for `UPDATE` and `DELETE`, a supertable without `ONLY`, whether or not the
  table has a row of them.

#### References

```sql
CREATE TYPE human AS (name varchar(20), age integer) NOT FINAL;
CREATE TABLE humans OF human (REF IS oid SYSTEM GENERATED);
INSERT INTO humans (name, age) VALUES ('Ann', 30), ('Bob', 40);
CREATE TABLE cats (cat text, owner REF(human) SCOPE humans);
INSERT INTO cats SELECT 'Tom', oid FROM humans WHERE name = 'Ann';
SELECT cat, owner->name, owner->age + 1 FROM cats;                                 -- Tom | Ann | 31
SELECT DEREF(owner) FROM cats;                                          -- {"name":"Ann","age":30}
DELETE FROM humans WHERE name = 'Ann';
SELECT owner IS NULL, owner->name FROM cats;                                       -- 0 | NULL
```

The standard's S026, S041, S043, S094, S162 and S274: a value of the type `REF(t)`
refers to a row of a table of the structured type `t`. PostgreSQL and SQLite have none.

- **`REF IS c`** among the elements of a [typed table](#typed-tables) makes its self-referencing
  column, the first, which is `UNIQUE` and `NOT NULL`: the reference to each row. It is never
  updated (`428C9`), nor altered or dropped, nor is its key.
- **What references are** is the type's: `CREATE TYPE ... REF IS SYSTEM GENERATED`, also without
  it, the integers 1, 2, 3, ..., as an [identity column](#identity-columns-and-serial)'s; `REF
  USING varchar(8)`, values of that type, given by `INSERT`; `REF FROM (a, b)`, made of these
  attributes, of which each table needs a `PRIMARY KEY` or `UNIQUE` key, `NOT NULL`. `REF IS c` may
  repeat it: `SYSTEM GENERATED`, `USER GENERATED` or `DERIVED`. A subtype's are its supertype's.
- **With `REF USING`**, `t('x')` and `CAST('x' AS REF(t))` make a reference, `varchar(r)` and
  `CAST(r AS varchar(8))` its value; `CAST (SOURCE AS REF) WITH f` and `CAST (REF AS SOURCE) WITH
  g` in `CREATE TYPE` name the two functions. Others are converted by [casts of your
  own](#casts-of-your-own) only: a plain value is not stored in a column of references (`42804`),
  but for a parameter's.
- **`SCOPE table`** after the type says whose rows it refers to: a table or a
  [view](#views-of-a-type) of the type `t` with a self-referencing column, of the same database. In
  a typed table it is a column's option (`boss WITH OPTIONS SCOPE staff`). Only a reference with a
  scope can be followed (`42809`).
- **`r->a`** is an attribute of the row, **`r->m(...)`** a [method](#methods) called on it, and
  **`DEREF(r)`** the row as a value of its type; `NULL` when `r` is or its row is gone. They are
  subqueries: not for an index, a generated column or a `DEFAULT`; a `CHECK` with one is checked at
  the end of the statement, also of one that changes the table referred to. After any other value
  `->` is [JSON's](functions.md#json).
- **Compared** by `=` and `<>`, grouped and made `DISTINCT`, but without an order: `<`, `ORDER BY`
  and `max()` are errors (`42883`). `REF(t) ARRAY` and `REF(t) MULTISET` are types; a domain is not
  made of one.
- **`TREAT(r AS REF(student))`** is the reference when its row is of the subtype (`0D000`).
- **`ALTER TABLE t ALTER COLUMN c ADD SCOPE s`** gives a column without a scope one, `DROP SCOPE`
  takes it away: refused while a view, a routine, a trigger or a condition follows the column
  (`2BP01`), with `CASCADE` these go too. `DROP TABLE` of a scope is refused as well; `CASCADE`
  drops these and leaves the references without one. `ALTER TABLE ... RENAME TO` changes the scopes.
- A file has a reference as its integer or text (of several attributes, a JSON array as text), and
  Lua gets that.

#### Views of a type

```sql
CREATE TYPE item AS (label varchar(20), cost integer) NOT FINAL REF USING integer;
CREATE TYPE tool UNDER item AS (volts integer) NOT FINAL;
CREATE TABLE stock (id integer PRIMARY KEY, label varchar(20), cost integer);
INSERT INTO stock VALUES (1, 'nail', 2), (2, 'glue', 5);
CREATE VIEW items OF item (REF IS oid USER GENERATED)
  AS SELECT CAST(id AS REF(item)), label, cost FROM stock;
CREATE TABLE wishes (who text, what REF(item) SCOPE items);
INSERT INTO wishes SELECT 'Ann', oid FROM items WHERE label = 'glue';
SELECT who, what->label, what->cost FROM wishes;                                -- Ann | glue | 5
UPDATE items SET cost = 6 WHERE oid->label = 'glue';                            -- stock
```

`CREATE VIEW v OF type` (the standard's referenceable views, S043) makes the rows of a query rows of
a structured type, with references to them. PostgreSQL and SQLite have none.

- **The columns** are the self-referencing one, `REF IS c`, whose scope is the view, and the type's
  attributes, whatever the query calls them. The query gives a value for each attribute in their
  order, of its type (`42804`; another needs a `CAST`).
- **The references** are not the system's (`REF IS SYSTEM GENERATED` in the type is refused). For a
  type with `REF USING` (`USER GENERATED`) the query has one more column, the first: a `CAST` to
  `REF(type)` of a column that is a key of its table, `NOT NULL`. For one with `REF FROM`
  (`DERIVED`) they are made of the attributes, which have to include such a key.
- **The query** is one `SELECT` of one table or view, without `WITH`, `GROUP BY`, `HAVING`,
  aggregates, `ORDER BY` or `LIMIT`. A table or a view that has references itself is read by `ONLY
  (t)`.
- **`(c WITH OPTIONS SCOPE t)`** gives an attribute that is a reference its scope.
- **`CREATE VIEW w OF subtype UNDER v AS ...`** makes a subview: its rows are rows of `v` too, as a
  [subtable](#subtables)'s, and `ONLY (v)` is `v` without them. It has no `REF IS`; its table is a
  subtable (or a subview) of that of `v`; it is updatable when `v` is, a column of `v` that is a
  table's column being the same one's there. A family has one view of a type.
- **Written** as any [updatable view](#views): `UPDATE` and `DELETE` of `v` change the rows of its
  subviews in their tables, `INSERT` is into `v`'s own. The self-referencing column is not written:
  a table's key gets its value from its own column, when an attribute shows it, or its default.
- `DROP VIEW` is refused while there are subviews, or references with the view as their scope;
  `CASCADE` drops the ones, and leaves the others without a scope. `ALTER TYPE` renames an attribute
  with `CASCADE`, but does not add, drop or change one while its type has a view (`2BP01`).
- `INFORMATION_SCHEMA.TABLES` and `flatql.tables` have the type as a typed table's,
  `DIRECT_SUPERTABLES` the view a subview is under.

#### Transforms

```sql
CREATE TYPE temp_c AS decimal(4, 1);
CREATE FUNCTION temp_text (t temp_c) RETURNS varchar(10)
  DETERMINISTIC RETURN CAST(decimal(t) AS varchar(8)) || ' C';
CREATE FUNCTION text_temp (s varchar(10)) RETURNS temp_c
  DETERMINISTIC
  RETURN temp_c(CAST(substring(s FROM 1 FOR position(' ' IN s) - 1) AS decimal(4, 1)));
CREATE TRANSFORM FOR temp_c nice
  (TO SQL WITH FUNCTION text_temp (varchar(10)), FROM SQL WITH FUNCTION temp_text (temp_c));
CREATE TABLE days (day integer, high temp_c);
INSERT INTO days VALUES (1, temp_c(21.5));
SET DEFAULT TRANSFORM GROUP 'nice';
SELECT high FROM days;                                                             -- 21.5 C
SET TRANSFORM GROUP FOR TYPE temp_c 'flatql';
SELECT high FROM days;                                                             -- 21.5
```

A transform (the standard's S241, S242) says what a value of a distinct or a structured type is
outside SQL. PostgreSQL's `CREATE TRANSFORM` is another thing, for its procedural languages
(`0A000`); SQLite has none.

- **A group** has up to two functions, `DETERMINISTIC` ones of the type's database: `FROM SQL`
  makes a value of a built-in type (no array, multiset or row) of one of the type, `TO SQL` the
  other way. `TO SQL WITH METHOD m (t) FOR type` is a [method](#methods) `SELF AS RESULT`, called
  on a new value. A type has a group's name once, also with the types over and under it.
- **`SET TRANSFORM GROUP FOR TYPE t 'g'`** makes `g` the group of `t` and its subtypes in this
  session, **`SET DEFAULT TRANSFORM GROUP 'g'`** that of the types without one. A type is
  transformed by the functions of the type it is under, when it has none. Every type has the group
  `flatql`, the one at first: tables in Lua, JSON as text. `ROLLBACK` does not undo it.
- **Where**: the rows that Lua and the command line get, and the parameters Lua gives, where the
  statement says that they are of the type (a column, a comparison, a `CAST`). Also a value that
  `EXECUTE` or a dynamic cursor's `FETCH` puts `INTO` a parameter or a descriptor's item of a
  built-in type, and one that `USING` gives for a `?` of the type. In SQL, and in files, values stay
  as they are; so do those in an array, a multiset or a row.
- Without a function in the group it is an error (`0700B`), and with a value of another type than
  `TO SQL` takes (`07006`).
- A prepared statement keeps the groups it was prepared with, Lua's too.
- `CURRENT_DEFAULT_TRANSFORM_GROUP` and `CURRENT_TRANSFORM_GROUP_FOR_TYPE t` are the names.
- **`ALTER TRANSFORM`** adds functions to groups or takes them out. `DROP FUNCTION` of one is
  refused (`2BP01`), `CASCADE` drops its groups. `INFORMATION_SCHEMA.TRANSFORMS` shows them.

### Casts of your own

```sql
CREATE FUNCTION usd_int (x usd) RETURNS integer
  DETERMINISTIC RETURN floor(decimal(x));
CREATE CAST (usd AS integer) WITH FUNCTION usd_int (usd) AS ASSIGNMENT;
SELECT item, CAST(price AS integer) FROM prices;      -- tea | 5, pot | 20
CREATE TABLE whole (price integer);
INSERT INTO whole SELECT price FROM prices;           -- 5, 20
DROP TABLE whole;
DROP CAST (usd AS integer);
```

The standard's S211: a function converts from or to a [distinct type](#distinct-types), or a
[structured one](#structured-types), where `CAST` is written and, `AS ASSIGNMENT`, where a value is
stored. PostgreSQL has the statements for its own kinds of types, SQLite none.

- **The types**: one of the two, or both, is a distinct or a structured type; neither is a domain,
  an array or a multiset (`42P17`). Their lengths do not count: `decimal` and `decimal(10, 2)` are
  one. The result is converted to the length `CAST` writes, and a domain's `CHECK`s hold for
  `CAST(price AS posint)`. An array and a multiset are converted element by element.
- **The function** is of the types' database and has one parameter, of the first type; it returns
  the second, is `DETERMINISTIC`, and neither reads nor writes a table, itself or by a function it
  calls (`cast function usd_int must be DETERMINISTIC`, `42P17`). PostgreSQL has let go of the last
  two. `CREATE OR REPLACE FUNCTION` holds to the same. A `NULL` gives `NULL` without a call.
- **Which cast**: the one from the type of the value, else from the first type it is promoted to
  (`smallint`, `integer`, `bigint`, `decimal`, ...; `char`, `varchar`, `text`): with a cast from
  `integer`, `CAST(CAST(5 AS smallint) AS code)` uses it, a `bigint` does not. PostgreSQL takes the
  very type only. A second cast for two types is an error (`cast from type usd to type integer
  already exists`, `42710`).
- **A distinct type comes with two**, from and to its source type; they can be dropped, and others
  made for the same types: `DROP CAST (decimal AS usd)`, after which `CAST(5 AS usd)` is an error,
  and then `CREATE CAST (decimal AS usd) WITH FUNCTION checked_usd (decimal)`. The type's functions
  `usd(5)` and `decimal(price)` stay as they are; `WITH FUNCTION usd (decimal)` makes the first cast
  again.
- **What converts by a cast keeps it**: `DROP CAST` is refused while a view, a trigger, a routine,
  an index, a generated column, a `CHECK`, a `DEFAULT` or an assertion does (`2BP01`), or with
  `CASCADE` drops that; `DROP FUNCTION` and `DROP TYPE` are the same to a cast. A cast that would go
  before the one such an object uses is refused.
- **`AS ASSIGNMENT`**: the cast converts a value that is stored, too: by `INSERT`, `UPDATE` and
  `MERGE`, a `DEFAULT`, a generated column, `ALTER COLUMN ... TYPE`, into a view, and as a routine's
  result, `OUT` parameter, parameter's `DEFAULT` or target of `FETCH ... INTO`. `NOT NULL`, `CHECK`s
  and keys are of the converted value. A cast without it does not: a `usd` is no `integer` then
  (`42804`), and a `5` stored as a `usd` is converted by the type's own.
- `WITHOUT FUNCTION`, `WITH INOUT` and `AS IMPLICIT`, PostgreSQL's, are `UNSUPPORTED`. The function
  of a cast is not called for an argument of a routine or an operator.
- They are kept in [`flatql.casts`](metadata.md#stored-flatql).

### Functions

```sql
CREATE FUNCTION tax (amount real, rate real DEFAULT 0.2) RETURNS real
  DETERMINISTIC RETURN amount * rate;
CREATE FUNCTION open_orders (cust integer) RETURNS integer
  BEGIN ATOMIC SELECT count(*) FROM orders WHERE customer_id = cust AND closed IS NULL; END;
CREATE FUNCTION fact (n integer) RETURNS integer
  RETURN CASE WHEN n <= 1 THEN 1 ELSE n * fact(n - 1) END;
SELECT id, tax(amount), open_orders(customer_id) FROM orders;
```

The standard's SQL-invoked functions (T321), as PostgreSQL has them (`functioncmds.c`,
`functions.c`):

- **The body** is `RETURN expr`; or `BEGIN ATOMIC` queries `;` ... `END`, the last a
  query or a `RETURN`, whose value (the first column of the first row, NULL without one)
  is the result; or `AS 'text'`, PostgreSQL's string, its queries the same. A function
  does not write: `INSERT`, `UPDATE`, `DELETE` or `MERGE` in its body is `UNSUPPORTED`.
  The body is checked when made: its tables and columns must be there.
- **Parameters**: `name type`, or a type alone; `IN` may come first (`OUT` and `INOUT` are
  a procedure's, below; `VARIADIC` is `UNSUPPORTED`). The body names them by name, `fn.name`
  (`T325`), or `$1`, `$2`, ...; a column of the body's queries wins over a parameter of
  its name. A parameter with `DEFAULT expr` may be left out of a call, and those after it
  must have one too.
- **Types**, of parameters and `RETURNS`, are one name (`db.name` for a domain's), or
  one of the standard's and SQLite's of several words (`double precision`, `character
  varying(5)`, `timestamp(3) with time zone`, `interval day to second`), with its `(n
  [, m])`. A word after that is a syntax error, as in PostgreSQL, where a table's column
  takes any words as SQLite does; `ARRAY` and the like are `UNSUPPORTED`.
- **Characteristics**, in any order, each once: `LANGUAGE SQL` (another is
  `UNSUPPORTED`); `[NOT] DETERMINISTIC` (or `IMMUTABLE`, `STABLE`, `VOLATILE`; not
  deterministic unless said, as the standard has it); `CONTAINS SQL`, `READS SQL DATA`,
  `MODIFIES SQL DATA`, `NO SQL`; `RETURNS NULL ON NULL INPUT` (or `STRICT`: NULL without
  running the body when an argument is NULL) or `CALLED ON NULL INPUT`; `SPECIFIC name`.
- **Named arguments** (the standard's T521, T524): `tax(rate => 0.1, amount => 50)`, in
  any order, after those given by place: `tax(50, rate => 0.1)`. A parameter not given
  takes its default (`function tax needs a value for its parameter "amount"` without one).
  A built-in function takes none (`abs() takes no named arguments`); PostgreSQL's old `:=`
  is not taken.
- **A call** converts each argument to its parameter's type and the result to `RETURNS`'s
  as `CAST` does (domains too). It may call itself, to 1000 calls deep (`stack depth
  limit exceeded`). A function not `DETERMINISTIC` is refused in an index's expressions,
  as `random()` is.
- **Names**: a database may have several routines of a name, [told apart](#overloading) by
  their parameters' types. A built-in function's name is refused (`abs is a built-in
  function`). A call names a function of the current database, or of temp
  ([SQL paths](#sql-paths) change that), or of the one it says: `db.f(x)`, `CALL db.p()`; one in
  a view's query, of the view's database; one in a table's `CHECK`, `DEFAULT`, generated column
  or index, of the table's, whichever is current. A function that reads the table cannot be of
  its index or generated column.
- **What a body names** without a database, tables and functions, is its own database's,
  whichever is current: after `CREATE FUNCTION db.f`, `f` reads `db`'s tables, as a view
  does. A table of temp is `temp.t`. A routine of temp reads the current database's.
- **DROP FUNCTION** and `DROP PROCEDURE` are `RESTRICT` while something calls the routine and is
  not dropped with it (`cannot drop function f because other objects depend on it`): a view, a
  trigger, another routine's body or a parameter's `DEFAULT`, a table's `CHECK`, `DEFAULT`,
  generated column or index, a domain, an assertion. `CASCADE` drops those, of a table the
  constraint, the `DEFAULT`, the column or the index. The types after the name say which one, when
  [there are several](#overloading).
- Recorded in [`flatql.routines`](metadata.md), its `sql` the `CREATE` text. `ALTER TABLE ...
  RENAME` rewrites it where it names the table or column, in a procedure's cursors too. `DROP
  TABLE`, `DROP VIEW`, `DROP COLUMN` and `DROP SEQUENCE` of what it uses are refused, or drop it
  with `CASCADE` ([Views](#views)). Text run by [dynamic SQL](#dynamic-sql) is not looked at.
- [`INFORMATION_SCHEMA`](metadata.md#information_schema)'s `ROUTINES` and `PARAMETERS`
  views show them.
- `SQL SECURITY INVOKER | DEFINER` (the standard's T324) is recorded, for `ROUTINES`: `DEFINER`
  without it (PostgreSQL's default is `INVOKER`). flatql has no users, and both run alike.
- Not taken: `RETURNS SETOF`, routines of other languages.

**Table functions** (the standard's T326) return rows, and are called in a `FROM`:

```sql
CREATE FUNCTION orders_of (cust integer) RETURNS TABLE (id integer, due date)
  RETURN TABLE (SELECT id, due FROM orders WHERE customer_id = cust);
SELECT o.id FROM TABLE (orders_of(3)) AS o ORDER BY o.due;   -- the standard's
SELECT c.name, o.id FROM customers AS c, orders_of(c.id) AS o;   -- PostgreSQL's
```

- The body is `RETURN TABLE (query)`, or, as in PostgreSQL, ends with a query. Its columns are
  taken in their order, each value converted to its column's type (PostgreSQL asks for the same
  types); another number of them is an error at `CREATE`.
- The arguments may use the tables before it in the `FROM`, as a `LATERAL` query does;
  `WITH ORDINALITY` numbers the rows. In an expression it is an error (`f returns a table: use
  it in FROM`), and a function of one value is one in a `FROM`.
- One whose parameters are tables has [component
  procedures](#table-functions-with-component-procedures) for a body.
- With `RETURNS NULL ON NULL INPUT` and a `NULL` argument there are no rows. One that calls
  itself ends by a condition on its parameters in `WHERE`: when a term of `WHERE` that reads no
  table fails, the function is not called.

**Procedures** (`CREATE PROCEDURE`, `CALL`) have the same parameters, characteristics and
names (a function and a procedure do not share one), and a body of `INSERT`, `UPDATE`,
`DELETE`, `MERGE`, `TRUNCATE`, queries (their rows dropped), `CALL`, [`GET
DIAGNOSTICS`](#get-diagnostics) and [cursors](#cursors), the last three of which PostgreSQL
does not take in `BEGIN ATOMIC`. A body of one statement needs no `BEGIN ATOMIC` (the
standard's form, which PostgreSQL does not take):

```sql
CREATE PROCEDURE rename_customer (cust integer, new_name text)
  UPDATE customers SET name = new_name WHERE id = cust;
CREATE PROCEDURE close_order (order_id integer, note text DEFAULT 'closed')
  BEGIN ATOMIC
    UPDATE orders SET closed = CURRENT_TIMESTAMP WHERE id = order_id;
    INSERT INTO order_log VALUES (order_id, note);
  END;
CALL close_order(7);
```

- `CALL` is one statement: its arguments are computed first (a procedure's `CALL` reads
  its parameters), then the body's statements in order; one failing undoes them all.
  Calls go 1000 deep, as functions do.
- No `RETURNS`, no `RETURN`, no `RETURNS NULL ON NULL INPUT`; no `BEGIN`, `COMMIT` or
  `ROLLBACK` in the body (`COMMIT is not allowed in a procedure's body`), but savepoints
  ([below](#savepoints-in-procedures)). Its statements are planned when they run, so a
  table they name need not be there before.
- **Schema statements** (the standard's T651; not in PostgreSQL's `BEGIN ATOMIC`): `CREATE`,
  `ALTER` and `DROP` of anything but a schema, `REFRESH MATERIALIZED VIEW` and `COMMENT ON`, as
  outside a procedure; a `CALL` that fails undoes them. What they make cannot name the
  procedure's parameters, but the query of a `CREATE TABLE ... AS` reads them. Not in a
  procedure a trigger calls.
- A function is not called with `CALL` (`f is not a procedure: call it in an
  expression`), nor a procedure in an expression (`p is a procedure: run it with CALL`).
  `DROP PROCEDURE` drops a procedure only, `DROP FUNCTION` a function only, `DROP ROUTINE`
  either.
- `CALL` takes [named arguments](#functions) too: `CALL close_order(note => 'paid',
  order_id => 7)`.
- With `OUT` or `INOUT` parameters a `CALL` gives a row, as a query does: their values, in
  their order, are the first row of the body's last statement, a query or a write with
  `RETURNING` (PostgreSQL's rule), each converted to its parameter's type; or, when that gives
  no rows and the body assigns to parameters ([`SET`](#variables), `GET DIAGNOSTICS`, `FETCH ...
  INTO`), what the parameters have. The body reads an `INOUT` one, not an `OUT` one, which `$n`
  does not count. The argument of an `OUT` parameter is needed but only holds its place: `NULL`
  does. An `INOUT` one may have a `DEFAULT`. A `CALL` within a procedure drops the row.

```sql
CREATE PROCEDURE add_order (cust integer, OUT order_id integer, INOUT total real DEFAULT 0)
  BEGIN ATOMIC
    INSERT INTO orders (customer_id, amount) VALUES (cust, total)
      RETURNING id, amount;
  END;
CALL add_order(3, NULL, total => 12.5);   -- order_id | total: 41 | 12.5
```

### Variables

A procedure's `BEGIN ATOMIC` may declare variables, before its other statements, and assign to
them and to its `OUT` and `INOUT` parameters (ISO/IEC 9075-4, SQL/PSM; PostgreSQL has them in
PL/pgSQL, SQLite not at all):

```sql
CREATE PROCEDURE order_stats (cust integer, OUT total real, OUT share real)
  BEGIN ATOMIC
    DECLARE everything real DEFAULT 0;
    SET everything = (SELECT sum(amount) FROM orders);
    SET total = (SELECT sum(amount) FROM orders WHERE customer_id = cust);
    SET share = (SELECT sum(amount) FROM orders WHERE customer_id = cust) / everything;
  END;
```

- `DECLARE a, b type [DEFAULT expr]`: without a default a variable is `NULL`. Any type but a
  [row type](#rows). A default may read the parameters and the variables before it.
- The body's statements read a variable by its name, as a parameter: a column of that name goes
  first, and `procedure.name` is never a column. It hides the parameter of its name, which
  `procedure.name` then is. A variable lives as long as the `CALL`.
- `SET` converts the value as an `INSERT` into a column of that type does: a text that is too long
  is an error. `SET a[i] = expr` puts an element into an array, which must not be `NULL`; an `IN`
  parameter cannot be assigned to.
- `FETCH ... INTO`, `EXECUTE ... INTO`, `GET DIAGNOSTICS` and `GET DESCRIPTOR` take variables too.
- Not taken: `SET (a, b) = ...`, `SET` of a row's field or an attribute, `DECLARE` in a function's
  body or a trigger's.

### IF and WHILE

In a procedure's body, with or without `BEGIN ATOMIC` (SQL/PSM's 14.7 and 14.11; PostgreSQL has them
in PL/pgSQL with `LOOP` for `DO`, SQLite not at all):

```sql
CREATE PROCEDURE ship_until (budget real, OUT shipped integer)
  BEGIN ATOMIC
    DECLARE state char(5) DEFAULT '00000';
    DECLARE next_id, n integer DEFAULT 0;
    DECLARE cost, spent real DEFAULT 0;
    DECLARE c CURSOR FOR SELECT id, amount FROM orders WHERE closed IS NULL ORDER BY due, id;
    FETCH c INTO next_id, cost;
    GET DIAGNOSTICS CONDITION 1 state = RETURNED_SQLSTATE;
    WHILE state = '00000' DO
      IF spent + cost <= budget THEN
        UPDATE orders SET closed = CURRENT_TIMESTAMP WHERE id = next_id;
        SET spent = spent + cost;
        SET n = n + 1;
      END IF;
      FETCH c INTO next_id, cost;
      GET DIAGNOSTICS CONDITION 1 state = RETURNED_SQLSTATE;
    END WHILE;
    SET shipped = n;
  END;
```

- A condition that is `NULL` counts as false. `IF`s and `WHILE`s nest; variables are declared at
  the start of the body only.
- The queries, assignments and conditions of a loop are planned once, not at each turn, until the
  schema changes.
- An `IF`, a `WHILE` and each turn of it empty the [diagnostics](#get-diagnostics) (the standard's
  rule; PL/pgSQL keeps them): read what a statement did right after it, into a variable.
- The rows of a query in an `IF` or a `WHILE` are not a procedure's `OUT` values, even when it
  is the last statement.
- Nothing stops a loop whose condition stays true. Not taken: `LOOP`, `REPEAT`, `FOR`, `CASE` as a
  statement, `LEAVE`, `ITERATE`, labels, handlers.

### Table functions with component procedures

A [polymorphic table function](#polymorphic-table-functions) made in SQL (the standard's B200 to
B209, SQL:2016) has no body of its own: it names the procedures that do its work.

```sql
CREATE PROCEDURE top_n_rows (t_row text, t_partition text, t_order text, t_cursor text,
                             n integer, result text, INOUT status char(5))
  BEGIN ATOMIC
    DECLARE got, k integer DEFAULT 0;
    DECLARE mark integer;
    GET DESCRIPTOR PTF t_row mark = COUNT;            -- the last item is the row's mark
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
CREATE FUNCTION top_n (t TABLE PASS THROUGH WITH SET SEMANTICS PRUNE ON EMPTY,
                       n integer DEFAULT 1)
  RETURNS ONLY PASS THROUGH
  FULFILL WITH PROCEDURE top_n_rows;

SELECT o.* FROM TABLE (top_n(TABLE (orders) AS o PARTITION BY customer_id ORDER BY due DESC, 2));
```

```sql
CREATE [OR REPLACE] FUNCTION name (parameter [, ...])
  RETURNS {TABLE [(column type [, ...])] | ONLY PASS THROUGH}
  [characteristic ...]
  [PRIVATE [DATA] (name type [DEFAULT value] [, ...])]
  [DESCRIBE WITH procedure] [START WITH procedure]
  FULFILL WITH procedure [FINISH WITH procedure]
parameter:  name TABLE [[NO] PASS THROUGH] [WITH ROW SEMANTICS
                                          | WITH SET SEMANTICS [{PRUNE | KEEP} ON EMPTY]]
          | name DESCRIPTOR [DEFAULT {DESCRIPTOR (...) | NULL}]
          | name type [DEFAULT value]
procedure:  PROCEDURE name [(types)] | SPECIFIC PROCEDURE name
```

- **`FULFILL`** runs once for each partition, or each combination of several tables' partitions; it
  reads the rows and gives the function's. `START` runs before it and `FINISH` after it, each time.
- **`DESCRIBE`** runs once, when the query is planned, and says what columns the function has: one
  that `RETURNS TABLE` without a list needs it. (It may read tables, but a plan is kept until a
  definition changes.) `RETURNS ONLY PASS THROUGH` is for a function without columns of its own.
- **`PRIVATE DATA`** are variables the procedures share. Each run for a partition starts with what
  `DESCRIBE` left in them, or their defaults.
- Without a clause a table has set semantics and `KEEP ON EMPTY`, and is not passed through. `ON
  EMPTY` may be written `WHEN EMPTY`, as in a call. One table at most has row semantics.
- The function shares its name with no other routine: such functions are not overloaded. It is made
  after its procedures, which are looked for in its own database.
- A procedure is not dropped while a function names it, but with `CASCADE`, which drops the
  function and what uses that. `CREATE OR REPLACE PROCEDURE` is refused when the function could not
  use the new one (`p cannot FULFILL f: ...`), and so is a second procedure of the name when the
  function names it without its types. A view has the columns that `DESCRIBE` gives now.

**The procedures' parameters** are flatql's own: their lists were not compared with the text of the
standard, which has more of them (B208 is partial). In this order:

| Parameters | `DESCRIBE` | `START` | `FULFILL` | `FINISH` |
|---|---|---|---|---|
| each item of `PRIVATE DATA`, `INOUT` | yes | yes | yes | yes |
| each parameter of the function: a value | the value, `NULL` when it is no constant | the value | the value | the value |
| ... a `DESCRIPTOR`: the name of its area, or `NULL` | yes | yes | yes | yes |
| ... a `TABLE`: the names of its areas for a row, for `PARTITION BY` and for `ORDER BY` | yes | no | yes, then its cursor's name | no |
| the name of the area for the result | of the columns; `NULL` when they are declared | no | of a row | no |
| the status, `INOUT char(5)` | yes | yes | yes | yes |

- A name is a text, and `PTF` before the parameter makes it one of a [descriptor
  area](#descriptor-areas) or a [cursor](#cursors) (B209): `GET`, `SET` and `INTO DESCRIPTOR PTF
  t_row`, `FETCH FROM PTF t_cursor INTO ...`. They are there while the procedure runs.
- The areas have the name, the type and so on of each column, as `DESCRIBE ... WITH NESTING` gives
  them. The area for `ORDER BY` has a `SORT_DIRECTION` too, 1 or -1 for `DESC`, and a
  `NULL_ORDERING`, 1 for `NULLS FIRST` or -1.
- `COPY PTF a TO PTF b` copies an area, `COPY PTF a VALUE i (NAME, TYPE) TO PTF b VALUE j` the name,
  the type or both of an item, and `(DATA)` its value. The first may be an area of `ALLOCATE
  DESCRIPTOR`. `SET DESCRIPTOR PTF b VALUE j NAME = 'total'` names a column: only a PTF area's.
- `DESCRIBE` puts `NAME`, `TYPE`, ... of each column into the area for the result, and `COUNT` last.
- `FULFILL` puts values into its area, and `PIPE ROW PTF result` gives them as a row of the
  function. The items are `NULL` at first, and keep their values from one row to the next.
- A row of a table that is **passed through** has one more item, a mark: its number in the
  partition. The area for the result has an item for the mark of each such table, after the
  function's own columns; the columns of the row marked go with the row piped, or `NULL`s when
  there is none.
- `status` is `'00000'` before each procedure. One it leaves in another class than `00`, `01` and
  `02` is an error with that `SQLSTATE`.
- A query changes nothing, nor do the procedures: a write, a savepoint or a schema statement is
  refused by `CREATE FUNCTION`, or when it runs (`2F002`), in dynamic SQL and in a procedure they
  call.

### Overloading

Functions, and procedures, of one name that differ in their parameters' types or number (the
standard's T341; PostgreSQL's rules differ where noted):

```sql
CREATE FUNCTION show (n integer) RETURNS varchar(20) RETURN 'number ' || n;
CREATE FUNCTION show (d date) RETURNS varchar(20) RETURN 'day ' || d;
SELECT show(5), show(DATE '2026-03-01');   -- number 5 | day 2026-03-01
DROP FUNCTION show (date);
```

- **The same types** are `function show(integer) already exists` (`42723`), a function's and a
  procedure's too; lengths, precisions and the parameters' names do not count, and a domain is
  its base type. `CREATE OR REPLACE` replaces the one of the same types only.
- **A call** is of those its number of arguments fits, names and defaults counted. When that is
  one, it converts its arguments as `CAST` does, whatever they are: laxer than the standard and
  PostgreSQL, which refuse `show('5')`. When they are several, each argument's type must be in
  the type precedence list of the standard, and the nearest wins, the first argument first
  (PostgreSQL prefers `double precision` to a nearer one):
  `smallint`, `integer`, `bigint`, `numeric`, `real`, `double precision`; `character`,
  `character varying`, `text`; `binary`, `binary varying`, `blob`; `date`, `timestamp`,
  `timestamp with time zone`; the others are for themselves. `numeric` never goes to an
  `integer`, nor text to a `date`: `function show(character) does not exist` (`42883`). A
  `text` argument goes to the shorter character types too. An [array](#arrays) goes where its
  elements would: an `integer[]` to a `bigint[]` before a `numeric[]`; a multiset the same.
- `NULL`, a parameter marker (`?`) and a column without a type decide nothing. When several
  are left, the one with the fewest parameters is called if it differs in its defaults only,
  else `function show(unknown) is not unique: CAST its arguments` (`42725`).
- **The type of an argument** is a column's as declared, a `CAST`'s, a literal's (`'a'` is
  `character`, `1.5` `numeric`, `1e0` `double precision`), a comparison's `boolean`, `count()`'s
  `bigint`, and so on through expressions and subqueries.
- **DROP** and `ALLOCATE ... FOR PROCEDURE` take the types, and need them when there are several
  (`function name show is not unique: give its parameters' types`). `DROP SPECIFIC FUNCTION
  name` takes the specific name: the one of `SPECIFIC name`, else the routine's name, or that
  and a number (`show_2`) when another has it. It is one routine's of its database
  (`specific name show_2 already exists`), and is in `flatql.routines` and `ROUTINES`.
- **What an object calls** is found when it is made and stays so, as in the standard: a new
  routine that a view, a trigger, a routine or a table's expression would call instead of the
  one it does is refused (`cannot create function show(integer) because other objects depend on
  show(numeric): CAST the arguments in view v first`).
- Along an [SQL path](#sql-paths) the types come first, then the order of the databases. A kept
  call that could be of the routines of several databases of the path must name its database.

### SQL paths

The databases a function or a procedure named without one is looked for in, in order (the
standard's S071; PostgreSQL's `search_path`, but of routines only, not of tables):

```sql
CREATE DATABASE lib;
CREATE FUNCTION lib.twice (x integer) RETURNS integer RETURN x * 2;
SELECT lib.twice(4);                 -- 8, whatever the path
SET PATH 'lib, main';
SELECT twice(4), CURRENT_PATH;       -- 8 | "flatql"."lib","flatql"."main"
```

- `SET PATH` takes any expression whose text is a list of databases, each with the catalog's
  name or without (`flatql.lib`), in double quotes or not; one that is no list, or names one
  twice, is `invalid schema name list specification` (`0E000`). A database need not exist. The
  path is the session's: `USE` keeps it, `ROLLBACK` too. Until it is set it is the current
  database, then `temp`.
- What an object keeps is bound when it is made, as in the standard: a call in a view, a
  routine, a trigger, a table's or a domain's expression that the path finds elsewhere than in
  the object's own database is written with its database's name (`flatql.tables` and
  `INFORMATION_SCHEMA` show `lib.twice(x)`), and no later `SET PATH` changes it. An object
  other than `temp`'s calls the functions of its own directory's databases only, in expressions
  and in FROM, not an attached one's (`view v cannot reference objects in database other`).
- `CREATE SCHEMA app PATH lib, app ...` gives a database a path: that of the calls its objects
  keep, which is the database itself, then `temp`, without one. `SCHEMATA.sql_path` shows it.
- `DROP FUNCTION f` asks no path: `f` is the current database's, or `temp`'s. A database whose
  functions another one's objects call is not dropped, but by `DROP SCHEMA ... CASCADE`.

### Savepoints in procedures

A procedure's body may use `SAVEPOINT`, `RELEASE` and `ROLLBACK TO` (the standard's T272;
PostgreSQL's procedures have none):

```sql
CREATE PROCEDURE try_order (cust integer) NEW SAVEPOINT LEVEL
  BEGIN ATOMIC
    INSERT INTO order_log VALUES (cust, 'asked');
    SAVEPOINT before_it;
    INSERT INTO orders (customer_id) VALUES (cust);
    ROLLBACK TO SAVEPOINT before_it;
  END;
```

- `NEW SAVEPOINT LEVEL`: the body sees none of the caller's savepoints (`no such savepoint`),
  and its own end with it. The procedure is `MODIFIES SQL DATA`, as it is without a clause.
- `OLD SAVEPOINT LEVEL`, the default: the caller's are seen. A body of one statement works as
  if the caller had run it: its `SAVEPOINT` stays, its `ROLLBACK TO` undoes what was before the
  `CALL`. `BEGIN ATOMIC` is one thing done or not: it cannot roll back to a savepoint set before
  it, its own end with it, and it may `RELEASE` the caller's.
- Not in a procedure a trigger calls.

### GET DIAGNOSTICS

In a procedure's body, `GET DIAGNOSTICS` (the standard's F120 to F124, T511) puts what the
statement before it did into `OUT` and `INOUT` parameters:

```sql
CREATE PROCEDURE close_all (cust integer, OUT closed_now integer, OUT state char(5))
  BEGIN ATOMIC
    UPDATE orders SET closed = CURRENT_TIMESTAMP WHERE customer_id = cust AND closed IS NULL;
    GET DIAGNOSTICS closed_now = ROW_COUNT;
    GET DIAGNOSTICS CONDITION 1 state = RETURNED_SQLSTATE;
  END;
CALL close_all(3, NULL, NULL);   -- closed_now | state: 2 | 00000
```

- **The statement's items**: `ROW_COUNT`; `COMMAND_FUNCTION` and `COMMAND_FUNCTION_CODE` (the
  standard's `INSERT` 50, `UPDATE WHERE` 82, `DELETE WHERE` 19, `UPDATE CURSOR` 81, `DELETE
  CURSOR` 18, `MERGE` 128, `SELECT` 21, `CALL` 7, `OPEN` 53, `FETCH` 45, `CLOSE CURSOR` 9,
  `ALLOCATE CURSOR` 1, `SAVEPOINT` 63, `RELEASE SAVEPOINT` 57, `ROLLBACK WORK` 62);
  `NUMBER`, how many conditions there are,
  and `MORE`, `Y` when there were more than are kept (100, or the transaction's [`DIAGNOSTICS
  SIZE`](transactions-and-concurrency.md#transactions)), else `N`; `TRANSACTION_ACTIVE`,
  1, and `TRANSACTIONS_COMMITTED` and `TRANSACTIONS_ROLLED_BACK`, 0, a body having no
  `COMMIT`; `DYNAMIC_FUNCTION` and `DYNAMIC_FUNCTION_CODE`, those of the statement a `PREPARE`,
  an `EXECUTE` or an `EXECUTE IMMEDIATE` (56, 44, 43) was about, else `''` and 0.
- **`ROW_COUNT`** is the rows written, as `changes()` has them; after a `MERGE` too, where the
  standard counts the rows joined. After a query or a `FETCH` it is the rows given, after a
  `CALL` 0.
- **A condition's items** follow `CONDITION n`: `RETURNED_SQLSTATE`, `MESSAGE_TEXT` (its
  length in characters `MESSAGE_LENGTH`, in bytes `MESSAGE_OCTET_LENGTH`), `CONDITION_NUMBER`,
  `CLASS_ORIGIN`, `SUBCLASS_ORIGIN`. A statement that wrote or gave no row has `02000`, no
  data; then come its warnings, `01000` ([Flagging](#flagging)'s), `01005` (a
  [descriptor area](#descriptor-areas) too small) or `01010` (a column without a
  [mapping to XML](#tables-as-xml)), whose `ROUTINE_CATALOG`,
  `ROUTINE_SCHEMA`, `ROUTINE_NAME` and `SPECIFIC_NAME` are the procedure that raised them;
  without either there is one, `00000`. An n (a number or a parameter) there is no condition
  for is an error, `invalid condition number` (SQLSTATE `35000`).
- There are no exception handlers: a statement that fails ends the procedure and undoes the
  `CALL`. So the standard's items about errors (`CONSTRAINT_NAME`, `TABLE_NAME`, `CURSOR_NAME`,
  `TRIGGER_NAME`, `PARAMETER_NAME`, ...) are always `''`, and `GET STACKED DIAGNOSTICS` is
  `UNSUPPORTED`; a Lua program reads them in [the error](lua-api.md#errors).
- **`ALL`** gives one text, `ROW_COUNT = 2;MORE = N;...`, without the empty items: of the
  statement and its conditions, or of what is named after it.
- A parameter gets the value in its type; a text too long for it is cut, with a warning event.
  A later statement of the body reads an `INOUT` one. Before the body's first statement there
  is no condition, and `NUMBER` is 0.
- PostgreSQL has the statement in PL/pgSQL only.

### Cursors

A cursor (the standard's E121, as PostgreSQL's direct SQL has it) goes through a query's
rows a few at a time, and can write the table row it is on:

```sql
BEGIN;
DECLARE late CURSOR FOR SELECT id, due FROM orders WHERE closed IS NULL ORDER BY due;
FETCH 10 FROM late;              -- the first ten, as a query gives them
FETCH PRIOR FROM late;           -- the ninth
UPDATE orders SET closed = CURRENT_TIMESTAMP WHERE CURRENT OF late;
CLOSE late;
COMMIT;
```

- **DECLARE** computes the rows then (writes after it do not change them, unless the cursor is
  `SENSITIVE`) and opens it, as PostgreSQL's does. It is open until `CLOSE` or the end of its
  transaction. Outside a transaction only a `WITH HOLD` cursor is
  declared (`DECLARE CURSOR can only be used in transaction blocks`).
- **OPEN** (the standard's, whose `DECLARE` opens nothing; PostgreSQL has it in PL/pgSQL only)
  computes the rows again, as they are then, with the parameters `DECLARE` had (a [dynamic
  cursor](#dynamic-cursors) has its values from `OPEN c USING ...`). It may follow
  the `DECLARE` or a `CLOSE`; after a `FETCH` or an `OPEN` it is an error, `cursor "c" is
  already open`. A closed cursor keeps its declaration in the session, for `OPEN` or until
  another `DECLARE` of its name; to `FETCH` and `CLOSE` it `does not exist`.
- **FETCH** gives rows as a query does (`db:rows`, `stmt:rows`, the command line); `MOVE`
  moves the same way and gives none. The directions and counts are PostgreSQL's: `n` and
  `ALL` are forward, a negative count goes the other way, `ABSOLUTE -1` is the last row,
  `RELATIVE 0` and `FETCH 0` the current one. Past either end the cursor is before the
  first row or after the last, and a fetch gives nothing.
- **NO SCROLL** cursors only go forward (`cursor can only scan forward`), as do `FOR
  UPDATE` ones without `SCROLL`. Without either, others scroll: PostgreSQL scrolls one only
  when its plan can go backward, and the standard only with `SCROLL`.
- **WITH HOLD**: a `COMMIT` keeps the cursor, for `FETCH` (not for `WHERE CURRENT OF`:
  `cursor "c" is held from a previous transaction`). `ROLLBACK` ends the cursors declared
  in the transaction, held ones too; it does not move a cursor back. `ROLLBACK TO` a
  savepoint ends those declared after it.
- **WHERE CURRENT OF** in `UPDATE` and `DELETE` names the table row the cursor is on. The
  cursor reads that table alone: no join, grouping, aggregate, `DISTINCT`, window function
  or set operator (`cursor "c" is not a simply updatable scan of table "t"`). `FOR UPDATE` may be
  of a join that is [one-to-one](#updatable-joins-and-unions) with one table alone (the
  standard's T111): it is that table's. A row the
  cursor's transaction updated is still the cursor's; one deleted since is not there,
  and the statement changes nothing. Off a row: `cursor "c" is not positioned on a row`.
- Unlike PostgreSQL's, a cursor over `ORDER BY` without `FOR UPDATE` writes its row too, and
  one `FOR READ ONLY` does not (the standard's: `cursor "c" is declared FOR READ ONLY`).
  `FOR UPDATE` refuses a query a cursor cannot write through, and `INSENSITIVE` or `WITH HOLD`
  with it (PostgreSQL's). With `OF` an `UPDATE` through the cursor sets those columns only
  (`cursor "c" is not FOR UPDATE OF column "x"`); PostgreSQL's `OF table` names them all. It
  locks nothing more: a transaction holds the files.
- **SCROLL ... FOR UPDATE** (the standard's F831 and F832; PostgreSQL refuses it) goes every way
  and shows what is written through it: a row updated has its new values when it is fetched
  again, in its old place; one deleted is gone, and the cursor is before the next row, on none.
- **SENSITIVE** (the standard's T231; PostgreSQL has none) shows every change of its transaction,
  its order included: when something was written since the last use, the query runs again. The
  cursor stays on its table row, wherever that is now; when the row is gone, it is before the
  next one left. The query reads one table, as for `WHERE CURRENT OF` (`SENSITIVE needs a query
  of one table ...`, SQLSTATE `36001`). `WITH HOLD`, it shows no more changes after the `COMMIT`.
- **In a procedure's body** a cursor is the `CALL`'s own: it ends with it, and hides one of
  that name around it, which the body sees otherwise. `FETCH ... INTO` puts the row's values
  into `OUT` and `INOUT` parameters (elsewhere there is nothing to put them into: an error);
  without a row they keep what they have, and `GET DIAGNOSTICS` gives `02000`.

```sql
CREATE PROCEDURE next_due (INOUT order_id integer, OUT due_on date)
  BEGIN ATOMIC
    DECLARE late CURSOR FOR SELECT id, due FROM orders WHERE id > order_id ORDER BY id;
    OPEN late;
    FETCH NEXT FROM late INTO order_id, due_on;
    CLOSE late;
  END;
CALL next_due(7, NULL);   -- order_id | due_on: 9 | 2026-03-01
```

**Result sets** (the standard's T471; PostgreSQL's procedures return cursors by name instead):
a procedure with `DYNAMIC RESULT SETS n` returns the cursors `WITH RETURN` that are open when it
ends, in the order they were opened. `ALLOCATE` has a cursor of the caller's go through them:

```sql
CREATE PROCEDURE late_orders (cust integer) DYNAMIC RESULT SETS 2
  BEGIN ATOMIC
    DECLARE late CURSOR WITH RETURN FOR
      SELECT id, due FROM orders WHERE customer_id = cust AND due < CURRENT_DATE ORDER BY due;
    DECLARE total CURSOR WITH RETURN FOR
      SELECT count(*) FROM orders WHERE customer_id = cust;
    OPEN late;
    OPEN total;
  END;
START TRANSACTION;
CALL late_orders(3);
ALLOCATE r CURSOR FOR PROCEDURE late_orders;
FETCH ALL FROM r;    -- the late orders
CLOSE r;             -- r goes on to the next result set
FETCH NEXT FROM r;   -- the count
COMMIT;
```

- A cursor without `SCROLL` returns the rows after its position, read forward only; with it,
  all its rows, and the position. They are read, not written through.
- `CLOSE` after the last one closes the cursor. `ALLOCATE` is then an error, `no additional
  result sets returned` (SQLSTATE `02001`); without a `CALL` before it, `0M000`.
- They are the caller's, the session's or the procedure's that has the `CALL`: until the next
  `CALL` of the same procedure, the end of the transaction, or of the calling procedure. Those
  of a `CALL` outside a transaction, and of cursors `WITH HOLD` after a `COMMIT`, stay.
- With more than n open there is a warning event (`0100E`), and the first n are returned. As
  `DECLARE` opens a cursor, one `WITH RETURN` that is not to be returned is closed.

### Dynamic SQL

A statement that is made when it is needed, or run many times with other values, is a text
(the standard's B030 to B036):

```sql
CREATE TABLE prices (item text, price decimal(6, 2));
PREPARE enter FROM 'INSERT INTO prices VALUES (?, ?)';
EXECUTE enter USING 'tea', 4;
EXECUTE enter USING 'milk', '1.20';
PREPARE above FROM 'SELECT item, price FROM prices WHERE price > ?';
EXECUTE above USING 2;                       -- tea, 4.00
DEALLOCATE PREPARE above;
EXECUTE IMMEDIATE 'DROP TABLE prices';
```

- **PREPARE** reads and plans the text, and runs nothing of it: a table or a column that is
  not there is an error then. A name in use gets the new statement; when `PREPARE` fails, it
  keeps the one it had. The text is any expression without columns, `'SELECT ' || '1'` too.
  It has one statement and no `--` comment (`/* */` is allowed), and that statement is none
  of these, nor of cursors, nor `GET DIAGNOSTICS`.
- **EXECUTE** runs the statement as if it stood there: a query gives its rows, a write its
  `RETURNING`'s and its count, a `CALL` its procedure's. After a change of the tables it is
  planned again.
- **EXECUTE IMMEDIATE** runs a text once: no query, and no `?`.
- **Parameters** are `?`, as many as the values of `USING` (SQLSTATE `07001`; `07004` without
  `USING`). Each has the type its place asks for: that of the other side of an operator, of
  the column it is stored in, of the routine's parameter (which so chooses between
  [overloaded](#overloading) ones), an interval next to a date. `EXECUTE` converts the value
  to it by a `CAST`, without the type's length, so `'1.20'` above is a number, and `'x'` there
  an error. Where nothing tells the type, as in `SELECT ?`, it is a text, as PostgreSQL's (the
  standard refuses it). `$1`, `$2` are the first and the second value, wherever they stand and
  however often; one that would need two types is an error (`42P08`).
- **Dynamic cursors**, those of a prepared query, and **descriptor areas**, which tell its columns
  and parameters: [below](#dynamic-cursors).
- An `OUT` argument of a `CALL` that is a `?` takes no value of `USING`.
- **Names** are identifiers, or values (`PREPARE 'p' FROM ...`, `EXECUTE GLOBAL ?`): the
  standard's extended names, which are apart from the identifiers, and those of `GLOBAL` from
  those of `LOCAL`, the default. The value is itself an identifier's text (`30000` if not).
- The statements are the session's: another handle does not see them, and a `ROLLBACK` keeps
  them.
- PostgreSQL's forms name the same statements. `PREPARE p (integer) AS SELECT $1 + 1` takes a
  query or a write only, and a name in use is an error (`42P05`); `EXECUTE p (5)`;
  `DEALLOCATE p`, `DEALLOCATE ALL`.

The Lua API has [prepared statements](lua-api.md#prepared-statements) of its own; its parameters
may give the names, texts and values of these.

**In a procedure's body** (the standard's T652) stand all of these but PostgreSQL's forms; not in
a function's or a trigger's:

```sql
CREATE TABLE stock (item varchar(20) PRIMARY KEY, amount integer);
CREATE PROCEDURE count_rows (tab varchar(30), least integer, OUT n integer)
  BEGIN ATOMIC
    PREPARE p FROM 'SELECT count(*) FROM ' || tab || ' WHERE amount >= ?';
    EXECUTE p INTO n USING least;
  END;
INSERT INTO stock VALUES ('tea', 3), ('milk', 0);
CALL count_rows('stock', 1, NULL);              -- n: 1
```

- The text sees no parameter of the procedure: `USING` passes them. What it names is not known
  before it runs, so that `DROP` and `ALTER TABLE ... RENAME` do not see it. A text put together
  from others' input runs what is in it: pass values with `USING`.
- **INTO** puts the row of a query, of a `RETURNING` or of a `CALL`'s `OUT` parameters into the
  procedure's `OUT` and `INOUT` ones. Without a row they stay, and `GET DIAGNOSTICS` gives `02000`;
  more than one is an error (`21000`), and so is a query without `INTO` (`07007`; outside a body it
  gives its rows). `GET DESCRIPTOR` puts its items into them too; `DATA` needs one of the item's
  type, as long or longer (`22005`).
- The names of statements, cursors and descriptor areas are the `CALL`'s own: they end with it, and
  hide those around it, which it sees otherwise. `GLOBAL` ones are the session's.
- A text may have what the body may: no `COMMIT`, no `CREATE SCHEMA`.

#### Dynamic cursors

A [cursor](#cursors) of a prepared query has its values at `OPEN` (the standard's B031, B032 and
B034):

```sql
CREATE TABLE tasks (id integer PRIMARY KEY, title text, done boolean DEFAULT false);
INSERT INTO tasks (id, title) VALUES (1, 'plan'), (2, 'write'), (3, 'test');
PREPARE q ATTRIBUTES 'SCROLL' FROM 'SELECT id, title FROM tasks WHERE id >= ? ORDER BY id';
DECLARE c CURSOR FOR q;
BEGIN;
OPEN c USING 2;
FETCH LAST FROM c;                           -- 3, test
FETCH PRIOR FROM c;                          -- 2, write
EXECUTE IMMEDIATE 'UPDATE SET done = true WHERE CURRENT OF c';
CLOSE c;
OPEN c USING 1;
FETCH NEXT FROM c;                           -- 1, plan
COMMIT;
```

- `DECLARE c CURSOR FOR q` opens nothing, unlike one `FOR` a query, and stands outside a
  transaction too. `q` may be prepared later: `OPEN` looks for it (`26000`; `07005` when it is
  no query), and takes it as it is then.
- `ALLOCATE 'c' CURSOR FOR 'q'` does so for a name that is a value, `[GLOBAL | LOCAL]` before
  each. `q` is there already, and `'c'` not (`34000`). `OPEN`, `FETCH`, `MOVE`, `CLOSE` and
  `WHERE CURRENT OF` take such a name.
- `ATTRIBUTES` is a text with any of `[NO] SCROLL`, `WITH` or `WITHOUT HOLD`, `WITH` or `WITHOUT
  RETURN`, and `SENSITIVE`, `INSENSITIVE` or `ASENSITIVE`. They go before what `DECLARE` or
  `ALLOCATE` says; an empty text says nothing.
- The query's text may end with `FOR READ ONLY` or `FOR UPDATE [OF column, ...]`.
- In a prepared text, a positioned `UPDATE SET ...` or `DELETE` may leave out its table, the
  cursor's. After `CURRENT OF` stands an identifier, `[GLOBAL | LOCAL]` before it, which finds an
  extended name too; when `c` and `'c'` are both there, it is `ambiguous` (`3C000`).
- While a cursor of it is open, a statement is neither deallocated nor prepared again
  (`24000`). With the statement go the cursors allocated for it, and the statements prepared for
  the cursors.

#### Descriptor areas

An SQL descriptor area is told what the columns of a statement are, or its parameters, and holds
their values (the standard's B031, B032, B035, B036):

```sql
CREATE TABLE prices (item varchar(20) PRIMARY KEY, price decimal(6, 2));
INSERT INTO prices VALUES ('tea', 4);
PREPARE p FROM 'SELECT item, price FROM prices WHERE price > ?';
ALLOCATE DESCRIPTOR i WITH MAX 5;
ALLOCATE DESCRIPTOR o WITH MAX 5;
DESCRIBE INPUT p USING DESCRIPTOR i;
SET DESCRIPTOR i VALUE 1 DATA = 3.5;
DESCRIBE OUTPUT p USING DESCRIPTOR o;
GET DESCRIPTOR o n = COUNT, k = KEY_TYPE;                  -- n | k: 2 | 1
GET DESCRIPTOR o VALUE 1 n = NAME, t = TYPE, l = LENGTH;   -- n | t | l: item | 12 | 20
EXECUTE p INTO DESCRIPTOR o USING DESCRIPTOR i;
GET DESCRIPTOR o VALUE 2 v = DATA;                         -- v: 4.00
DEALLOCATE DESCRIPTOR o;
```

- **ALLOCATE [SQL] DESCRIPTOR** makes an area of `WITH MAX` items (100, and 10000 at most), whose
  name is an identifier or a value, as a statement's. It is the session's until `DEALLOCATE`.
- **DESCRIBE** `[OUTPUT] p` tells the columns of a query (or of a write's `RETURNING`), or the `OUT`
  and `INOUT` parameters of a `CALL`; `DESCRIBE INPUT p` the statement's `?`; `DESCRIBE CURSOR c
  STRUCTURE` (T472) the result set of a cursor of `ALLOCATE ... FOR PROCEDURE`. With more columns
  than items only `COUNT` is given, and a warning event.
- **GET DESCRIPTOR** gives a row with a column for each target, `COUNT`, `TOP_LEVEL_COUNT`,
  `KEY_TYPE`, `DYNAMIC_FUNCTION` and `DYNAMIC_FUNCTION_CODE` of the area, or with `VALUE n` the
  item's; no row for an item after `COUNT`. What the item has not is NULL, so the `LENGTH` or
  `PRECISION` of a type without a limit.
- **SET DESCRIPTOR** puts `COUNT`, or an item's `TYPE`, `LENGTH`, `PRECISION`, `SCALE`,
  `DATETIME_INTERVAL_CODE`, `INDICATOR` (below 0: NULL), `DATA`, ... in the standard's order,
  whatever theirs: `TYPE` puts its defaults into the others (`LENGTH` 1, `SCALE` 0), and `DATA` is
  last. It goes when another is set later. A value that is none of the type is an error
  (`22005`).
- `COPY` and names after `PTF` are for the areas of [component
  procedures](#table-functions-with-component-procedures).
- `USING DESCRIPTOR` of `EXECUTE` and `OPEN` takes the values of the first `COUNT` items, and `INTO
  DESCRIPTOR` of `EXECUTE` and `FETCH` puts one row (`21000` for more) into them, cast to the types
  they have: so `DESCRIBE` comes first, and a `SET` of `TYPE` converts. Without a row they stay.
- `TYPE` has the standard's codes, `4` for `integer`, `12` for `varchar`, `40` for `text`, ...;
  below 0 those the standard has none for: `-1` JSON, `-2` `DECFLOAT`, `-3` any value, `-4` an
  extension's type. `PRECISION` of `integer` is in bits, as in `INFORMATION_SCHEMA`.
- `CHARACTER_SET_SCHEMA` and `CHARACTER_SET_NAME` are those of a text's [character
  set](#character-sets), `flatql` and `UTF8` without one; put into an item, they are what its `DATA`
  must be of.
- `WITH NESTING` lets the item of an array or a multiset be followed by one of its element, with
  `LEVEL` 1, and that of a [row](#rows) (`TYPE` 19) by the `DEGREE` ones of its fields. Those in
  another take and give no `DATA`; without them the array's, multiset's or row's does not either.
- `KEY_TYPE` is 1 when the columns have the table's primary key, 2 for another key, else 0, and
  `KEY_MEMBER` 1 for the columns of it. (To the letter, all columns together are a key of any query;
  here they are none.)

### Flagging

With `PRAGMA flagging = on` (for the session), or `flatql.open(path, { flagging = true })`,
a statement that uses what is not the standard's SQL (the standard's F812, and F813 in part) gives
a warning event for each such thing, once, before it runs: `{ kind = "warning", message =
"non-standard SQL: LIMIT" }` (to `on_event`, else `db:events()`). The statement runs as
it would without. What is flagged:

- **Operators**: `==`, `!=`, `%`, the bitwise ones (`&`, `|`, `~`, `<<`, `>>`), `->` of JSON (not
  of a [reference](#references)) and `->>`; `x IS y` other than `IS [NOT] NULL | TRUE | FALSE |
  UNKNOWN | JSON` and `IS [NOT] DISTINCT FROM`; `x NOT NULL`, `ISNULL`, `NOTNULL`, `GLOB`,
  `REGEXP`, `MATCH` (but a foreign key's).
- **Names and values**: `` `quoted` `` and `[quoted]` names (not a JSON column's `[1]`), a
  `"double-quoted"` name taken as a string (when the statement is planned: a prepared query's
  first run), and parameters but `?` (`?N`, `:a`, `@a`, `$a`).
- **Queries**: `LIMIT`, `SELECT` without `FROM`, `UPDATE ... FROM`, `RETURNING`.
- **Calls** of built-in functions the standard does not have (`length()`, `substr()`,
  `group_concat()`, `nextval()`, ...): not those its syntax calls (`SUBSTRING(s FROM
  n)`), a routine of the database's or an extension's function.
- **Writes**: `INSERT OR ...` and `REPLACE`, `ON CONFLICT`, `SET column.field = v` of a
  [row](#rows).
- **Definitions**: `IF [NOT] EXISTS`, `TEMP` / `TEMPORARY` (the standard's are `GLOBAL` and
  `LOCAL TEMPORARY`, which flatql takes too), `CREATE` / `DROP INDEX`, `INDEXED BY`,
  `AUTOINCREMENT`, `WITHOUT ROWID`, `STRICT`, a table's `USING` and `WITH (...)`, `VIRTUAL`,
  `MATERIALIZED`, `RAISE`, `COMMENT ON`, `CREATE` / `DROP EXTENSION`, `DATABASE`, `ADD COLUMN`
  of a [system-versioned table](#system-versioned-tables), and a trigger's SQLite form (`BEGIN ...
  END` without `ATOMIC`).
- **Other statements**: `BEGIN` (the standard's is `START TRANSACTION`), `END`, `USE`,
  `PRAGMA`, `ATTACH`, `DETACH`, `VACUUM`, `REINDEX`, `ANALYZE`, `EXPLAIN`, `MOVE`,
  `FETCH n | ALL | FORWARD | BACKWARD`, `CLOSE ALL`, `SET TIME ZONE` with `DEFAULT`, a number
  or a text.
- **Dynamic SQL**: PostgreSQL's forms, and a name, a text or a value of `USING` that is no
  parameter. What is in the text is flagged when it runs.
- **XML**: `xml '...'`, `XMLPARSE` without `PRESERVE` or `STRIP WHITESPACE`, a text as what
  `XMLSERIALIZE` takes, `PASSING` without `BY REF` or `BY VALUE`.

- **Types** that the standard does not let together, by what the columns are declared (F813; the
  standard's word is "Catalog Lookup"). flatql converts the values, as SQLite does; PostgreSQL
  refuses most of these:

```sql
CREATE TABLE t (id integer, name varchar(20), d date);
SELECT id FROM t WHERE name = 5;       -- non-standard SQL: character varying = integer
SELECT id FROM t WHERE d = '2026-01-01';   -- date = character: write DATE '2026-01-01'
SELECT id || name, d + 1 FROM t;       -- integer || character varying; date + integer
SELECT upper(id) FROM t WHERE id;      -- upper() of integer; WHERE of type integer
INSERT INTO t (id) VALUES ('7');       -- character for a column of type integer
```

  | What | The standard's rule |
  |---|---|
  | comparisons, `IN`, `BETWEEN`, `IS DISTINCT FROM`, `= ANY`, `LIKE`, `nullif`, `CASE x WHEN` | numbers with numbers, texts with texts, a `DATE` with a `DATE` and not a `TIMESTAMP`, ... |
  | `+`, `-`, `*`, `/`, `\|\|` | numbers; a datetime and an interval; texts, binary strings or arrays |
  | `WHERE`, `ON`, `HAVING`, `WHEN`, `FILTER`, `AND`, `OR`, `NOT` | a boolean |
  | arguments of the standard's functions and of routines | of the parameter's kind of type |
  | `CAST` | those of its table (9075-2 6.13): no boolean to a number, no date to one |
  | `UNION`, `VALUES`, `CASE`, `coalesce`, `ARRAY[...]` | one kind of type for all |
  | `INSERT`, `UPDATE`, `MERGE`, `DEFAULT`, generated columns, what a routine returns | that of the column |

  They are found when the statement is planned: a prepared query's first run. A view, a routine, a
  trigger or a table is looked at when it is made, not when it is used; nothing is said of one that
  names a table there is not yet. Nothing is said either of a parameter, `NULL`, a column without a
  type, JSON, XML, rows and user-defined types. Other rules that depend on the catalog are not
  looked at.

Not flagged: type names (SQLite's `TEXT`, a column without a type), and what fails anyway. A
keyword used as a name is not its keyword.

### Foreign data (SQL/MED)

The standard's way to data that is not the database's own is SQL/MED (ISO/IEC 9075-9): a
*foreign-data wrapper* knows a kind of source, a *server* is one source, a *user mapping*
says how a user reaches a server. flatql has PostgreSQL's statements and meaning
(`commands/foreigncmds.c`); SQLite's virtual tables are its own extension, not taken.

```sql
CREATE FOREIGN DATA WRAPPER flatql_fdw HANDLER flatql_fdw_handler VALIDATOR flatql_fdw_validator;
CREATE SERVER archive FOREIGN DATA WRAPPER flatql_fdw OPTIONS (path '../archive');
CREATE USER MAPPING FOR PUBLIC SERVER archive;
ALTER SERVER archive OPTIONS (ADD updatable 'false');
SELECT * FROM flatql.foreign_servers;
```

- A wrapper names its handler (what reads and writes the source) and its validator (what
  checks options): Lua modules of the kind `fdw`, built in or an
  [extension's](extensions.md). flatql has `file_fdw_handler`, `file_fdw_validator`,
  `flatql_fdw_handler` and `flatql_fdw_validator` built in; without a validator any
  option is taken. A name that is no such module is PostgreSQL's `function h() does not
  exist`.
- `OPTIONS (name 'value', ...)`: values are strings, names identifiers (folded to lower
  case unless quoted), kept in their order. In `ALTER`, each is `ADD` (the default), `SET`
  or `DROP name`: `option "x" provided more than once`, `option "x" not found`. A
  validator refuses an option as PostgreSQL's do, with PostgreSQL's hint appended: `invalid
  option "pth"; perhaps you meant the option "path"`, or `...; there are no valid options
  in this context`.
- Options by wrapper and object:

  | Wrapper | Server | Foreign table | Column |
  |---|---|---|---|
  | file_fdw | none | `filename`, `format`, the format's own (csv's `delimiter`) | none |
  | flatql_fdw | `path`, `updatable` | `schema_name`, `table_name`, `updatable` | `column_name` |

  User mappings take none with either. [file_fdw](#file_fdw) reads files,
  [flatql_fdw](#flatql_fdw) another flatql database.
- They belong to the database (as extensions do) and are kept in its `.flatql/`
  ([foreign_data_wrappers, foreign_servers, user_mappings](metadata.md)); a transaction
  undoes them. These statements are the only way to write those tables.
- flatql has one user, the handle's: `FOR USER`, `CURRENT_USER`, `CURRENT_ROLE` and
  `SESSION_USER` name it (stored `current_user`), `PUBLIC` every user (`public`); another
  name is `role "x" does not exist`. The mapping that applies is the user's own, else
  `PUBLIC`'s, as in PostgreSQL.
- `DROP SERVER` and `DROP FOREIGN DATA WRAPPER` refuse an object others depend on (`cannot
  drop server s because other objects depend on it`) unless `CASCADE`, which drops them
  too (notice `drop cascades to ...`). `IF EXISTS` and `IF NOT EXISTS` give PostgreSQL's
  notices; `ALTER ... HANDLER` and `VALIDATOR` its warnings.
- Not taken: `CONNECTION` of a wrapper and `OWNER TO` (`UNSUPPORTED`: flatql has no
  roles); `CREATE TEMP SERVER` is a syntax error, as in PostgreSQL.

### Foreign tables

A foreign table is a table of a server: its columns are declared here, its rows are the
source's, read and written by its wrapper's handler at each statement.

```sql
CREATE EXTENSION textkit;   -- its lines_fdw (example/foreign/tables.sql)
CREATE FOREIGN DATA WRAPPER lines HANDLER lines_fdw_handler VALIDATOR lines_fdw_validator;
CREATE SERVER notes FOREIGN DATA WRAPPER lines;
CREATE FOREIGN TABLE chores (task TEXT NOT NULL, minutes INTEGER, who TEXT DEFAULT 'me')
  SERVER notes OPTIONS (rows 'dishes|15|ann;laundry|90|bob');
SELECT * FROM chores WHERE who = 'ann';
INSERT INTO chores (task, minutes) VALUES ('bins', 30) RETURNING *;
```

- Columns are a table's, with `OPTIONS (...)` of their own after the type (the wrapper's
  validator checks them, and the table's). `PRIMARY KEY`, `UNIQUE` and `REFERENCES` are
  refused (`primary key constraints are not supported on foreign tables`): the rows are
  the source's, flatql has no index of them (`CREATE INDEX`: `cannot create index on
  relation "t"; ...`). `NOT NULL` and `CHECK` are kept but not enforced: they say what
  the source holds (PostgreSQL's `create_foreign_table.sgml`). A `DEFAULT` and a generated
  column are computed here, a generated column on every row read.
- Each statement reads the rows again; nothing is kept between statements (a correlated
  subquery reads them each time it runs). A value is converted to its column's type as a
  file's is: one that does not convert is an error (`cannot store TEXT value in INTEGER
  column t.id`). In `SELECT`, `WHERE`'s comparisons of a column with a value (`=`, `<`,
  `<=`, `>`, `>=`, not in an outer join's table) are given to the wrapper, which may read
  fewer rows with them: only those of the BINARY collation, the value converted as the
  column compares it (`id = '15'` gives `15` for an `INTEGER` column), as postgres_fdw
  sends only what the source compares alike. `WHERE` still checks every row.
- `INSERT`, `UPDATE` and `DELETE` go through the wrapper, row by row; a row it gives back
  is the row as stored (`RETURNING` shows it). `UPDATE` and `DELETE` read the rows first;
  a trigger's statement on the table an outer statement is writing works on the rows that
  one read (as on a table), on another foreign table it reads them. A wrapper that cannot
  write refuses as PostgreSQL does (`cannot insert into foreign table "t"`, `cannot update
  ...`, `cannot delete from ...`); one without a handler cannot be read (`foreign-data
  wrapper "w" has no handler`). Triggers on a foreign table fire as on a table. `ON
  CONFLICT` finds no conflict (there is no key).
- The wrapper takes part in the transaction (PostgreSQL's callbacks): it begins when
  first used, is told of `SAVEPOINT`, `RELEASE` and `ROLLBACK TO`, prepares before flatql
  writes its files (a failure there fails the commit, flatql's changes undone with it),
  commits after, aborts when the transaction is rolled back. flatql cannot undo what a
  wrapper did: a statement that fails after writing through one aborts the wrapper's
  transaction, as an error does in PostgreSQL, while flatql's goes on without the
  statement (an inner `db:transaction()` of the Lua API that fails, the same). Atomic
  with flatql's files is only what the wrapper makes so.
- `DROP TABLE` refuses one (`"t" is not a table; use DROP FOREIGN TABLE to remove a
  foreign table`), `DROP FOREIGN TABLE` a table; `DROP SERVER ... CASCADE` drops its
  foreign tables. `ALTER FOREIGN TABLE` (or `ALTER TABLE`) renames, adds and drops columns
  as `ALTER TABLE` does, and changes options; `IF EXISTS` gives PostgreSQL's notice.
- `flatql.tables` records one with type `foreign`, its server and options, and
  [`table_list`](metadata.md#computed) lists it with type `foreign`; the command line's
  `.schema` prints its `CREATE FOREIGN TABLE`. `EXPLAIN QUERY PLAN` shows `SCAN t FOREIGN
  TABLE`, with what the wrapper says in parentheses.
- Not taken: `INHERITS`, `LIKE`, `PARTITION OF`.

### IMPORT FOREIGN SCHEMA

`IMPORT FOREIGN SCHEMA remote FROM SERVER s INTO db` asks the server's wrapper for the
tables of its schema `remote` and creates a foreign table in `db` for each, as PostgreSQL
does (`foreigncmds.c` `ImportForeignSchema`): the wrapper writes `CREATE FOREIGN TABLE`
statements, flatql runs them. `LIMIT TO (t, ...)` keeps those tables only, `EXCEPT (t,
...)` leaves them out; names are compared with case ignored, as flatql's names are
(PostgreSQL compares them exactly).

```sql
IMPORT FOREIGN SCHEMA main LIMIT TO (stock, moves) FROM SERVER warehouse INTO main
  OPTIONS (import_default 'true');
```

- One already there fails the statement, which creates none (`table stock already
  exists`). A missing `db` is `schema "x" does not exist`; a wrapper without `import`
  (file_fdw's) `foreign-data wrapper "w" does not support IMPORT FOREIGN SCHEMA`.
- `OPTIONS` are the wrapper's: [flatql_fdw](#flatql_fdw)'s are postgres_fdw's.

### flatql_fdw

PostgreSQL's postgres_fdw (`contrib/postgres_fdw`) without the network: a server is
another flatql database, its tables the foreign tables'. Reads see its rows, writes are
statements on its tables (their constraints, indexes, triggers and foreign keys act there,
as a remote PostgreSQL's do), and its database commits with this one, atomically
(example/foreign/flatql_fdw.sql).

```sql
CREATE FOREIGN DATA WRAPPER flatql_fdw HANDLER flatql_fdw_handler VALIDATOR flatql_fdw_validator;
CREATE SERVER warehouse FOREIGN DATA WRAPPER flatql_fdw OPTIONS (path '../warehouse');
CREATE FOREIGN TABLE stock (sku TEXT, qty INTEGER) SERVER warehouse;
IMPORT FOREIGN SCHEMA main EXCEPT (stock) FROM SERVER warehouse INTO main;
```

- The server's `path` is a database: a directory or a file, as `flatql.open` takes;
  relative to the directory of the server's database (in memory, the working directory).
  Without one, the server is its own database (postgres_fdw's loopback). It is opened at
  the first statement that uses it, and stays open with the handle: a database of the
  session that SQL does not name (not in `database_list`, not to be `DETACH`ed, not to be
  `ATTACH`ed again: `database ... is already open in this session`). A database the
  session has open already, `main` or an attached one, is that one: a session opens one
  database once. A path within one, or holding one, is refused.
- A foreign table's `schema_name` (default: the name of its own database, as the server
  names it: `main` for one in `main`, or in an attached database whose server has no
  path) and `table_name` (default: its name) name the remote table, or view; a
  column's `column_name` (default: its name) the remote column. A database opened by path
  has only `main` (`schema "x" is not present on foreign server "s"`); a server without a
  path has this session's databases. A missing table or column fails the statement that
  uses it: `relation "main.t" does not exist on foreign server "s"`, `column "c" of
  relation "main.t" does not exist on foreign server "s"`; a table that is itself is
  `foreign table "t" refers to itself`.
- Writes: `INSERT` sends every column but those generated here (postgres_fdw does): a
  remote `DEFAULT` applies to none, declare it here too. `UPDATE` sets the columns whose
  values change; `RETURNING` and `AFTER` triggers see the row as stored there, its
  triggers' changes included. A view, or a foreign table, there is read by a query, and
  not written: `cannot update foreign table "t": main.v on server "s" is not a table`.
- `updatable 'false'`, a server's or a table's (the table's wins), makes them read-only
  (`cannot insert into foreign table "t"`).
- One transaction: a failure there undoes the statement here, `ROLLBACK` and savepoints
  undo both, and the commit writes both databases' files under one
  [super-journal](transactions-and-concurrency.md#several-databases), a crash leaving both or
  neither.
- `IMPORT FOREIGN SCHEMA` creates a foreign table for each table and view of the remote
  schema (and each file of a format there), with `column_name`, `schema_name` and
  `table_name`, and its columns' types. postgres_fdw's options: `import_collate`
  (`COLLATE`, default true), `import_default` (`DEFAULT`, default false),
  `import_generated` (generated columns, default true), `import_not_null` (`NOT NULL`,
  default true); another is `invalid option "x"`. Keys and `CHECK`s are not imported, as
  in PostgreSQL.
- `EXPLAIN QUERY PLAN` shows `SCAN t FOREIGN TABLE (Remote Table: main.t)`. `WHERE` is not
  sent there: every row of the remote table is read
  ([costs](performance-and-limits.md#foreign-tables)).

### file_fdw

PostgreSQL's file_fdw (`contrib/file_fdw`): a foreign table whose rows are a file's, in a
flatql format, read at each statement (example/foreign/files.sql).

```sql
CREATE FOREIGN DATA WRAPPER file_fdw HANDLER file_fdw_handler VALIDATOR file_fdw_validator;
CREATE SERVER logs FOREIGN DATA WRAPPER file_fdw;
CREATE FOREIGN TABLE readings (at TEXT, sensor TEXT, celsius REAL)
  SERVER logs OPTIONS (filename 'readings.log', format 'csv');
```

- `filename` is required (`either filename or program is required for file_fdw foreign
  tables`); a relative name is the directory of the table's database (a subdirectory
  database's own, an attached one's; `temp`'s: `main`'s; in memory, the working
  directory's). `program` is refused (`UNSUPPORTED`:
  flatql runs no programs).
- `format` is a flatql format (`json`, `csv`, `yaml`, `xlsx`, an enabled extension's: not
  PostgreSQL's `text` or `binary`); without it, the file's extension's (`the format of
  "x.log" is not known: the option format names one`). The format's options follow (csv's
  `delimiter`; xlsx's `sheet`, as in `format 'xlsx', sheet 'orders'`, else the first sheet
  that is a table); PostgreSQL's COPY options (`header`, `quote`, `null`, ...) are not
  taken: the format reads its files as a table's.
- The file's columns are matched with the table's by name, case ignored (not by place, as
  COPY does): a column the file lacks is NULL, a field the table does not declare is left
  out. Values are converted to the columns' types; one that does not convert fails the
  statement, whatever its `WHERE` (as COPY does): `cannot store TEXT value in INTEGER
  column t.id`. A missing file is PostgreSQL's `could not open file "x" for reading: No
  such file or directory`, a broken one the format's error, with its place.
- Read-only: `INSERT`, `UPDATE`, `DELETE` are `cannot insert into foreign table "t"`, ...
  `EXPLAIN QUERY PLAN` shows `SCAN t FOREIGN TABLE (Foreign File: name)`.
- A file in the database's directory with a format's extension is a table of the database
  already: give file_fdw files of other names, or outside it.

## Where flatql differs from SQLite

- **Booleans** are values of their own: `TRUE`, JSON's `true`, a `BOOLEAN` column.
  Arithmetic, comparisons, `sum()` and `WHERE` treat them as 1 and 0; they stay
  booleans otherwise (`typeof(TRUE)` is `'boolean'`, `TRUE || ''` is `'true'`).
  Comparisons and `LIKE` still give 1 / 0, as in SQLite.
- **Integers** go up to ±(2⁵³−1); a result beyond is an [exact decimal](#exact-decimals)
  (SQLite: an INTEGER up to 2⁶³ − 1, then a REAL, or an error for `sum()`). Operations are
  exact: `1e300 % 7` takes the exact integer value of `1e300`. The bitwise operators work on
  64-bit integers as SQLite's do (`-1 & 255` is 255, `1 << 63` wraps).
- **`percentile_disc`** gives the standard's value: of 1, 2, 3, 4 at 0.3 it is 2, SQLite's
  1.0; it is one of its argument's values, texts and dates too
  ([Aggregates](functions.md#aggregates)).
- **Numbers with a point** are decimals, as in the standard and PostgreSQL, where SQLite's are
  REALs. What changes, and how to write the REAL:

  | In SQLite | In flatql | The REAL |
  |---|---|---|
  | `0.1 + 0.2` is `0.30000000000000004` | `0.3` | `0.1e0 + 0.2` |
  | `10.0 / 4` is `2.5` | `2.5000000000000000` | `10e0 / 4` |
  | `1.0 / 3 * 3` is `1.0` | `0.99999999999999999999` | `1e0 / 3 * 3` |
  | `avg(n)` of 1 and 2 is `1.5` | `1.5000000000000000` | `avg(CAST(n AS REAL))` |
  | `5.5 % 2` is `1.0` (of the integer parts) | `1.5` | `5.5e0 % 2` |
  | `round(1.005, 2)` is `1.0` | `1.01` | `round(1.005e0, 2)` |
  | `round(2.5)`, `ceil(2.1)` are `3.0` | `3` | `round(2.5e0)`, `ceil(2.1e0)` |
  | `'[1.50]' ->> 0` is `1.5` | `1.50` | `CAST('[1.50]' ->> 0 AS REAL)` |
  | `typeof(0.5)` is `'real'` | `'decimal'` | `5e-1` |

  A column declared `REAL` still holds REALs, and `real_column * 1.2` is one. A view, a
  `CHECK`, a generated column or an index over an expression made before has the new meaning
  when it is computed. In Lua such a result is [text](lua-api.md#values).
- **REAL to text** uses SQLite's format (up to 17 significant digits, the fewest that
  give the number back) with correctly rounded digits; about one value in sixty prints
  its last digit differently from SQLite.
- **Types** are always enforced (above), with more type names than `STRICT` allows, and so
  are [lengths and ranges](#types), which SQLite ignores: `VARCHAR(3)` refuses `'abcd'`,
  `SMALLINT` refuses 40000, `CHAR(4)` pads `'ab'` with spaces, `DECIMAL(5, 2)` rounds 1.234 to
  1.23, refuses 1000 and holds [exact decimals](#exact-decimals), not REALs. For a text of
  any length write `TEXT` or `VARCHAR`. A table made before keeps its values, a `DECIMAL`
  column's read as decimals.
- **Errors, not `NULL` or 0**, as in the standard: a division by zero (SQLite: `NULL`;
  write `x / NULLIF(y, 0)`), a math function outside its domain (`sqrt(-1)`, `ln(0)`:
  `NULL`; write `CASE WHEN x > 0 THEN ln(x) END`), a `CAST` of text that is no number
  (`CAST('abc' AS INTEGER)`: 0, and 12 for `'12abc'`) or of a number beyond the type. Text in
  arithmetic is read as SQLite does (`'abc' + 1` is 1), a REAL too large is infinite, and
  SQLite's date functions give `NULL` for what is no date. A `CHECK`, a generated column or
  a view made before has the new meaning when it is computed.
- **`CAST`** to `BOOLEAN` gives `false` for 0 and `'false'`, `true` for other numbers and
  `'true'` (any case). `CAST(x AS JSON)` reads text as JSON (an error when it is not) and
  makes numbers and booleans JSON scalars.
- **Collations**: the two sides of a comparison have the same rights, as in the standard and
  PostgreSQL. With `a TEXT COLLATE NOCASE, b TEXT`, `b = a` ignores case as `a = b` does (SQLite
  takes the left side's collation, `BINARY` there), and columns or `COLLATE`s of two different
  collations are [an error](functions.md#collations). Views, triggers and `CHECK`s made before
  mean this too.
- **`upper()` and `lower()`** map every letter Unicode does (`upper('é')` is `É`), the
  standard's; `NOCASE` and names still know the case of ASCII letters only.
- **Strings on lines of their own**, `'abc'` and below it `'def'`, are one string, as in the
  standard; in SQLite the second is an alias ([literals](#expressions)).
- **`LIKE`** is case-sensitive, as in the standard: `'ABC' LIKE 'abc'` is 0, whatever the
  collation. For SQLite's, which ignores the case of ASCII letters, write `lower(x) LIKE
  'abc%'`; views, triggers and `CHECK`s made before mean the new `LIKE` too.
- **`BINARY` and `VARBINARY`** columns hold blobs, as in the standard; to SQLite, and to
  flatql until 0.12.0, these names mean NUMERIC. A table whose `BINARY` column holds numbers
  now fails to read: declare the column `NUMERIC` in the database's `columns.json` first.
- **Two blobs** give a blob with `||`, and `trim()` of a blob is a blob without the zero bytes
  at its ends; `LIKE` of two blobs compares bytes, `_` being one. All are the standard's; in
  SQLite they are of texts, and give a `TEXT`. A blob and a text are still a text together.
- **JSON** is a type (as in PostgreSQL; `JSONB` is the same): a value keeps its text as
  written, `typeof()` is `'json'`, and comparisons, `GROUP BY`, `DISTINCT`, `UNIQUE` and
  `ORDER BY` see its structure as PostgreSQL's jsonb does: `'{"a": 1, "b": 2}'` equals
  `'{"b":2,"a":1.0}'`. Text compared with a JSON column or a JSON function's result is
  read as JSON. In SQLite JSON is text. The [JSON functions](functions.md#json) give
  JSON values, booleans as booleans and JSON values put in as JSON; `json_array()` leaves
  NULLs out, as the standard's; there is no JSONB (`jsonb_*` are the `json_*` functions).
- **Dates and times** are types ([above](#dates-and-times), PostgreSQL's): a column
  declared `DATE`, `TIME`, `TIMETZ`, `TIMESTAMP`, `TIMESTAMPTZ` or `INTERVAL` holds such values,
  where SQLite gives these names NUMERIC affinity. Until 0.12.0 flatql did as SQLite: a
  table whose `DATE` column holds numbers now fails to read (`does not fit its type
  date`), and one whose column holds dates is not read by 0.11.0. `CURRENT_DATE`,
  `CURRENT_TIME` and `CURRENT_TIMESTAMP` are such values too, not text; SQLite's date
  functions give text as they did: `datetime('now')` is what `CURRENT_TIMESTAMP` is in SQLite.
- **A `COMMIT` that fails** on a deferred foreign key, `UNIQUE` or assertion undoes the
  transaction and ends it, as in the standard and PostgreSQL; SQLite's leaves it open. To
  see what is wrong while it can be mended, run `SET CONSTRAINTS ALL IMMEDIATE` first.
- **XML** is a type ([above](#xml)): a column declared `XML` holds only well-formed XML, where
  SQLite gives the name NUMERIC affinity.
- **Metadata** is the `flatql` database (`flatql.tables`, `flatql.columns`,
  `flatql.indexes`, `flatql.index_columns`, `flatql.constraints`, `flatql.settings`), not
  `sqlite_schema` (no `sqlite_schema` or `sqlite_master` table: `flatql.tables` has what
  they would, with the `CREATE` text in `sql`).
- **PRAGMA** has SQLite's that list a schema or check it, and those of its settings that
  mean something for files ([Metadata](metadata.md#pragmas)): `table_info`, `table_xinfo`,
  `table_list` and `database_list` (the last two giving flatql's own columns), `index_list`,
  `index_info`, `index_xinfo`, `integrity_check`, `quick_check`, `foreign_key_list`,
  `foreign_key_check` ([Foreign keys](#foreign-keys)), `function_list`, `collation_list`,
  `pragma_list`, `compile_options`, `user_version`, `application_id`, `recursive_triggers`,
  `busy_timeout`, `cache_size` (KiB,
  [Performance](performance-and-limits.md#memory-and-cache_size)), `foreign_keys`,
  `defer_foreign_keys`, `optimize`, and flatql's `isolation_level`
  ([Transactions and concurrency](transactions-and-concurrency.md#choosing-the-level)),
  `backup_keep` ([Extensions](extensions.md#backups)), `stream_size` (bytes,
  [Performance](performance-and-limits.md#large-files-stream_size)), `work_mem` (KiB,
  [Performance](performance-and-limits.md#temporary-files-work_mem)) and `flagging`
  ([Flagging](#flagging)). Any other `PRAGMA` fails with `UNSUPPORTED`, where SQLite ignores
  one it does not know; those of SQLite's pages, journal and b-trees (`page_size`,
  `journal_mode`, `synchronous`, ...) have nothing to set.
  - `index_list` shows the index flatql keeps for an `INTEGER PRIMARY KEY`
    (`flatql_autoindex_t_1`, origin `pk`), which SQLite has none of (its rowid is the
    key); the automatic ones are `flatql_autoindex_*`, not `sqlite_autoindex_*`.
    `index_xinfo` has no last row for the rowid.
  - `integrity_check` checks each declared table's rows against its NOT NULLs (`NULL
    value in t.c`), CHECKs (`CHECK constraint failed in t`) and types' lengths and ranges
    (`value too long for type character varying(3) in t.c`), and reports a file that
    fails to read (`cannot read t: t.json:3: ...`: a value of another type, a duplicate
    key, its syntax) or whose [`$schema`](schema-and-types.md#a-tables-schema-in-its-file) does
    not say what the table is, where SQLite reports its pages and indexes; flatql's indexes are made
    from the rows. `quick_check` is the same.
  - `user_version` and `application_id` are the unit's (`flatql.settings`; its
    subdirectories share them), `temp`'s the session's.
  - `function_list` gives flatql's functions (`builtin` 0 for an extension's).
- **No rowid**: a table has no hidden `rowid`, `oid` or `_rowid_` column (`no such column:
  rowid`), only an `INTEGER PRIMARY KEY` it declares. A file keeps no number for a row,
  and a row's place changes when one before it is deleted, so a rowid would not stay the
  row's. `last_insert_rowid()` is the `INTEGER PRIMARY KEY` of the last row inserted, else
  its place.
- **Foreign keys** are checked unless the session, the open option or the database's
  setting says not (SQLite: only after `PRAGMA foreign_keys = on`). `PRAGMA
  foreign_key_check`'s `rowid` is the `INTEGER PRIMARY KEY`, else the row's place.
- **A column assigned twice** in one `SET` (`SET a = 1, a = 2`) is an error, as in the standard and
  PostgreSQL (`42601`); SQLite takes the last value.
- **`t.c [1]`** on a JSON column is [its element](#the-simplified-accessor), not `t.c` with
  the alias `1`; and `t.c.name`, where SQLite has no such column, its member. `x [1]` is an
  element too when `x` is an [array](#arrays), and `ARRAY [1]` an array, not a column's alias.
- **Table-valued functions** have no `rowid`; `json_each` and `json_tree` read no JSONB
  blob, and give `true` and `false` as booleans. `json_tree`'s root row's `path` is its
  container's (SQLite 3.54.1 gives `$` unless the root is its container's first
  element). A comparison of `generate_series`'s `value` with text bounds nothing (as
  later SQLite; 3.54.1 reads the text as a number).
- **A STORED generated column** read from a file is computed again, the expression
  winning over the file's value (SQLite trusts what its file has).
- **Isolation levels** and `SET TRANSACTION` are PostgreSQL's; SQLite has only its own
  (`serializable`, with `BEGIN IMMEDIATE` and `EXCLUSIVE`).
- **Views** are written as their table when automatically updatable (the standard's,
  PostgreSQL's: [Views](#views)), those of joins and `UNION ALL` too; SQLite writes a view
  only through `INSTEAD OF` triggers.
- **DROP TABLE and DROP VIEW** are `RESTRICT` (the standard's, PostgreSQL's): a view
  reading the object, a function, a procedure or another table's trigger using it, or
  another table's foreign key naming the table, makes them fail unless `CASCADE` drops
  those too. SQLite drops the object alone, leaving views and triggers to fail, and
  deletes a parent's rows first ([Views](#views), [Foreign keys](#foreign-keys)).
- **ALTER TABLE ... RENAME TO** rewrites `x IN t` too, where SQLite leaves it and fails
  (`error in view v after rename: no such table: main.t`).
- **`sqlite_version()`** gives flatql's version (`flatql._VERSION`), not the SQLite
  release whose dialect it speaks, and `sqlite_source_id()` `'flatql '` and it;
  `sqlite_compileoption_used()` knows the options of SQLite's build that flatql behaves
  as ([Connection functions](functions.md#connection-functions)).
- **Databases**: `CREATE DATABASE`, `DROP DATABASE` and `USE` are flatql's (MySQL's
  words); the standard's `CREATE SCHEMA`, `DROP SCHEMA` and `SET SCHEMA` name the same
  databases ([Databases](databases.md#schemas)). An unqualified table name is looked for
  in `temp` and the current database, not in every attached one as SQLite does
  ([Databases](databases.md#a-directory)).

## Privileges and roles

flatql has none, as SQLite, and does not mean to. A database is files: who may read or write
them reads or writes the data, with flatql or without it, and there is no login that would say who
runs a statement. A `GRANT` that is taken would only seem to protect something. So `GRANT`,
`REVOKE`, `CREATE ROLE`, `DROP ROLE`, `SET ROLE` and `SET SESSION AUTHORIZATION` are errors:

```
GRANT is not supported: the permissions of a database are those of its files
```

- Protect a database with the permissions of the operating system on its files and directory.
- A handle has one user, `flatql`, with every privilege: `CURRENT_USER`, and the privilege views
  of [`information_schema`](metadata.md#information_schema), say so.
- The standard has privileges (E081, and `GRANT` and `REVOKE` in F031) among its mandatory features:
  flatql does not conform to the whole of its Core, and features.tsv has them as `host`, left to
  what flatql runs on.

## Not yet

Virtual tables (`CREATE VIRTUAL TABLE`: SQL/MED's [foreign data](#foreign-data-sqlmed) is
flatql's way) and `EXPLAIN` without `QUERY PLAN` (SQLite's program: flatql has none) are
recognized and refused with `UNSUPPORTED` (`virtual tables is not supported`).
`WITHIN GROUP` is taken by the [percentile aggregates](functions.md#aggregates), `LISTAGG`,
`rank`, `dense_rank`, `percent_rank` and `cume_dist` only (`sum() is not an ordered-set
aggregate`).