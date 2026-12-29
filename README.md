# flatql

A pure-Lua, SQLite-like embedded SQL engine whose tables are plain JSON, CSV and YAML
files.

flatql is a library (`require("flatql")`) and a `sqlite3`-like command line (`flatql`).
It runs on Lua 5.1 to 5.4 and LuaJIT with no C dependency, and edits its files in place
without losing their layout or comments, so a database stays readable, hand-editable and
friendly to `git diff`. It is not LuaSQL (C bindings to database servers) nor flatdb (a
key-value store): it speaks SQL (SQLite's dialect, and some of the standard's syntax that
SQLite lacks) over text files.

> **Status: 0.15.0**. SQL runs on directories, single files and `:memory:`, with joins (in
> parentheses too), subqueries (row values too), views, common table expressions
> (recursive too), window functions, `RETURNING`, `UPSERT` and SQLite's conflict
> resolution, triggers, foreign keys, generated columns, table-valued functions
> (`json_each`, `generate_series`), the standard's `FETCH FIRST`, `ANY` / `ALL`,
> `INTERSECT ALL` and grouping sets, SQLite's math functions, `median` and percentiles,
> indexes, `WITHOUT ROWID`, `EXPLAIN QUERY PLAN`, `ALTER TABLE`, `VACUUM`, explicit
> transactions, isolation levels, several databases and a bounded cache (`cache_size`),
> SQL/MED's foreign tables (file_fdw, flatql_fdw, extensions' wrappers), SQLite's PRAGMAs
> and `pragma_*` functions, the standard's `LATERAL`, `WITH ORDINALITY`, `SIMILAR TO`
> and `MERGE`, PostgreSQL's `TRUNCATE`, `COMMENT ON`, sequences and identity columns,
> domains, materialized views and date/time types, and most of the SQL standard
> (ISO/IEC 9075:2023: 645 of its 755 features, among them routines, structured types, arrays,
> temporal tables, row pattern matching, SQL/JSON, SQL/XML and character sets; `SELECT * FROM
> information_schema.sql_features` lists each), from Lua and from the command line;
> SQLite's sqllogictest suite and the imported tests of SQLite's own pass wherever flatql
> has the feature. Extensions add functions, aggregates, table-valued functions, collations,
> output modes, file formats, data types, index types and foreign-data wrappers, with
> versions, upgrades and backups ([doc/extensions.md](doc/extensions.md)). 0.15.0 is
> tagged (`v0.15.0`, `rockspecs/`) but not on LuaRocks yet.
> The features below come in three phases; see [ARCHITECTURE.md](ARCHITECTURE.md#status).
> The user guide is [doc/](doc/README.md), one chapter per file, and runnable SQL
> examples are in [example/](example/README.md), both written as the features land.

## Features

| Feature | Phase |
|---|---|
| Databases as a directory (each table a file, each subdirectory a database), a single file, or `:memory:` | 1 |
| JSON (with comments: JSONC), CSV (RFC 4180) and a YAML subset; lossless write-back of what SQL did not change | 1 |
| Excel workbooks (`.xlsx`) as databases, a sheet a table, read, written, made, altered and copied (`VACUUM INTO 'x.xlsx'`, `.save x.xlsx`); [types and constraints in the notes](doc/schema-and-types.md#in-the-notes-of-an-excel-sheet) of the cells that name the columns, as SQL | 0.15.0 |
| `CREATE` / `DROP TABLE`, `INSERT` / `SELECT` / `UPDATE` / `DELETE`, `WHERE`, `ORDER BY`, `LIMIT`, `DISTINCT`, aggregates, `GROUP BY` / `HAVING` | 1 |
| Types declared by `CREATE TABLE` and enforced as SQLite's STRICT tables, or inferred from the data; native `true` / `false` | 1 |
| Atomic, journaled commits; optimistic concurrency between processes (REPEATABLE READ by default); read-only handles | 1 |
| Metadata kept in the database itself: a hidden `.flatql/` directory of JSON tables (`flatql.tables`, `flatql.columns`, ...), queryable, hand-editable, with SQLite's column names | 1 |
| A command line with dot commands and output modes | 1 |
| Joins (inner, outer, `NATURAL`, `USING`; in parentheses, 0.5.1), subqueries, `CASE`, `CAST`, row values, `UNION` / `INTERSECT` / `EXCEPT`, views, `CHECK`; bitwise operators (0.5.1) | 2 |
| JSON operators (`->`, `->>`) and functions, date and time functions | 2 |
| `BEGIN` / `COMMIT` / `ROLLBACK`, savepoints, prepared statements; SQL isolation levels, `SERIALIZABLE` with file locks; `PRAGMA` | 2 |
| `ATTACH`, `CREATE DATABASE`, atomic transactions across databases | 2 |
| Extensions: functions, aggregates, collations, file formats (`CREATE TABLE ... USING txt`), CLI modes; versions and automatic upgrades with backups; data types (`v semver`) and index types (`USING trigram`), 3c | 2b |
| Common table expressions (`WITH`, `WITH RECURSIVE`) | 3a |
| Window functions (`OVER`, `WINDOW`, `ROWS` / `RANGE` / `GROUPS` frames), aggregate `FILTER`; sliding frames by an aggregate's `inverse` (3c) | 3a |
| `RETURNING`, `UPSERT` (`ON CONFLICT`), `INSERT OR ...`, `REPLACE INTO`, `UPDATE OR ...`; a constraint's own `ON CONFLICT` (3b) | 3a |
| `UPDATE ... FROM`, `UPDATE` / `DELETE ... ORDER BY / LIMIT` | 3a |
| `CREATE INDEX` (ordered or hash, UNIQUE, partial, on expressions) used by `WHERE`, `ORDER BY`, `min` / `max` and joins; `ALTER TABLE` (and writing the system tables with SQL), `VACUUM` | 3b |
| `cache_size`: a bound on the memory tables take, the least recently used let go | 3c |
| Generated columns (`AS (expr) [STORED]`), `CREATE TABLE ... AS SELECT`, `SET (a, b) = (...)` | 0.6.0 |
| Triggers (`BEFORE` / `AFTER`, `INSTEAD OF` on views, `WHEN`, `RAISE`) | 0.6.0 |
| The standard's triggers (`REFERENCING`, `FOR EACH STATEMENT` and transition tables, a single statement or `BEGIN ATOMIC`, fired in the order made) | 0.13.0 |
| The standard's SQL/JSON constructors (`JSON_OBJECT(k VALUE v)`, `JSON_ARRAY`, `JSON_OBJECTAGG`, `JSON_ARRAYAGG`, ...) and `IS JSON` | 0.13.0 |
| The standard's `JSON_VALUE`, `JSON_QUERY`, `JSON_EXISTS` and its path language (`$.a[*] ? (@.b > 1)`) | 0.13.0 |
| Regular expressions: `LIKE_REGEX` with Unicode classes, `like_regex` in a JSON path, `OCCURRENCES_REGEX`, `POSITION_REGEX`, `SUBSTRING_REGEX`, `TRANSLATE_REGEX` | 0.13.0 |
| `SUBSTRING(s SIMILAR pattern ESCAPE c)` | 0.13.0 |
| The simplified accessor of JSON columns: `t.doc.lines[0].qty.integer()` | 0.13.0 |
| `JSON_TABLE`, with `NESTED PATH` and `PLAN` | 0.13.0 |
| `XMLTABLE('/a/b' PASSING BY REF x COLUMNS n INTEGER PATH '@n', ...)` | 0.13.0 |
| Tables and queries as XML and XML Schema: `table_to_xml`, `query_to_xmlschema`, `cursor_to_xml`, `database_to_xml`, ... | 0.13.0 |
| Datetime templates: `CAST('02.01.2024' AS DATE FORMAT 'DD.MM.YYYY')`, and back to text | 0.13.0 |
| Foreign keys (`ON DELETE` / `ON UPDATE` actions, deferred; checked by default) | 0.6.0 |
| Table-valued functions (`json_each`, `json_tree`, `generate_series`, extensions') | 0.6.0 |
| The standard's syntax SQLite lacks, with PostgreSQL's meaning: `OFFSET ... ROWS`, `FETCH FIRST ... ONLY \| WITH TIES`, `AS alias (columns)`, `x op ANY \| ALL (SELECT ...)`, `INTERSECT ALL`, `EXCEPT ALL`, `GROUP BY ROLLUP \| CUBE \| GROUPING SETS`, `grouping()` | 0.7.0 |
| Math functions (`ceil`, `floor`, `ln`, `log`, `pow`, `sqrt`, `sin`, `atan2`, `pi`, ...); `changes()`, `total_changes()`, `last_insert_rowid()`, `sqlite_version()`; `median`, `percentile`, `percentile_cont` / `percentile_disc` (also `WITHIN GROUP`) | 0.8.0 |
| `EXPLAIN QUERY PLAN` (and `.eqp`); `soundex`, `jsonb_*`, `sqlite_source_id()`, `sqlite_compileoption_used()`; the command line's `.changes`; `WITHOUT ROWID`; a subquery of several columns as a row value; an aggregate of an outer query's columns; of indexes that fit alike, the one with the fewest rows; `ANALYZE` | 0.9.0 |
| SQL/MED as PostgreSQL has it: `CREATE` / `ALTER` / `DROP FOREIGN DATA WRAPPER`, `SERVER`, `USER MAPPING` with validated `OPTIONS` (built-in `file_fdw_validator`, `flatql_fdw_validator`; extensions' wrappers); `CREATE` / `ALTER` / `DROP FOREIGN TABLE` read and written through a wrapper's handler, `WHERE` passed down, the wrapper in the transaction; file_fdw (a file in any format as a table); flatql_fdw (another flatql database's tables, its constraints and triggers acting there, committed atomically with this one); `IMPORT FOREIGN SCHEMA` | 0.10.0 |
| SQLite's PRAGMAs that list and check a schema: `index_list`, `index_info`, `index_xinfo`, `integrity_check`, `quick_check`, `function_list`, `collation_list`, `pragma_list`, `compile_options`, `user_version`, `application_id`; each that gives rows as a table-valued function, `pragma_table_info('t')`; `LATERAL` subqueries (`LEFT JOIN LATERAL ... ON true`), `WITH ORDINALITY`; `SUBSTRING ... FROM ... FOR`, `TRIM(LEADING ... FROM ...)`, `POSITION ... IN`, `OVERLAY ... PLACING`, `SIMILAR TO`; `MERGE` (`WHEN [NOT] MATCHED [BY SOURCE]`, `RETURNING merge_action()`) | 0.11.0 |
| `TRUNCATE` (`CASCADE`, `RESTART IDENTITY`) | 0.12.0 |
| `COMMENT ON`, `obj_description`, `col_description` | 0.12.0 |
| sequences: `CREATE` / `ALTER` / `DROP SEQUENCE`, `nextval`, `currval`, `setval`, `lastval` (PostgreSQL's: outside transactions) | 0.12.0 |
| domains: `CREATE` / `ALTER` / `DROP DOMAIN`, `NOT NULL` and `CHECK (VALUE ...)` checked on writes and `CAST`, of the elements of `d ARRAY` too | 0.12.0 |
| `DECFLOAT(16)`, `DECFLOAT(34)`: decimal floating point | 0.13.0 |
| arrays: `INTEGER ARRAY[10]` columns (JSON arrays in the file), `ARRAY[1, 2]`, `x[1]`, `SET x[1] = 5`, `ARRAY(SELECT ...)`, `ARRAY_AGG`, `UNNEST ... WITH ORDINALITY` | 0.13.0 |
| periods: `PERIOD FOR p (s, e)`, `PRIMARY KEY (id, p WITHOUT OVERLAPS)`, `FOREIGN KEY (id, PERIOD p)`, `UPDATE` / `DELETE ... FOR PORTION OF p FROM x TO y`; `p CONTAINS d`, `PERIOD (a, b) OVERLAPS p`, `EQUALS`, `PRECEDES`, `SUCCEEDS`, `IMMEDIATELY ...` | 0.13.0 |
| system-versioned tables: `PERIOD FOR SYSTEM_TIME (s, e)`, `GENERATED ALWAYS AS ROW START \| ROW END`, `WITH SYSTEM VERSIONING`: an `UPDATE` and a `DELETE` keep the old rows, in the table's file; `FROM t FOR SYSTEM_TIME AS OF x`, `FROM x TO y`, `BETWEEN x AND y`; `ALTER TABLE ... ADD \| DROP SYSTEM VERSIONING` | 0.13.0 |
| multisets: `MULTISET[1, 1, 2]`, `MEMBER OF`, `SUBMULTISET OF`, `IS A SET`, `MULTISET UNION`, `MULTISET(SELECT ...)`, `TABLE(SELECT ...)`, `COLLECT`, `FUSION`, columns, parameters of routines | 0.13.0 |
| rows: `ROW(x INTEGER, y TEXT)` columns (JSON objects in the file), `ROW(1, 'a')`, `t.a.x`, `(a).x`, `t.a.* AS (p, q)`, `SET a.x = 5` | 0.13.0 |
| XML: the types `XML`, `XML(DOCUMENT)`, `XML(SEQUENCE)`, `XMLPARSE(DOCUMENT x)`, `XMLSERIALIZE(x AS TEXT INDENT)`, `x IS DOCUMENT`, `SET XML OPTION`; `XMLELEMENT(NAME a, XMLATTRIBUTES(id), x)`, `XMLFOREST`, `XMLAGG`, `XMLCONCAT`; `XMLEXISTS('/a[b > 1]' PASSING BY REF x)`, `XMLCAST(x AS INTEGER)`, `XMLQUERY('for $i in //i return <b>{$i}</b>' PASSING BY REF x RETURNING CONTENT NULL ON EMPTY)`, with a subset of XQuery; XML Schemas: `CREATE XMLSCHEMA orders AS '<xs:schema ...>'`, `XMLVALIDATE(DOCUMENT x ACCORDING TO XMLSCHEMA ID orders)`, `x IS VALID DOCUMENT`, the type `XML(DOCUMENT(XMLSCHEMA ID orders))`; `WITH XMLNAMESPACES('uri' AS p), XMLBINARY HEX SELECT ...` | 0.13.0 |
| your own collations: `CREATE COLLATION label FROM nocase PAD SPACE`, `DROP COLLATION`; `SET COLLATION`, `COLLATION FOR (x)` | 0.13.0 |
| distinct types: `CREATE TYPE usd AS decimal(10, 2)`, `DROP TYPE` | 0.13.0 |
| structured types: `CREATE TYPE addr AS (street text, zip integer) NOT FINAL`, `NEW addr().zip(5)`, `a.zip()`, `SET a.zip = 6`; columns (JSON objects in the file), arrays; subtypes: `CREATE TYPE student UNDER person`, `TREAT(x AS student)`, `x IS OF (student)`, `x.SPECIFICTYPE`; methods: `CREATE METHOD age (d date) FOR person RETURN ...`, `p.age(d)`, `person::make(1)`, `NEW person(1)`, `OVERRIDING`; `CREATE ORDERING FOR person ORDER FULL BY MAP WITH FUNCTION f`; `ALTER TYPE person ADD ATTRIBUTE city text`, `RENAME TO human`; `CREATE TABLE people OF person`, `ONLY (people)`, subtables: `CREATE TABLE students OF student UNDER people`; references: `CREATE TABLE people OF person (REF IS oid SYSTEM GENERATED)`, `owner REF(person) SCOPE people`, `owner->name`, `DEREF(owner)`; views: `CREATE VIEW v OF person (REF IS oid) AS SELECT ...`; `CREATE TRANSFORM FOR person g (FROM SQL WITH FUNCTION f)`, `SET DEFAULT TRANSFORM GROUP 'g'` | 0.13.0 |
| your own casts of them: `CREATE CAST (usd AS integer) WITH FUNCTION f (usd)`, `DROP CAST` | 0.13.0 |
| dynamic SQL: `PREPARE p FROM '...'`, `EXECUTE p USING 1`, `EXECUTE IMMEDIATE`; `DECLARE c CURSOR FOR p`, `OPEN c USING 1`; `DESCRIBE`, descriptor areas; in procedures `EXECUTE p INTO x`; PostgreSQL's `PREPARE p AS` | 0.13.0 |
| updatable views of joins and of `UNION ALL` | 0.13.0 |
| row patterns: `FROM t MATCH_RECOGNIZE (PARTITION BY ... ORDER BY ... MEASURES ... PATTERN (a b+ c+) DEFINE ...)`, a row for each match or `ALL ROWS PER MATCH`; `PATTERN` in a window, `m OVER w` | 0.13.0 |
| [polymorphic table functions](doc/sql.md#polymorphic-table-functions): `FROM TABLE (f(TABLE (t) AS a PARTITION BY x ORDER BY y, DESCRIPTOR (c, d) COPARTITION (a, b)))`, made in Lua or in SQL: `CREATE FUNCTION f (t TABLE PASS THROUGH) RETURNS TABLE DESCRIBE WITH PROCEDURE p FULFILL WITH PROCEDURE q` | 0.13.0 |
| [character sets](doc/sql.md#character-sets): `VARCHAR(5) CHARACTER SET latin1`, `_latin1'é'`, and what is not in it an error; `CREATE CHARACTER SET`, `CREATE TRANSLATION` | 0.13.0 |
| JSON and YAML tables [describe themselves](doc/schema-and-types.md#a-tables-schema-in-its-file): a `$schema` with the columns' types, keys, defaults and comments, kept in step by `ALTER TABLE` and `COMMENT ON`; the file alone is enough to open it; `WITH (schema = 'none')` for an array | 0.14.0 |
| large files [read as a stream](doc/performance-and-limits.md#large-files-stream_size): a query of a table of 8 MB or more keeps what it needs of it, not the table (`stream_size`); three tables of a million rows joined in about 55 MB, not over 1 GB. The rows of a subquery, and those an `ORDER BY` with a `LIMIT` leaves out, [are not kept](doc/performance-and-limits.md#the-memory-of-queries); a large sort, group, window, join or result goes to [temporary files](doc/performance-and-limits.md#temporary-files-work_mem) (`work_mem`). Files are read two to thirteen times as fast as in 0.13.0 (LuaJIT) | 0.14.0 |
| nested window functions: `sum(x - VALUE_OF(x AT CURRENT_ROW)) OVER w` | 0.13.0 |
| Assertions (`CREATE ASSERTION`), subqueries in `CHECK`, constraints `NOT ENFORCED` | 0.13.0 |
| materialized views: `CREATE MATERIALIZED VIEW ... [WITH [NO] DATA]`, `REFRESH` (in the transaction), indexes on them; their rows a data file of the database | 0.12.0 |
| dates and times: `DATE`, `TIME`, `TIMETZ`, `TIMESTAMP`, `TIMESTAMPTZ`, `INTERVAL` as PostgreSQL's types (exact, no time zone database), `SET TIME ZONE` with an offset, literals, `CAST`, operators, `EXTRACT`, `date_trunc`, `age`, `make_*`, `justify_*`, `AT TIME ZONE` (offsets); files hold their ISO text | 0.12.0 |
| identity columns (`GENERATED ALWAYS` / `BY DEFAULT AS IDENTITY`, `OVERRIDING`, `ALTER COLUMN ... IDENTITY`), `SERIAL`, `TRUNCATE ... RESTART IDENTITY` of them | 0.12.0 |
| `ALTER COLUMN SET / DROP DEFAULT`, `ALTER COLUMN TYPE ... USING` | 0.12.0 |

## Requirements

- Lua 5.1, 5.2, 5.3, 5.4 or LuaJIT 2.1. Nothing else: no C module, no external program.
- On LuaJIT (and so in Neovim) flatql uses LuaJIT's built-in FFI for the file system;
  on PUC Lua it uses LuaFileSystem when installed, and plain `io` / `os` otherwise (then
  without directory listing, `mkdir` or file locks).

## Installation (planned)

```sh
luarocks install flatql          # the library and the flatql command
```

As a Neovim plugin's dependency, the library only needs `lua/flatql/` on the
runtimepath, e.g. with lazy.nvim:

```lua
{ "you/your-plugin.nvim", dependencies = { "lindezhong/flatql" } }
```

## Quick start

From the repository (`package.path = "lua/?.lua;lua/?/init.lua;" .. package.path`):

```lua
local flatql = require("flatql")
local db = assert(flatql.open("notes"))   -- a directory; notes/todo.json is table todo
assert(db:exec("CREATE TABLE IF NOT EXISTS todo (id INTEGER PRIMARY KEY, title TEXT, done BOOL)"))
assert(db:exec("INSERT INTO todo (title, done) VALUES (?, ?)", { "write the parser", false }))
for row in db:rows("SELECT id, title FROM todo WHERE NOT done ORDER BY id") do
  print(row.id, row.title)
end
db:close()
```

The command line, `bin/flatql` ([doc/command-line.md](doc/command-line.md)):

```sh
bin/flatql notes "SELECT count(*) FROM todo WHERE done"
bin/flatql -table people.csv "SELECT name FROM people WHERE age > 30"
bin/flatql notes                            # a REPL, as sqlite3: .tables, .schema, .mode, ...
```

## Limitations

- Each commit rewrites the whole file of every changed table: flatql is meant for data
  people read and edit (thousands to about a hundred thousand rows per table), not for
  large or write-heavy data, where SQLite is the better tool. On LuaJIT a table of 10k
  rows opens in 50-200 ms, keeps about 5 MB, and a one-row UPDATE commits in 20-45 ms;
  at 100k rows, 1-3 s, 30 MB and 0.3-0.5 s
  ([doc/performance-and-limits.md](doc/performance-and-limits.md)).
- Integers are exact up to ±(2⁵³−1) on every Lua version (Lua 5.1 and LuaJIT have only
  doubles); beyond that arithmetic gives exact decimals, which a `DECIMAL` column holds and an
  `INTEGER` one refuses.
- No users, roles or `GRANT`: a database is protected by its files' permissions
  ([doc/sql.md](doc/sql.md#privileges-and-roles)).
- Text is UTF-8; other encodings (e.g. GBK CSV files) must be converted first.
- Without LuaJIT or LuaFileSystem, a commit survives a process crash but not a power
  loss (no fsync).

## Development

How the code is put together is in [ARCHITECTURE.md](ARCHITECTURE.md), with its
conventions; a change updates, in the same commit, the user guide chapter (`doc/`), the
examples (`example/`), this README and ARCHITECTURE.md where they no longer describe the
code.

Everything the recipes need is built or downloaded into `deps/` by `make deps`, at the
versions and checksums of `scripts/pins.sh`: Lua 5.1, Lua 5.4 and LuaJIT built from
source, LuaRocks and busted for each of them, luacheck, StyLua and lua-language-server.
Nothing is installed on the system; the bootstrap needs a C compiler, `make`, `git`,
`curl`, `tar` and `unzip`, on Linux or macOS. `make golden` also needs `perl` and
`xz` (to build PostgreSQL). `make test-wine` also needs Wine; it builds
a Windows LuaJIT with llvm-mingw (pinned, into `deps/`). `make test-xlsx`, about Excel
files, also needs the .NET 10 SDK, LibreOffice and openpyxl.

```sh
make deps                             # build and download into deps/ (once; offline after)
make test                             # lint, then the specs on Lua 5.1, LuaJIT and Lua 5.4
make test LUA=jit FILE=spec/smoke_spec.lua   # one interpreter, one file (no lint)
make lint                             # stylua --check, luacheck, lua-language-server
make fmt                              # format with StyLua
UPDATE_GOLDEN=1 make test             # rewrite the golden files of spec/golden/
make bench                            # benchmarks on LuaJIT and Lua 5.4, against the baseline
make bench LUA=5.4 TAGS=noop          # one interpreter, the cases tagged #noop
make bench-baseline                   # keep the last benchmark results as the baseline
make golden                           # SQLite's results: spec/golden/sqlite/, spec/sql/*.test;
                                      # PostgreSQL's: spec/standard/*.test
make golden STANDARD=1                # PostgreSQL's results only
make example TOPIC=basics              # run an example topic, statement by statement
make slt                              # sqllogictest on flatql: passed / failed / skipped (~9 min)
make slt SLT=deps/slt/test/select1.test   # some of its files
make test-wine                        # the fs specs on a Windows LuaJIT under Wine (needs wine)
make test-xlsx                        # workbooks checked by the Open XML SDK, LibreOffice, openpyxl
make clean-deps                       # remove deps/
```

`FLATQL_FS=ffi|lfs|stdlib` forces the file system backend of a test run.

## License

[MIT](LICENSE)
