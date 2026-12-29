# flatql examples

SQL that runs, one topic per directory. Each `.sql` file is a series of statements; after a
statement that returns rows, the expected result follows as comments, a header line then
one line per row, columns separated by ` | `:

```sql
SELECT id, title FROM notes WHERE NOT done ORDER BY id;
-- id | title
-- 1  | write the parser
```

A topic that needs data has its database next to its SQL, in `db/`. The statements of a
file run in order on one database: a `SELECT` after an `INSERT` sees the new row.

Examples that change data never change the files in this directory (nor what git sees):

- the tests run every example on a temporary copy of its `db/`, compare the results with
  the comments, and fail if any file under `example/` changed while they ran;
- to run a topic yourself, `make example TOPIC=basics` copies its `db/` to
  `deps/example/basics/` (git-ignored, fresh each time) and runs its files there;
- to only look, open the database read-only: `flatql -readonly example/basics/db` (a write
  then fails with `READONLY` and no file is created).

So an example is always what flatql does, and running it leaves the repository as it was.
Examples come in the same commit as the feature they show; until then a topic is listed
with the phase that brings it.

| Topic | What it shows | Phase |
|---|---|---|
| [basics](basics/) | creating a table, inserting, querying, updating, deleting, `RETURNING`, UPSERT, a constraint's `ON CONFLICT` | 1, 3a, 3b |
| [types](types/) | declared and inferred types, booleans, numbers and their limits; dates and times (`dates.sql`) | 1, 0.12.0 |
| [files](files/) | JSON (with comments), CSV and YAML tables; edits that keep the files' layout; `VACUUM` | 1, 3b |
| [schema](schema/) | a YAML file that describes its own table with `$schema`, new tables that do, `WITH (schema = 'none')` | 0.14.0 |
| [excel](excel/) | an Excel workbook as a database: its sheets queried, joined with each other and with a JSON file, altered; a new workbook | 0.15.0 |
| [databases](databases/) | a directory of databases, `USE`, qualified names | 1 |
| [functions](functions/) | the built-in functions and aggregates; the math functions (`math.sql`); `changes()` and `last_insert_rowid()` and `sqlite_version()` (`changes.sql`); `median` and percentiles (`statistics.sql`); `soundex`, `jsonb_*` | 1, 0.8.0, 0.9.0 |
| [metadata](metadata/) | the `flatql` database: `.flatql/` system tables, `database_list`, `table_list`, `CREATE INDEX`; SQLite's PRAGMAs and `pragma_*` functions, `integrity_check`, `user_version` (`pragmas.sql`) | 1, 3b, 0.11.0 |
| [indexes](indexes/) | `CREATE INDEX` (ordered, hash, UNIQUE, partial, expression) and the queries that use them, `INDEXED BY`; `EXPLAIN QUERY PLAN` (`plan.sql`) | 3b, 0.9.0 |
| [alter](alter/) | `ALTER TABLE`: renaming a table or a column (the views, CHECKs and indexes follow), adding and dropping columns, its constraints; a column's `DEFAULT` and `TYPE ... USING` | 3b, 0.12.0 |
| concurrency | isolation, `BUSY_SNAPSHOT`, read-only handles | 1 |
| [transactions](transactions/) | `BEGIN` / `COMMIT` / `ROLLBACK`, savepoints, isolation levels, `PRAGMA` | 2 |
| [attach](attach/) | `CREATE DATABASE`, `ATTACH` / `DETACH`, one transaction over several databases | 2 |
| [joins](joins/) | joins across JSON, CSV and YAML tables (`INNER`, `LEFT`, `FULL`, `USING`, `NATURAL`), subqueries, `UNION`, `VALUES`, views (an updatable one, 0.13.0), `CHECK`, `UPDATE ... FROM`, `DELETE ... LIMIT` | 2, 3a |
| [extensions](extensions/) | `CREATE EXTENSION`, a file format, a function, an aggregate, a table-valued function, a collation, a data type, an index type and a foreign-data wrapper (used in [foreign](foreign/)) from an extension (`textkit/`, a package to copy) | 2b, 3c, 0.6.0 |
| [cte](cte/) | `WITH` and `WITH RECURSIVE`: a hierarchy, a path up it, a graph with cycles, a series of dates | 3a |
| [triggers](triggers/) | `CREATE TRIGGER`: a history kept by an `AFTER UPDATE`, a rule enforced with `RAISE`, rows left by `RAISE(IGNORE)`, a view written through `INSTEAD OF`; the standard's form | 0.6.0 |
| [foreign-keys](foreign-keys/) | `REFERENCES`: a key refused, `ON DELETE CASCADE` / `SET NULL`, `ON UPDATE CASCADE`, a deferred key checked at `COMMIT`, `PRAGMA foreign_key_list` / `foreign_key_check` | 0.6.0 |
| [table-functions](table-functions/) | `json_each` over a JSON column, tags counted, `json_tree` with paths, `generate_series` for dates, a series ended by `WHERE` | 0.6.0 |
| [standard](standard/) | the standard's syntax SQLite lacks: `OFFSET` / `FETCH FIRST ... ONLY \| WITH TIES`, `AS alias (columns)`, `ANY` / `ALL`, `INTERSECT ALL` / `EXCEPT ALL`, `ROLLUP` / `CUBE` / `GROUPING SETS`; `LATERAL` and `WITH ORDINALITY` (`lateral.sql`); `SUBSTRING ... FROM`, `TRIM ... FROM`, `POSITION ... IN`, `OVERLAY`, `SIMILAR TO`, `SUBSTRING ... SIMILAR`, `LIKE_REGEX` and the `*_REGEX` functions (`strings.sql`); character sets and transliterations (`character_sets.sql`); binary strings (`binary.sql`); the catalog `flatql` and `SET SCHEMA` (`catalog.sql`); `MERGE` (`merge.sql`); `TRUNCATE` (`truncate.sql`); `COMMENT ON` (`comment.sql`); sequences, identity columns, `SERIAL` (`sequence.sql`); domains (`domain.sql`); distinct types and casts of them (`distinct.sql`); structured types (`structured.sql`); constraints `NOT ENFORCED`, subqueries in `CHECK`, assertions, `UNIQUE (VALUE)`, `MATCH PARTIAL` (`constraints.sql`), periods of tables (`periods.sql`), system-versioned tables (`versions.sql`), partitioned outer joins (`partitioned.sql`), `FINAL TABLE (a change)` (`data_change.sql`); updatable views of joins and unions (`updatable_views.sql`); nested window functions (`nested_window.sql`); row patterns, `MATCH_RECOGNIZE` (`row_pattern.sql`); SQL/JSON, `JSON_TABLE`, the simplified accessor (`json.sql`); XML (`xml.sql`); materialized views (`matview.sql`); functions, procedures and named arguments (`routines.sql`); polymorphic table functions (`polymorphic.sql`); cursors, `OPEN` and `FETCH ... INTO` (`cursor.sql`); dynamic SQL (`dynamic.sql`) | 0.7.0, 0.11.0, 0.12.0, 0.13.0 |
| [foreign](foreign/) | SQL/MED: a foreign-data wrapper with a validator, servers and their options (`ALTER ... OPTIONS`), user mappings, `DROP ... CASCADE`; foreign tables through textkit's wrapper: read, written, joined, `EXPLAIN QUERY PLAN` (`tables.sql`); file_fdw over a CSV log (`files.sql`); flatql_fdw over another database, `IMPORT FOREIGN SCHEMA`, one transaction over both (`flatql_fdw.sql`) | 0.10.0 |
| [window](window/) | window functions: rankings, a running total, a moving average, `lag`, a share of a partition, `RANGE` by value; `FILTER` | 3a |
| [arrays](arrays/) | an array column, its elements read and changed, `UNNEST` and `ARRAY_AGG`, `ARRAY(SELECT ...)`, arrays compared | 0.13.0 |
| [rows](rows/) | a column of a row type, its fields read and changed (`address.city`, `SET address.zip = ...`), rows compared, cast, from a subquery | 0.13.0 |
