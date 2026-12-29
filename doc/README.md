# flatql user guide

How to use flatql, one chapter per file. A chapter is written in the same commit as the
feature it describes, so each one below is linked once it exists; until then it is listed
with the phase that brings it (see [ARCHITECTURE.md](../ARCHITECTURE.md#status)).

| Chapter | What it covers | Phase |
|---|---|---|
| [Getting started](getting-started.md) | installing, a first database from Lua and from the command line | 1 |
| [Databases](databases.md) | directories, single files, Excel workbooks and `:memory:`; databases in subdirectories, `USE`, `temp`; `ATTACH`, `CREATE DATABASE`; flatql_fdw beside `ATTACH` | 1, 2, 0.10.0, 0.15.0 |
| [Tables and files](tables-and-files.md) | JSON (JSONC), CSV and YAML tables, the sheets of Excel workbooks; how files are read and written back; `USING` and `WITH` | 1, 0.15.0 |
| [Schema and types](schema-and-types.md) | declared and inferred types, STRICT rules, booleans, numbers; adopting existing files; a table's schema in its file (`$schema`); domains and dates in the files | 1, 0.12.0, 0.14.0, 0.15.0 |
| [SQL](sql.md) | the statements and expressions supported, `EXPLAIN QUERY PLAN`, SQL/MED's foreign-data wrappers, servers, user mappings, foreign tables, `IMPORT FOREIGN SCHEMA`, file_fdw and flatql_fdw, `pragma_*` functions, `LATERAL` and `WITH ORDINALITY`, `SIMILAR TO`, `MERGE`, `TRUNCATE`, `COMMENT ON`, `ALTER COLUMN ... TYPE`, sequences, identity columns and `SERIAL`, domains, materialized views, dates and times, and where flatql differs from SQLite (PRAGMAs, no rowid) | 1, 2, 3, 0.9.0, 0.10.0, 0.11.0, 0.12.0 |
| [Functions](functions.md) | the built-in scalar, math and aggregate functions; `obj_description`, `col_description`; `nextval` and the sequence functions; PostgreSQL's date/time functions (`EXTRACT`, `date_trunc`, `age`, `AT TIME ZONE`, ...) | 1, 0.8.0, 0.9.0, 0.12.0 |
| [Transactions and concurrency](transactions-and-concurrency.md) | commits (across databases and flatql_fdw servers), isolation levels, `busy_timeout`, read-only handles, sequences outside transactions, errors | 1, 2, 0.10.0, 0.12.0 |
| [Lua API](lua-api.md) | `flatql.open` and its options, `exec`, `rows`, `transaction`, values (dates and times too), errors | 1, 0.12.0, 0.14.0 |
| [Command line](command-line.md) | arguments, dot commands (`.eqp`, `.changes`), output modes | 1, 0.9.0, 0.15.0 |
| [Metadata](metadata.md) | the `flatql` database in `.flatql/`: its system tables (`tables`, `columns`, `indexes`, ...), hand edits and SQL writes, the computed `database_list` and `table_list`, the standard's `INFORMATION_SCHEMA`, SQLite's PRAGMAs, `comments`, `sequences` and `sequence_list`, `domains`, `matview` tables | 1, 0.10.0, 0.11.0, 0.12.0 |
| [Extensions](extensions.md) | using extensions (`LOAD`, `CREATE EXTENSION`), writing them: functions, aggregates, table-valued functions, collations, output modes, file formats, data types, index types, foreign-data wrappers (handlers and validators); checking a package; versions, upgrades and backups | 2b, 3, 0.10.0 |
| [Performance and limits](performance-and-limits.md) | what a commit costs, sizes flatql is meant for, benchmarks, large files, the memory of queries and temporary files (`work_mem`), what a foreign table costs, what `nextval` costs | 1, 0.10.0, 0.12.0, 0.14.0, 0.15.0 |
