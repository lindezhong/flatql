# Architecture

How flatql is put together: where a statement goes, how tables become files and files
tables, how a commit reaches the disk, and which module owns what. What flatql does is in
[README.md](README.md), how to use it in the user guide, [doc/](doc/README.md); this file
is for people changing the code. Diagrams name modules under `lua/flatql/`.

flatql is built in phases. Phase 0 is the tooling: interpreters, lint, tests,
benchmarks. Every module below is marked with the phase that brings it:
**P1** (the first usable version), **P2**, **P3**. Nothing marked is implemented yet
unless the [Status](#status) table says so.

## Status

| Part | Phase | State |
|---|---|---|
| Tooling: `deps/`, lint, fmt, tests, benchmarks | P0 | done |
| Values (`types`, `error`, `utf8util`), checked against SQLite's results | P1 | done |
| fs backends: ffi_posix, ffi_windows (tested under Wine), lfs, stdlib; three-level locks | P1 | done |
| Codecs with CST: JSON / JSONC (JSONTestSuite), CSV (RFC 4180), a YAML subset; formats | P1 | done |
| Storage (rows ⇄ CST, inference), the catalog in `.flatql/`, directories and files as databases | P1 | done |
| SQL: lexer and parser (phase 1 grammar; later syntax refused as UNSUPPORTED) | P1 | done |
| Built-in functions, aggregates, collations, LIKE / GLOB, checked against SQLite | P1 | done |
| SQL on `:memory:`: planner, executor, catalog, PRIMARY KEY / UNIQUE hash indexes, stable sort, the Lua API; checked against SQLite | P1 | done |
| Read-only handles | P1 | done |
| Commit journal and recovery, Windows three-phase apply, optimistic concurrency, commit lock (fault injection, Wine) | P1 | done |
| Metadata: computed `database_list` / `table_list`; CREATE text from the catalog | P1 | done |
| CLI: sqlite3's options, REPL (`sqlite3_complete`), dot commands, six output modes | P1 | done |
| Reads without a CST (`storage.load_fast`, the CST made at the first write); benchmarks; rockspecs; 0.0.1 tagged | P1 | done |
| Expressions: `CASE`, `CAST`, row values, an aggregate's `ORDER BY`; `printf`, `quote`, `iif`, `concat`, ...; dates and times | P2 | done |
| JSON: `->`, `->>`, the `json_*` functions and aggregates | P2 | done |
| Joins: INNER, LEFT, RIGHT, FULL, CROSS, NATURAL, USING; hash joins | P2 | done |
| Subqueries (correlated, in FROM), compound queries, VALUES | P2 | done |
| Views, CHECK | P2 | done |
| Explicit transactions, savepoints, isolation levels (SERIALIZABLE with locks), `flatql.settings`, PRAGMA, prepared statements | P2 | done |
| `ATTACH`, `CREATE DATABASE`, super-journal | P2 | done |
| Join order by row counts; benchmarks of joins, subqueries, prepared statements, commits across databases; 0.1.0 tagged | P2 | done |
| Extensions: format API v1, the search path, LOAD, CREATE / DROP EXTENSION; functions, aggregates, collations, CLI modes, file formats; `textkit`, `-check-ext` | P2b | done |
| Versions, upgrade paths, automatic upgrades and ALTER EXTENSION UPDATE; backups and restore | P2b | done |
| Benchmarks of extension calls, an extension's format, an upgrade; 0.2.0 tagged | P2b | done |
| CTEs (`WITH`, `WITH RECURSIVE`, a recursion read one row at a time); SQLite's own tests imported into `spec/sql/sqlite/` | P3a | done |
| Window functions (`window.lua`), aggregate FILTER | P3a | done |
| RETURNING | P3a | done |
| UPSERT and conflict resolution (`INSERT OR`, `REPLACE INTO`, `UPDATE OR`) | P3a | done |
| UPDATE ... FROM, UPDATE / DELETE ... ORDER BY / LIMIT | P3a | done |
| Benchmarks of windows, recursive CTEs, UPSERT, RETURNING; 0.3.0 tagged | P3a | done |
| `CREATE INDEX` (`index.lua`: ordered and hash, UNIQUE, partial, on expressions), `DROP INDEX`, `REINDEX` | P3b | done |
| Queries through indexes: `=`, `IN`, `IS`, ranges, ORDER BY, min / max, joins, `INDEXED BY` | P3b | done |
| `ON CONFLICT` on `PRIMARY KEY`, `UNIQUE`, `NOT NULL` constraints | P3b | done |
| `ALTER TABLE ... RENAME TO`, `RENAME COLUMN` (`alter.lua`: views, CHECKs, index expressions rewritten; the data file's keys and name) | P3b | done |
| `ALTER TABLE ... ADD COLUMN`, `DROP COLUMN` (a CSV line's field, a record's key) | P3b | done |
| `ALTER TABLE ... ADD CHECK`, `DROP CONSTRAINT`, `ALTER COLUMN ... SET / DROP NOT NULL`; SQLite's `alter*.test` imported | P3b | done |
| SQL writes to the system tables (`syswrite.lua`: each change done as its DDL) | P3b | done |
| `VACUUM [db | table] [INTO path]` (`vacuum.lua`: files rewritten canonically, comments kept; a format's `vacuum` hook) | P3b | done |
| Benchmarks of indexes, ALTER TABLE, VACUUM; 0.4.0 tagged | P3b | done |
| A window aggregate's `inverse` / `value`: frames that slide (`window.lua`, the built-in aggregates) | P3c | done |
| Data types from extensions: `input` on writes and reads, `compare` / `key` as a collation, `CAST`, `returns` (`xtype.lua`) | P3c | done |
| Index types: the interface (`index_types/`), built-in ordered and hash through it, extensions' (`USING trigram`, operators such as LIKE, lossy, cost) | P3c | done |
| `cache_size` and LRU: estimated weights, the CST then the rows let go (`databases.lua`) | P3c | done |
| Benchmarks of data types, index types and the cache; 0.5.0 tagged | P3c | done |
| Joins in parentheses (`FROM (a JOIN b)`, SQLite's SF_NestedFrom), bitwise operators (`types.bitwise`, 64-bit, exact halves); `UNSUPPORTED` without phases | 0.5.1 | done |
| Generated columns (VIRTUAL out of the file, STORED computed again on reading), `CREATE TABLE ... AS SELECT`, `SET (a, b) = (...)` | 0.6.0 | done |
| Triggers (BEFORE / AFTER, `UPDATE OF`, `WHEN`, `RAISE`, `recursive_triggers`; `trigger.lua`) | 0.6.0 | done |
| `INSTEAD OF` triggers on views (`executor.instead_of`); SQLite's trigger*.test imported | 0.6.0 | done |
| Foreign keys (actions, deferred, `PRAGMA foreign_keys` on by default; `fkey.lua`); SQLite's fkey*.test imported | 0.6.0 | done |
| Table-valued functions (`json_each`, `json_tree`, `generate_series`, extensions' `table_functions/`; `planner.table_functions`, lateral joins in `join.lua`); SQLite's tabfunc01, json107, json108 imported | 0.6.0 | done |
| Benchmarks of triggers, foreign keys, generated columns and table-valued functions; checked against 0.5.1's data; 0.6.0 tagged | 0.6.0 | done |
| A DELETE with foreign keys out of the lists in one pass (`databases.mark_dead`), an ordered index's removed rows kept until many (CASCADE: k + n, not k × n); 0.6.1 tagged | 0.6.1 | done |
| textkit's trigram index: its smallest set first, the same time in every process; 0.6.2 tagged | 0.6.2 | done |
| The standard's `OFFSET m ROWS` / `FETCH FIRST n ROWS ONLY \| WITH TIES` (the parser's `order_limit`; ties kept by `run`'s slice) | 0.7.0 | done |
| `AS alias (columns)` in FROM (`subquery_def`'s names; a table read as `SELECT *` of it, `renamed` for table-valued functions) | 0.7.0 | done |
| `x op ANY \| SOME \| ALL (SELECT ...)` (`quantified`: `= ANY` / `<> ALL` as `in_select`) | 0.7.0 | done |
| `INTERSECT ALL` / `EXCEPT ALL` (`compound`'s `combine`: the right side's keys counted) | 0.7.0 | done |
| `GROUP BY GROUPING SETS / ROLLUP / CUBE / ()`, `grouping()` (the parser's `group_by`: `grouping_sets`; the aggregation run once per set, `grouping_ref`) | 0.7.0 | done |
| `spec/sql/standard.test` (cases from PostgreSQL's regression tests), `example/standard/`; make slt as 0.6.2; 0.7.0 tagged | 0.7.0 | done |
| SQLite's math functions (`mathfn.lua`; the golden SQLite built with them and the percentile ones), `spec/sql/math.test` | 0.8.0 | done |
| `changes()`, `total_changes()`, `last_insert_rowid()` and `db:changes()` ... (the session's counts; `spec/sql/changes.test`) | 0.8.0 | done |
| `sqlite_version()`: flatql's version (`version.lua`, which `_VERSION` reads) | 0.8.0 | done |
| `median`, `percentile`, `percentile_cont`, `percentile_disc` (`aggregates/percentile.lua`'s `acc`, an `inverse` for frames), `f(P) WITHIN GROUP (ORDER BY y)` as `f(y, P)` (the parser's `call`); `spec/sql/percentile.test` | 0.8.0 | done |
| make slt as 0.7.0; the example extension's `median` (now flatql's own) renamed `geomean`; 0.8.0 tagged | 0.8.0 | done |
| A subquery of several columns as a row value (`is_row`, `subquery_items`); a row value in a join's or an indexed table's WHERE | 0.9.0 | done |
| An aggregate of an outer query's columns, that query's (`agg_home`, `outer_aggregate`; `select_core` plans again) | 0.9.0 | done |
| Of indexes that fit alike, the one with the fewest rows for the run's values (`fit_count`, the index types' `count`); `ANALYZE`, `PRAGMA optimize` check their name | 0.9.0 | done |
| `WITHOUT ROWID` (`flatql.tables`' `without_rowid`; no rowid alias, the key NOT NULL as declared); SQLite's table options separated by commas, `unknown table option` | 0.9.0 | done |
| `EXPLAIN QUERY PLAN` (`eqp.lua`: lines noted while planning, the statement not run; `join.plan`'s `describe`); the CLI's tree and `.eqp` | 0.9.0 | done |
| `jsonb_*` (the `json_*` descriptors required), `soundex` (golden build with `SQLITE_SOUNDEX`), `sqlite_source_id`, `sqlite_compileoption_used` / `_get` (`compileoptions.lua`); the CLI's `.changes` | 0.9.0 | done |
| make slt as 0.8.0; 0.9.0 tagged | 0.9.0 | done |
| SQL/MED: `CREATE / ALTER / DROP FOREIGN DATA WRAPPER`, `SERVER`, `USER MAPPING` (`med.lua`; the system tables `foreign_data_wrappers`, `foreign_servers`, `user_mappings`); the realm kind `fdw`, the validators `file_fdw_validator`, `flatql_fdw_validator` | 0.10.0 | done |
| Foreign tables: `CREATE / ALTER / DROP FOREIGN TABLE`, scans with quals, writes, a wrapper's transaction hooks; textkit's `lines_fdw` | 0.10.0 | done |
| `file_fdw`: a file in a flatql format read at each scan (`fdw/file_fdw_handler.lua`, storage's `load_fast`), columns by name, read-only | 0.10.0 | done |
| `flatql_fdw` (another flatql database as a hidden attached unit, committed atomically; writes as nested statements on the remote table, `s.only` / `s.capture`) and `IMPORT FOREIGN SCHEMA` (`med.lua`, the handler's `import`) | 0.10.0 | done |
| make slt as 0.9.0; 0.10.0 tagged | 0.10.0 | done |
| SQLite's remaining PRAGMAs (`index_list`, `index_info` / `xinfo`, `integrity_check` / `quick_check`, `function_list`, `collation_list`, `pragma_list`, `compile_options`; `user_version` / `application_id` as settings) and `pragma_<name>()` table-valued functions (executor.lua's `PRAGMAS`, `pragma_function`); two table functions joined on their columns | 0.11.0 | done |
| `LATERAL (subquery)` (planned with the query as its outer one; `sc.lateral` as a table-valued function's) and `WITH ORDINALITY` (the column after the function's, no narrowing) | 0.11.0 | done |
| The standard's string forms (parser `std_call`: TRIM, POSITION and OVERLAY as calls; SUBSTRING FROM / FOR as `stdfunctions.lua`'s PostgreSQL meaning) and `SIMILAR TO` (`pattern.similar`: a Thompson NFA over code points) | 0.11.0 | done |
| `MERGE` (PostgreSQL 20devel's: `NOT MATCHED BY SOURCE`, `RETURNING`, `merge_action()`): the pairs' places from a join of the target's and the source's rows, each act through INSERT's, UPDATE's or DELETE's row path | 0.11.0 | done |
| make slt as 0.10.0; 0.11.0 tagged | 0.11.0 | done |
| `TRUNCATE` (`executor.truncate_statement`, PostgreSQL's ExecuteTruncate: the tables a foreign key names checked or added by CASCADE through `fkey.referencing`; the rows out at once, no trigger) | 0.12.0 | done |
| `ALTER COLUMN SET / DROP DEFAULT` (missing JSON / YAML keys written first: `storage.write_missing`) and `TYPE ... USING` (`alter.set_type`: refused by views, triggers' `UPDATE OF` / `WHEN`, generated columns; the rows converted by `syswrite.rebuild`, as a write to `flatql.columns.type` is) | 0.12.0 | done |
| `COMMENT ON` (`comment.lua`; `flatql.comments` as PostgreSQL's pg_description, renamed and dropped with its object in `catalog.lua`; `obj_description`, `col_description` by name) | 0.12.0 | done |
| Sequences (`sequence.lua`, PostgreSQL's sequence.c): definitions in `flatql.sequences`, in the transaction; values in `.flatql/sequence_values.json`, each change a one-file `commit.commit` that keeps the transaction's lock (`fs.downgrade`); `ALTER SEQUENCE` options a new entry (`seqvalue`), as PostgreSQL's new relfilenode; `flatql.sequence_list` | 0.12.0 | done |
| Identity columns and SERIAL (PostgreSQL's parse_utilcmd.c, rewriteHandler.c, tablecmds.c): `columns.identity`; the column's sequence (`seqidentity`) made by `executor.serial_columns` / `alter.add_column`, its value from `planner.default_value` given the store; `alter.identity_column`; TRUNCATE ... RESTART IDENTITY through `sequence.restart_owned` | 0.12.0 | done |
| Domains (`domain.lua`, PostgreSQL's typecmds.c, domains.c): `flatql.domains` and `domain_constraints`; `Catalog:domain` resolves a column's declared type (its base type's affinity, collation, DEFAULT); `domain.check` from `executor.store_value` and CAST; an array, a multiset or a row with a domain in it is a type with `element` or `fields`, `composite` and `checked` (`Catalog.collection_of`, `row_of`), and `check` goes into its values; RENAME TO edits the texts that name it (a CAST's `tytok`) | 0.12.0 | done |
| Materialized views (`matview.lua`, PostgreSQL's createas.c, matview.c): a table (`def.matview`) made by `CREATE TABLE ... AS`'s path, `tables.type` `matview` with its text and `populated`; `executor.writable` refuses writes but REFRESH's (`refill_matview`: rows replaced in the journal); the planner refuses one not populated unless only planning (`session.no_scan`, EQP, renaming); its query is one of ALTER's texts as a view's | 0.12.0 | done |
| Dates and times, values and operators (`datetime.lua`, PostgreSQL's date.c, timestamp.c, datetime.c): `DATE`, `TIME`, `TIMETZ` (0.13.0), `TIMESTAMP`, `TIMESTAMPTZ`, `INTERVAL` as types of their own, typed literals, CAST, comparisons, operators, sum / avg of intervals, files as PostgreSQL's JSON text; EXTRACT and date_part, date_trunc, age, make_*, justify_*, AT TIME ZONE / AT LOCAL (fixed offsets; `stdfunctions` extract and timezone), SET TIME ZONE (`types.east`; 0.13.0), `(a - b) DAY TO SECOND` (`interval_difference`) | 0.12.0 | done |
| AUTOINCREMENT's largest id kept across opens (SQLite's sqlite_sequence): an entry of `sequence_values.json` the commit merges under its lock | 0.12.0 | done |
| make slt as 0.11.0; 0.12.0 tagged | 0.12.0 | done |
| `CREATE TABLE ... (LIKE t)` (the standard's T171 / T173, PostgreSQL's transformTableLikeClause): the parser's `s.likes`, expanded by `executor.like_columns` before `serial_columns` | 0.13.0 | done |
| `MATCH FULL` (the standard's F741; PostgreSQL's ri_triggers.c): `constraints.match`; `fkey.parent_probe` makes a key NULL in part a violation. `MATCH PARTIAL`: partial.lua counts the parent rows of each part of a key and finds the child rows only one matches; its trackers of a store's rows are kept by index.lua's writes | 0.13.0 | done |
| Deferrable `PRIMARY KEY` / `UNIQUE` (the standard's F721, PostgreSQL's deferred unique checks): `indexes.deferrable`; such an index is built without a map (`index.build`), the stores written noted in `session.uq_pending` (`writer`) and checked by `executor.check_deferrable` at the statement's end or at COMMIT (`index.check_unique`); `refuse_pending` keeps a table with duplicates from DROP | 0.13.0 | done |
| Transaction modes (the standard's E151, E152, T241): `COMMIT` / `ROLLBACK WORK`, `START TRANSACTION`; `READ ONLY` / `READ WRITE` beside the isolation level (`executor.take_level` sets `session.read_only`); `run` refuses `WRITES` in a read-only transaction but rows of TEMP tables | 0.13.0 | done |
| `CHAR_LENGTH` / `CHARACTER_LENGTH`, `LOCALTIME` / `LOCALTIMESTAMP [(p)]` (bare names resolved names-first in the planner, as TRUE); `TIME(p)` / `TIMESTAMP(p)` round the fractional seconds in `CAST` and in a column (`datetime.round`, `store_value`) | 0.13.0 | done |
| A row value's `IS [NOT] NULL` (the standard's F481; planner `vector_isnull`), a row subquery's too | 0.13.0 | done |
| `DEFAULT` in `VALUES` and as a `SET` value (the standard's F221): parser `value_or_default`; executor `DEFAULT` marker for an INSERT's places, `set_defaults` for SET (planner `column_default`); identity ALWAYS and generated columns take it | 0.13.0 | done |
| A query in parentheses as an operand (the standard's E071, F855, F856, F863): parser `select_core` reads it as `SELECT * FROM (query)`; in an expression, `IN` and `FROM` tried first with backtracking (`try_paren_query`, a failed place not tried again) | 0.13.0 | done |
| `DROP TABLE` / `VIEW` / `MATERIALIZED VIEW` and `DROP COLUMN` with `RESTRICT` (the default, PostgreSQL's) or `CASCADE` (the standard's F031-13/16, F032, F033): executor `with_dependents` plans the views before and after the drop (`alter.views_planning`, `views_failing`) and finds other tables' foreign keys; the bodies of routines and triggers are planned before and after too (`callers.watch`: those whose text has a name of what goes, statement by statement), also by `ALTER TABLE`'s `DROP COLUMN`, `DROP PERIOD`, `DROP SYSTEM VERSIONING` and `DROP FOREIGN TABLE`; `DROP SEQUENCE` finds calls with the sequence's name (`callers.of_sequence`); `CASCADE` drops them with PostgreSQL's notices | 0.13.0 | done |
| `CREATE SCHEMA` (with its elements), `DROP SCHEMA ... RESTRICT | CASCADE`, `SET SCHEMA` (the standard's F311-01, F761; `Dbs:set_schema` takes a name no database has, `dbs.unset`): a schema is a database; executor `run_create_schema` runs the elements through `dispatch`, `Dbs:database_objects` gives `DROP SCHEMA`'s dependents | 0.13.0 | done |
| Automatically updatable views (the standard's E153, PostgreSQL's rewriteHandler.c rules): viewwrite.lua rewrites `INSERT` / `UPDATE` / `DELETE` of a view without an `INSTEAD OF` trigger for the event into the statement on its table, references found with the planner's resolution hooks | 0.13.0 | done |
| `WITH [CASCADED \| LOCAL] CHECK OPTION` (F311-04, PostgreSQL's view.c / rewriteTargetView): kept in the view's `sql`; the rewrite gives the statement `view_checks` (each a view's `WHERE` over the table, carried down through views), checked on each row written after its constraints | 0.13.0 | done |
| Updatable views of joins and `UNION ALL` (T111; 9075-2 4.19's functional dependencies): viewjoin.lua finds the tables a join is one-to-one with (`analyze`, a closure from each table's row over keys and equalities) and writes them: the view's rows, keys and new values computed first, then one statement for each table, its rows found (executor.lua `stage`) before any is written; a check option and `RETURNING` read the view again by the keys; `cursor` gives a `FOR UPDATE` cursor of such a join its table rows | 0.13.0 | done |
| Hypothetical set functions (T612): the parser makes `rank(a) WITHIN GROUP (ORDER BY x)` the aggregate `rank within group` of a and x, the terms in `opts`; hypothetical.lua has its descriptors, planner.lua `hypothetical` gives them the comparison | 0.13.0 | done |
| Row patterns in a window (R020): `spec.match` of a window (parsepattern.lua `window`), compiled with it by rowpattern.lua `M.window` over the query's columns; window.lua asks its `reduce` for each partition's matches first, and `frame_of` then gives those; `m OVER w` is a call with `std = "measure"` | 0.13.0 | done |
| Aggregates of variance, covariance and regression (T621): `aggregates/var_pop.lua`'s `acc` (exact sums of the values and their squares, an `inverse`) and `aggregates/covar_pop.lua`'s (REALs, PostgreSQL's float8_regr_accum); `numeric.sqrt`, `decfloat.sqrt` | 0.13.0 | done |
| Row pattern recognition in FROM (R010, R030): parsepattern.lua reads `t MATCH_RECOGNIZE (...)` into the FROM item `SELECT * FROM t` with `match`; planner.lua `match_plan` plans the input and gives rowpattern.lua the rest: the pattern as a program of steps, a matcher with a stack of the choices left (a failed step and row is not tried twice when no condition depends on earlier rows), and the expressions, which the planner's `compile` makes in a context with `match`, asked for columns, aggregates and `PREV`, `CLASSIFIER` ... A scope's `origin` says which columns of the input the output's are, for `RENAME` | 0.13.0 | done |
| Nested window functions (T619): parser.lua reads `ROW_NUMBER(marker)` and `VALUE_OF(x AT marker ± n, default)` as calls with `opts.marker`; planner.lua `nested_window` compiles them within a window aggregate's arguments, reading the rows and places window.lua leaves in the function's `nested` while it steps each frame anew | 0.13.0 | done |
| SQL functions (T321-01/03/05, T325; PostgreSQL's functioncmds.c, functions.c): `CREATE [OR REPLACE] FUNCTION` with `RETURN`, `BEGIN ATOMIC` or `AS 'text'` bodies, `DROP FUNCTION`; `flatql.routines`; routine.lua compiles a body once per generation with a context of its own (parameters after columns, every query out to the body correlated), a call's frame on `session.routine_frames`; complete.lua reads `BEGIN ATOMIC ... END;` | 0.13.0 | done |
| Procedures and `CALL` (T321-02/04): `CREATE` / `DROP PROCEDURE`, a one-statement or `BEGIN ATOMIC` body of writes, queries and `CALL`; routine.lua `run` pushes the arguments' frame and the parameters' scope (`session.routine_body`, hidden from views and triggers) and runs the statements through the executor's `dispatch`, within the CALL's statement; savepoints in a body (T272): a mark in `session.savepoints` that names are not looked for past; schema statements in a body (T651) run on a copy of their tree, without the parameters' scope; `SQL SECURITY` (T324) is read from the `sql`; table functions (T326): planner `routine_def` makes a FROM item of one, its rows made as `JSON_TABLE`'s are; `callers.lua` finds what calls a routine, for `DROP`'s `RESTRICT` and `CASCADE`; `sqlpath.lua` has the SQL paths (S071): `SET PATH`, `CURRENT_PATH`, `CREATE SCHEMA ... PATH`, and `bind`, which writes a kept call with its database's name; `overload.lua` chooses among several routines of a name (T341): `type_of` gives an expression's declared type, `pick` applies the type precedence lists, routine.lua `choose` notes the choice by the call's node, which callers.lua reads after planning a text | 0.13.0 | done |
| Variables of a procedure's body and `SET` (SQL/PSM: ISO/IEC 9075-4 14.4, 14.5): parsepsm.lua reads them as statements of the body, `declare_variable` and `set_variable`; routine.lua `locals` lists the parameters and then the variables, which share the CALL's frame, so that `FETCH ... INTO`, `GET DIAGNOSTICS` and the like assign to either; `assignments` gives what a statement assigns, converted, compiled once per entry when it runs and planned by alter.lua | 0.13.0 | done |
| `IF` and `WHILE` in a procedure's body (SQL/PSM: ISO/IEC 9075-4 14.7, 14.11): trees of statements; routine.lua `run` goes through them, `statements` gives the flat list, conditions included, to all that plans a body without running it (alter.lua, infoschema.lua, `check_body`); a query's plan is kept with the entry (`compiled`) unless planning it gave a warning | 0.13.0 | done |
| Polymorphic table functions (B200): a table-valued function of the realm with a table among its `params`, or a function for `columns` (`d.polymorphic`, from ptf.lua `declared` when the extension is loaded). parseptf.lua reads the arguments, a table as `table_arg` with a `SELECT * FROM` it, a `descriptor` with its columns; ptf.lua `def` plans them (planner.lua `ptf_def`, `input_plan`), asks for the columns and gives the FROM item's def, `nested` so that the columns of tables keep their names (`qual`); `def.tvf.open` partitions, sorts and runs the function for each partition. A row passed through (B205) is the function's copy of a table's row, found again by its identity. `units` are the tables whose partitions go together: those of a `COPARTITION`, whose keys are compared with one function, or one table; `combinations` merges a unit's, and the processors are the product of the units' | 0.13.0 | done |
| Polymorphic table functions made in SQL (B200, B208, B209): parseptf.lua reads the parameters and the component procedures of `CREATE FUNCTION` into `s.ptf`; sqlptf.lua `check` compares the procedures with what they are given, and `of` makes of the routine a table function as an extension's, for ptf.lua: `columns` runs `DESCRIBE`, `rows` the others through routine.lua `run` (`designated`). The component procedures are among what the function calls (callers.lua `called`), for DROP, and `replaced` checks the functions after a `CREATE OR REPLACE PROCEDURE`. `isolated` hides the query around (its CTEs, trigger, parameters) and puts a body in `session.body_cursors` with the areas (`ptf=name`, descriptor.lua `ptf_area`) and the cursors (cursor.lua `over`), which `PTF name` finds. An area keeps the layout of its columns and its casts from row to row, until something but a value is put into it (`changed`) | 0.13.0 | done |
| Distinct types (S011): `CREATE` / `DROP TYPE`, `flatql.types`; `Catalog:domain` resolves one as it does a domain, `distinct = true`; distinct.lua checks each expression as the planner compiles it (`check`, by the node's kind and the types overload.lua finds), makes the calls of a type's functions conversions, and checks assignments (`assign`: every place that stores a value calls it when it is planned, as a value has no type when it runs; spec/distinct_store_spec.lua lists them); nothing of it runs in a session without such a type (`any`) | 0.13.0 | done |
| Structured types (S023, S025, S028): a row of `flatql.types` with `attributes`; `Catalog:domain` gives a distinct type with `structured` set (structured.lua `describe`), so that dependencies, operators and storing are distinct.lua's. Values are rowvalue.lua's rows whose `ty` has `object` set, known to `T.row_type` by a name no user can write; the affinity `OBJECT` (`aff` `"object"`) keeps them whole where a row is compared field by field. parsetype.lua reads the statement, `NEW t()` and `x.m(...)`, a call node with `method` whose first argument is `x`; `a.m(...)` is read as a function of the database `a`, and made a method when there is none (structured.lua `call`); `t.a.m(...)` is an accessor's step | 0.13.0 | done |
| Subtypes (S151, S161, S261): `types.supertype`; a type's `ty.path` has its supertypes, the farthest first, and its attributes start with theirs, so that a value of a subtype is read by the places of any of them and is stored whole. `overload.supertype` is the nearest two share: precedence, `common`, distinct.lua `clash`. A file's object has `_flatql_type` where its type is not the declared one (storage/init.lua `encoding`, rowvalue.lua `of_node`). `TREAT` and `IS OF` are call nodes with `subtype`. domain.lua `refuse_values` keeps a type that a stored value is of | 0.13.0 | done |
| Methods (S023, S027): method.lua keeps the specifications as a JSON array in the type's row (`methods`); a method made is a row of `flatql.routines` of the kind `method`, to routine.lua a function whose first parameter is `SELF`, its parameters and result those of the row (`complete`). A call is planned with the method of the declared type that fits (9.6, by overload.lua), and each value runs the one that overrides it for its most specific type (routine.lua `overriding`). callers.lua, assertion.lua and domain.lua find it by the node it is noted at, or by its name where a text was not planned | 0.13.0 | done |
| Orderings (S251, in part): ordering.lua has the `ordering` and `ordering_routine` of a type's row; `rowvalue.orderings` are those of the session whose statement runs (executor.lua `enter`), for types.lua's `compare` and `key`, which know no session. A key is of `MAP`'s value, or of the first value seen that `RELATIVE`'s function says is equal; when an ordering or a routine changes, indexes over structured types are filled again. planner.lua `groupable` and distinct.lua's checks refuse what `EQUALS ONLY` does not order | 0.13.0 | done |
| Typed tables (S051): typedtable.lua writes the columns of the type's attributes out before `Catalog:add_table`, so that the table is one like any other; `flatql.tables` has `of_type`. ALTER TABLE asks `refuse`; altertype.lua changes the tables of a type and its subtypes by ALTER TABLE statements of its own (`follow`, `by_type`). `ONLY (t)` (S111) is `one_table` in a parsed statement | 0.13.0 | done |
| Subtables (S081): subtable.lua. A subtable is a table with its own file, `flatql.tables` has its supertable (`under`). A statement on a table with subtables reads its family: a store of rows made of the members' ones (`family`), with the table's indexes, made again when a member was written (`writes`, the journal's `undone`). UPDATE and DELETE run on the family first (`staging`), then once for each member with the rows picked (`write_family`); MERGE has a writer for each member. `DEREF` finds the row's member by the reference. inherit.lua: a row of a subtable is checked as its supertables' row too; each member has an index of its own rows for a key of a supertable (`ix.over`), and a key written is looked up in all of them (`peers`); fkey.lua's links and trigger.lua's programs of a supertable read a subtable's row as that table's (`above`) | 0.13.0 | done |
| References (S026, S041, S043, S094, S162, S274): reference.lua. `REF(t) SCOPE s` is a distinct type `Catalog:domain` makes when asked (`describe`), its key with the scope, so that designators carry it; it is over the type of the representation (`flatql.types`' `reference`). A self-referencing column is the first, of the type with its own table as the scope, and an identity, a generated or a plain one: nothing else says so (`self_column`). `r->a` and `DEREF(r)` are compiled as the standard's scalar subqueries (`arrow`, `deref`), and `r->m()` as a method of the latter. A table's new name or its drop changes the scopes by `scoped`; what does not plan any more without one is found by `watch` | 0.13.0 | done |
| Views of a type (S043): typedview.lua. `planner.view_query` gives for `ONLY (v)` the query written, derived references before it, and for `v` with subviews `ONLY (v) UNION ALL ONLY (each)`, so that reading and writing are those of any view (viewwrite.lua, viewjoin.lua); `type_columns` makes the planned columns of the attributes' types. `shape` describes the view as a typed table's definition, which reference.lua follows. The rules of `CREATE VIEW` are `check`'s | 0.13.0 | done |
| Transforms (S241, S242): transform.lua; the groups are in the type's row (`transforms`). `DB:exec`, `rows` and the command line run a statement by executor.lua `program`: its parameters are read through `param`, their types found as PREPARE finds them (dynamic.lua `types_of`), and its rows go through `rows`, by the types of the plan's columns. dynamic.lua, descriptor.lua and routine.lua `put_into` do it for `USING` and `INTO`. `session.transforms` is replaced, never changed: prepared statements keep theirs; nil costs nothing | 0.13.0 | done |
| `ALTER TYPE` (S024): altertype.lua. Attributes change while no column's type reaches the type's family (`reaches`), and only when every object that planned before the change plans after it (`guarded`, by callers.lua `each_object`). A new name makes a new `ty` and, for the type's, a new designator, so that the stores with values of the family are replaced (`stores`): each value is made anew (`renewed`), and what a file has is written again only where its text is another. domain.lua `rename_type` rewrites the texts, with the places that call the constructor or a distinct type's function | 0.13.0 | done |
| `GET DIAGNOSTICS` (F120 to F124, T511; diagnostics.lua): a CALL has a diagnostics area (`session.diagnostics`, linked to the one of the CALL it is in) that routine.lua `run` empties before and fills after each statement of the body; `declare.notify` adds warnings to it; the targets are values of the CALL's frame; `DIAGNOSTICS SIZE` is a transaction mode, `session.diagnostics_size`, beside `session.read_only` | 0.13.0 | done |
| Cursors (E121; PostgreSQL's portalcmds.c, pquery.c): `DECLARE`, `FETCH`, `MOVE`, `CLOSE`, `WITH HOLD`, `UPDATE` / `DELETE ... WHERE CURRENT OF`; `OPEN` (E121-04) computes the rows again, a closed cursor keeping its declaration; `SCROLL ... FOR UPDATE` (F831, F832) shows the rows written through it (`M.write`); a `SENSITIVE` one (T231) runs its query again after a write (`Dbs.changes`) and finds its place by the table row; result sets (T471): the cursors `WITH RETURN` a body leaves open are kept with its caller for `ALLOCATE`; a procedure's body has cursors of its own (`session.body_cursors`) and `FETCH ... INTO` its parameters; cursor.lua keeps the rows computed at DECLARE and PostgreSQL's portal position, a one-table query's plan maps each row to its table row (planner `s.cursor`), update_row carries that through an UPDATE, the transaction's end and ROLLBACK TO end cursors | 0.13.0 | done |
| Dynamic SQL (B030 to B036, T472, T652): parsedynamic.lua reads the statements, dynamic.lua keeps them in `session.prepared` by a key of their name's space (identifiers, LOCAL, GLOBAL); executor.lua `M.run` replaces an `EXECUTE` by the statement it names before that starts, with its values (`box`) and plan cache; `PREPARE` plans a query or a write with alter.lua's `plan_step` (a data change delta table's with delta.lua `described`), other statements are only parsed; while it plans, `session.typing` is set and paramtype.lua gives each parameter its type (20.6 GR 5): `M.note` for each expression compiled, `M.stored` for the values that are stored and a routine's arguments, `M.columns` for VALUES and compounds, `M.clauses` for conditions and limits; the type stays with the node (`ptype`), which overload.lua `type_of` reads; a dynamic cursor is cursor.lua's with the key of its statement (`c.statement`), whose query, values and properties `OPEN` takes (`bind`), extended cursor names having a key of their own in the same table; `M.positioned` finds the cursor and table of a prepared `WHERE CURRENT OF`; descriptor.lua has the descriptor areas (`session.descriptors`): `describe` finds the declared type of a plan's column, whose fields infoschema.lua `put_type` gives, `type_of` the type an item says, viewjoin.lua `key` the key of a query's rows (4.19); `EXECUTE ... INTO` fills an area within the statement (`M.run`'s `into`); in a procedure's body (T652) routine.lua `run_text` runs the text's statement through the CALL's `exec`, without the procedure's parameters, `put_into` fills these, and the names are in `session.body_cursors` (dynamic.lua `own`, `lookup`) | 0.13.0 | done |
| Flagging (F812): `PRAGMA flagging` and open's `flagging`; the parser's labels (`s.nonstandard`: a statement's tokens, then the clauses it takes), flagging.lua's calls of non-standard built-ins and the planner's double-quoted strings, each a warning event | 0.13.0 | done |
| Flagging by the catalog (F813, in part): typeflag.lua looks at the types (overload.lua `type_of`) of each expression the planner compiles, of conditions and of values stored, when it is of the statement as written (`flagging.written`); a definition is planned once more when it is made (`definitions`, callers.lua `each_text` and `plan`) | 0.15.0 | done |
| Predicates (F571, T461, F053, F262, F263): `IS [NOT] UNKNOWN` (the parser's `NULL`), `BETWEEN SYMMETRIC` (planner: two `BETWEEN`s, PostgreSQL's rewrite), `OVERLAPS` (stdfunctions.lua `overlaps`, timestamp.c overlaps_timestamp), the extended simple `CASE` (`WHEN < 3`, `WHEN 1, 2`: the parser makes the searched `CASE` it equals, the operand in each predicate) | 0.13.0 | done |
| Period predicates (T502): period.lua reads what follows `PERIOD (a, b)`, which the parser reads as a call, and compiles the `period` node | 0.13.0 | done |
| Periods of tables (T181): `flatql.periods`, on a definition `def.periods` and a CHECK of each; `p WITHOUT OVERLAPS` is an index that is not unique, whose keys written are checked at the statement's end (index.lua `check_fresh`); a `PERIOD` foreign key's rows written are noted and checked then or at COMMIT (fkey.lua `check_periods`); `FOR PORTION OF` is a condition added to `WHERE`, the rows cut by the statement, what is left of them inserted after it (executor.lua `portioned`, `leave`) | 0.13.0 | done |
| System-versioned tables (T180): `def.sysperiod`; the old versions are records of the table's file with the hidden column `_flatql_history` true, in memory apart in `st.history` (`sysversion.split`), so scans and indexes have the current rows only; every write that takes a row away goes by `sysversion.keep` (executor.lua `remove_row`, `update_row`, `delete_loop`); `FOR SYSTEM_TIME` is a source of its own over both (`sysversion.query`); `INFORMATION_SCHEMA`'s views of periods | 0.13.0 | done |
| The standard's functions (T054, T055, T056, T621, T031, T625, T626): `greatest` / `least` (NULLs left out), `lpad` / `rpad`, `btrim`, `width_bucket` (PostgreSQL's float.c, integers exactly); the aggregates `every` / `bool_and`, `any` / `some` / `bool_or`, `any_value`, `listagg` (the parser makes `WITHIN GROUP` its `ORDER BY`; `DISTINCT` with a separator); the literal `UNKNOWN` (a name first, as `TRUE`) | 0.13.0 | done |
| Catalog names (F651): the parser's `qualified` and `in_catalog` take `flatql.` off a name of three parts, or a column's of four; `s.t.*` (`star_of`, the planner's `subscripted`: a JSON column's members when `FROM` has no table `s.t`); `SET CATALOG`, `SET NAMES` (executor `run_set_session`) | 0.13.0 | done |
| Session values (F321, F762, F763): `CURRENT_USER`, `SESSION_USER`, `SYSTEM_USER`, `CURRENT_CATALOG` (`'flatql'`), `CURRENT_SCHEMA` (`dbs.current`); the planner's `SESSION_VALUES`, names first as `TRUE` | 0.13.0 | done |
| Lexer (T661, T662, F421, T351): `0o` / `0b` literals and a `_` after the prefix (lexer.lua `RADIX`, PostgreSQL's scan.l), `N'...'` a string, bracketed comments nested | 0.13.0 | done |
| Statements and clauses (F661, T176, T261, T172, F866): `TABLE t` (the parser's `query_start`, `SELECT * FROM t`); `NEXT VALUE FOR s` (`nextval('s')`, once per row: the planner's `next_row`); `COMMIT` / `ROLLBACK AND [NO] CHAIN` (executor `chained`: the level and access mode kept in `session.tx`); `CREATE TABLE ... AS ... WITH [NO] DATA` (the parser's `query_before_data`, shared with materialized views); `FETCH FIRST p PERCENT` (planner `percent_plan`: the rows without the limits, then sliced) | 0.13.0 | done |
| `ROW (x, ...)` (F641): the parser's row value (`vector`), of one element too | 0.13.0 | done |
| `JOIN ... USING (x) AS j` (F404): the parser's `using_alias`; planner `lookup_name` resolves `j.x` as the unqualified `x` over the scopes up to the join | 0.13.0 | done |
| `IGNORE` / `RESPECT NULLS` (T616, T618) for `lead`, `lag`, `first_value`, `last_value`, `nth_value`, and `nth_value ... FROM FIRST | LAST`: the parser's `ignore_nulls`, `from_last` (the lexer takes `OVER` after them as a keyword); window.lua counts the rows with a value | 0.13.0 | done |
| `U&'...'`, `U&"..."` and `UESCAPE` (F392, F393; PostgreSQL's scan.l): lexer.lua `unicode_escapes`, surrogate pairs joined | 0.13.0 | done |
| Literals in parts (F271, T023) and spaces in `x'...'` (T024): lexer.lua `next_part`, one token of all the parts | 0.13.0 | done |
| Lengths with K, M, G, T, P (T041, T043, T044) and `CHARACTERS` / `OCTETS` (T062): types.lua `length_end`, `length_of`; `USING OCTETS` in stdfunctions.lua | 0.13.0 | done |
| `CREATED`, `LAST_ALTERED` (T011): `created` and `altered` of flatql.routines, `created` of flatql.tables (triggers), catalog.lua `now` | 0.13.0 | done |
| `UNIQUE (query)` (F291): an `exists` node with `unique`; planner `exists` keys the rows without a `NULL` | 0.13.0 | done |
| `CORRESPONDING [BY (columns)]` (F301): planner `corresponding` rewrites the compound, each such operator's sides a `SELECT` of their common columns, the operators nested from the left | 0.13.0 | done |
| `ALTER COLUMN ... DROP EXPRESSION [IF EXISTS]` (F385; tablecmds.c ATExecDropExpression): alter.lua `drop_expression` clears the column's `generated` in `flatql.columns`, a stored column keeping its values; a virtual one refused | 0.13.0 | done |
| `SEARCH` / `CYCLE` of a recursive CTE (T131-T133; PostgreSQL's rewriteSearchCycle.c): planner `search_cycle` rewrites the CTE's query when first planned, the columns computed by stdfunctions.lua `search_depth`, `search_breadth`, `cycle_path`, `cycle_has` (JSON values: no arrays) | 0.13.0 | done |
| `GLOBAL` / `LOCAL TEMPORARY` tables and `ON COMMIT PRESERVE ROWS \| DELETE ROWS \| DROP` (F531; PostgreSQL's PreCommit_on_commit_actions): the actions kept in `session.on_commit`, run by executor `on_commit_actions` before each commit | 0.13.0 | done |
| `SET CONSTRAINTS ALL \| names DEFERRED \| IMMEDIATE` (F721; PostgreSQL's AfterTriggerSetState): `session.constraint_modes`, journaled, read by fkey `mode` for foreign keys (a `DEFERRABLE [INITIALLY IMMEDIATE]` one now kept: `deferred` false) and deferrable keys (`check_deferrable`); made IMMEDIATE, what was put off is checked at once, and a check that fails undoes the change of modes | 0.13.0 | done |
| `TABLESAMPLE BERNOULLI \| SYSTEM (p) [REPEATABLE (s)]` (T613): the table read as `(SELECT * FROM t WHERE tablesample(...))` (planner `sample_where`, the wrapper of `AS alias (columns)`), stdfunctions `tablesample` a hash of the seed and the row's values; `DISTINCT` window aggregates (T627): window.lua skips values seen in the frame | 0.13.0 | done |
| `ALTER TABLE ... ADD [CONSTRAINT n] PRIMARY KEY \| UNIQUE \| FOREIGN KEY`, `DROP CONSTRAINT` of them `[RESTRICT \| CASCADE]` (F381, F388): alter.lua `add_key` (`Catalog:add_key`, the store rebuilt), `add_foreign_key` (fkey `check_added`), `drop_key` (fkey `broken`: the foreign keys that lose their parent key); a key's `CONSTRAINT` name kept in `flatql.indexes.constraint_name` | 0.13.0 | done |
| Subqueries in `CHECK` (F671; assertion.lua): checked at the statement's end, of the tables it wrote (`Dbs:wrote`) and those their subqueries read | 0.13.0 | done |
| Assertions (F521; assertion.lua): `flatql.assertions`, computed at the end of a statement that wrote a table they read; deferred ones noted in `session.assertions_due` for `SET CONSTRAINTS` and `COMMIT` (`assertion.due`) | 0.13.0 | done |
| `[NOT] ENFORCED` (F492), `ALTER TABLE ... ALTER CONSTRAINT`: `flatql.constraints.enforced`; `planner.checks` compiles a `CHECK` that is not and leaves it out, fkey.lua `links` leaves such a key out of a table's | 0.13.0 | done |
| Partitioned outer joins (F403), `t PARTITION BY (c) RIGHT JOIN u`: parser.lua `partitioned` makes the joins of a table that is not FROM's first a term of their own, join.lua `partitions` resolves the columns, its steps keep the matches of each partition | 0.13.0 | done |
| Data change delta tables (T495), `FINAL / NEW / OLD TABLE (a change)` in FROM: delta.lua runs the change through the executor's `dispatch` with a `RETURNING *` before the query is planned, and gives its rows as FROM's table; `st.final` makes a nested write of FINAL's table fail (`pinned`) | 0.13.0 | done |
| `UNIQUE (VALUE)` (S291): `catalog.entire_key` makes it a key of every column, `flatql.indexes.entire_row` keeps that it is one, which `ALTER TABLE ... ADD` and `DROP COLUMN` follow | 0.13.0 | done |
| `UNIQUE NULLS [NOT] DISTINCT` (F292), of constraints, `CREATE UNIQUE INDEX` and the `UNIQUE` predicate: `flatql.indexes.nulls_not_distinct`; index.lua `key` gives a key with a `NULL` its place in the map (lookups ask for none: `= NULL` finds no row) | 0.13.0 | done |
| Named arguments `name => value` (T521, T524): parser `arguments` (a call's `arg_names`), matched to the parameters in routine.lua `matched`; `OUT` and `INOUT` parameters of procedures (T523): `CALL` gives a row, the first of the body's last statement (`output_row`) | 0.13.0 | done |
| `INFORMATION_SCHEMA` (F021-01, -02, -03): infoschema.lua, `SCHEMATA`, `TABLES`, `COLUMNS`, `VIEWS`, made when queried; declared types under the standard's names (`put_type`), what a view takes from `viewwrite.analyze`, which of its columns are never NULL (T101) from `nullable.lua`, over the plan `subquery_def` keeps | 0.13.0 | done |
| `INFORMATION_SCHEMA`'s constraints and domains (F021-04, -05, -06): `catalog.constraints_of` names every constraint, those without a name as PostgreSQL does, computed and kept with the definition; `DROP CONSTRAINT`, `SET CONSTRAINTS` (`fkey.made_key`) and DROP's notice use the same names | 0.13.0 | done |
| `INFORMATION_SCHEMA`'s `ROUTINES`, `PARAMETERS`, `SEQUENCES`, `TRIGGERS`, `TRIGGERED_UPDATE_COLUMNS`, `USER_DEFINED_TYPES` (T321-06, -07, S011-01): from the `CREATE` texts, the parser giving a body's and a `WHEN`'s text (`body_sql`, `when_sql`) | 0.13.0 | done |
| `INFORMATION_SCHEMA`'s views of structured types (S023, S024, S041, S081, S241): `ATTRIBUTES`, `METHOD_SPECIFICATIONS`, `METHOD_SPECIFICATION_PARAMETERS`, `REFERENCED_TYPES`, `DIRECT_SUPERTYPES`, `DIRECT_SUPERTABLES`, `TRANSFORMS`: infoschema.lua, from the types' rows as structured.lua, method.lua (`listed`) and transform.lua (`groups`) read them; `ELEMENT_TYPES`, `FIELDS` and `REFERENCED_TYPES` are one walk of a declared type (`put_inner`) | 0.13.0 | done |
| `INFORMATION_SCHEMA`'s usage and privilege views (F341, F231), `ENABLED_ROLES`: what a view's query or a routine's body names is noted as it is planned, by ALTER TABLE ... RENAME's hooks (`session.renaming`; infoschema.lua `uses`) | 0.13.0 | done |
| `INFORMATION_SCHEMA`'s `SQL_FEATURES`, `SQL_SIZING`, `SQL_PARTS`, `SQL_IMPLEMENTATION_INFO` (F501, F502, F869): sqlfeatures.lua, written from features.tsv by `scripts/sqlfeatures.lua` when run by hand; standard_spec fails when they differ | 0.13.0 | done |
| The standard's row triggers (T213 to T216, T218): a single statement or `BEGIN ATOMIC` body, `REFERENCING`'s row names, the first made first, `AFTER` ones at the statement's end (`trigger.statement`); `alter.plan_step` plans `MERGE`, `CALL` and `WITH` for them; complete.lua's state 10 | 0.13.0 | done |
| Statement triggers and transition tables (T212, T200, T211): `trigger.begin` fires `BEFORE` ones and enters `AFTER` ones in the statement's frame, whose rows are the tables, found through `session.ctes` | 0.13.0 | done |
| SQL/JSON's constructors and `IS JSON` (T811-T814, T822, T830), `JSON(n)` (T802): parsejson.lua reads their syntax (`later_parsers("json")`) into calls with `opts`, their clauses, which sqljson.lua's descriptors and the aggregates `json_objectagg`, `json_arrayagg` get as `ctx.opts`; `RETURNING` a text type is a `CAST` around the call; `JSON_ARRAY(query)` a subquery with `json_arrayagg`; the lexer's `:x` taken apart after a key (`accept_colon`); `jsonvalue.parse` strict and telling a key twice | 0.13.0 | done |
| `OCCURRENCES_REGEX`, `POSITION_REGEX`, `SUBSTRING_REGEX`, `TRANSLATE_REGEX` (F842–F846): the parser's `REGEX_NAMES`; calls with `std` whose `opts` say which argument is each clause's (stdfunctions.lua) | 0.13.0 | done |
| Regular expressions (F841, F847, T837): `LIKE_REGEX` (a `like` node, its FLAG in `escape`) and a path's `like_regex` over regex.lua, unicode.lua its data | 0.13.0 | done |
| Collations of the two sides of a comparison, conflicts an error (9075-2 9.15): collation.lua, as PostgreSQL's parse_collate.c | 0.13.0 | done |
| `UCS_BASIC`, `COLLATION FOR`, `SET COLLATION` (F692, F693): collation.lua `mark` gives a direct statement's nodes the session's collation (`session_coll`), planner.lua `compile` their operands | 0.13.0 | done |
| `CREATE` / `DROP COLLATION` (F690), `flatql.collations`: `Catalog:order` turns a name into its order (`nocase`, `pad:nocase`) when a definition is read, so indexes and comparisons know orders only, and the row stays beside it for its name; collation.lua finds, makes and releases them | 0.13.0 | done |
| Character sets (F461): charset.lua has the standard's (9075-2 4.2.7) with what each character of a text is looked at for. A type has its own in its name (`varchar(5) CHARACTER SET latin1`, parser.lua `type_name`), which `charset.split` takes apart; `T.affinity`, signatures and the like see the name without it. The check is part of `limit_of` (types.lua), so of storing and `CAST`, and not of reading a file. `_latin1'...'` is an `introducer` token (lexer.lua) before the string's, and in the tree a `CAST` (`introduced`); `SET NAMES`: `charset.mark` walks the strings (`names`) of a statement given. `charset.of` finds an expression's from its tree when it is asked: by what counts octets (`ctx.units`), by `SET COLLATION ... FOR`, for a view's columns; `T.charsets` is false until one is named, so nothing else pays | 0.13.0 | done |
| `CREATE` / `DROP CHARACTER SET` (F451), `flatql.character_sets`, `DEFAULT CHARACTER SET` of a schema: usercharset.lua. A type that names one is an unnamed domain (`M.domain`, as xmlschema.lua's types are): `Catalog:domain` and `domain.of_cast` give the same type of its source, with its collation, so charset.lua and types.lua know the built-in names only. A query reads the type of such a column with the database before the set's name (`column_type`), so that it is found from another one. `usercharset.uses` finds what names one, for `DROP`; parsecharset.lua has the statements | 0.13.0 | done |
| `CREATE` / `DROP TRANSLATION`, `TRANSLATE(x USING t)`, `CONVERT(x USING c)` (F695, F696), `flatql.translations`: translation.lua. A transliteration is the specific name of a function; the call is compiled as that function's between two CASTs to the character sets. `callers.of` counts one as what uses its function, as it does a cast | 0.13.0 | done |
| User-defined casts (S211): `CREATE` / `DROP CAST`, `flatql.casts`: usercast.lua `pick` finds the cast between two types by their designators and precedence lists, a distinct type's own two among them; the planner compiles a `CAST` by one as a call of its function (`compile`); `distinct.assign` gives what converts a stored value by one `AS ASSIGNMENT` (`stored`, `converter`), which each place that stores applies; the cast a node used is noted, so that `DROP CAST` finds what depends on it by planning the objects' texts | 0.13.0 | done |
| `NORMALIZE`, `IS NORMALIZED` (T061, F394): parser.lua `normal_form`, calls with `std`; normalize.lua is UAX #15's algorithm and its data | 0.13.0 | done |
| `SUBSTRING(s SIMILAR p ESCAPE c)` (T581): `pattern.similar_substring` | 0.13.0 | done |
| Arrays (S090, S091, S093, S095-S099, S201, S203, S204, S301, S401, S403, S404): `ARRAY[...]`, `x[i]`, `\|\|`, `CARDINALITY`, `ARRAY_MAX_CARDINALITY`, `TRIM_ARRAY`, casts, columns: array.lua, planner.lua `array`, `element`; `SET x[i] = v` is `SET x =` an `assign_element` node over the old value (parser.lua `set_list`); a file has a JSON array (storage `encoding`); `ARRAY(SELECT ...)` is a `subquery` node with `array`; `UNNEST` is a table function without a descriptor (planner.lua `unnest_def`); an array of a distinct type is for `Catalog:domain` a type with `element` and a `key`, for overload.lua the designator `key ARRAY`; what takes an array or a multiset asks `overload.collection` for the source of a distinct type over one; a row type with a field of a distinct type is one with `fields` in the same way (`Catalog.row_of`), its designator that of the fields' | 0.13.0 | done |
| Multisets (S202, S271, S275, S281, S402, T882): the value is an array's with MULTISET_MT, its text, casts and storing array.lua's (a file has the same JSON array), what compares and combines them multiset.lua's; `MULTISET[...]` is an `array` node with `multiset`, `MULTISET(SELECT ...)` a `subquery` node with `array = "multiset"`, `COLLECT` is array_agg's (aggregates/collect.lua), the operators and predicates are `multiset` nodes (`op`, `args`) that parsemultiset.lua reads and sqlmultiset.lua compiles; `T.collection_type` and `overload.element_type` give the elements' type and which of the two kinds it is | 0.13.0 | done |
| Row types (T051, T053, T326): `ROW(x T, ...)` as a type (parser.lua `row_type`, read back by `T.row_type`), `ROW(...)`, `(x, y)` and a subquery of several columns as values (a `vector` node, `MAY_BE_ROW`), `(e).x` a `field` node, `t.a.x` and `a.x` found by `resolve_column`; `(e).*`, `t.a.*` and `a.*` are result columns with `all`, or stars of a table FROM has not, which sqlrow.lua `spread` makes `field` nodes of before the select list is read; `SET a.x = v` is `SET a =` an `assign_field` node with all the fields set in one statement; a file has a JSON object (storage `encoding`); NOT NULL asks for a value, as PostgreSQL's; `TABLE(SELECT ...)` is a `subquery` node with `array` and `whole` (planner.lua `array_query`); distinct.lua `clash` compares two row types field by field, usercast.lua `planned` finds the casts of their fields; infoschema.lua `put_inner` walks a type for `ELEMENT_TYPES` and `FIELDS`; paramtype.lua `set` and `alike` go into a row's parameters | 0.13.0 | done |
| SQL/XML (ISO/IEC 9075-14): its types (X010-X016, X181, X182, X231, X232, X251-X254), `RETURNING SEQUENCE` and `IS CONTENT` (X091, X241, X242), `XMLPARSE`, `XMLSERIALIZE`, `IS DOCUMENT` and `SET XML OPTION` (X010-X016, X060-X078, X090, X211), `XMLELEMENT` and the other publishing functions (X020-X038, X080, X085, X120, X400), `WITH XMLNAMESPACES(...), XMLBINARY HEX` before queries, in DML, `CHECK`, generated columns and bodies (X081-X084, X131-X135), `XMLEXISTS`, `XMLCAST` and `XMLQUERY` (X096, X025, X170, X171, X190, X200-X206), `BY REF` and `BY VALUE` (X221, X222), `XMLTABLE` (X086, X300-X305; in FROM as `JSON_TABLE`, its `json_table` with `xml`), tables, queries, cursors, schemas and the catalog as XML and XML Schema (X040-X059, xmltables.lua, by PostgreSQL's functions), registered XML Schemas (X160, X161: `CREATE` / `DROP XMLSCHEMA`, `flatql.xmlschemas`; xmlschema.lua finds one, xsd.lua reads it when it is first asked for, content models are automata with counters, xsdmodel.lua), `XMLVALIDATE` and `IS VALID` (X271-X286, X141-X157; xmlvalid.lua, xsdcheck.lua), the types `XML(DOCUMENT(XMLSCHEMA ...))` and `XML(CONTENT(XMLSCHEMA ...))` (X191, X192, X256, X257, X260-X264: domains without a name, xmlschema.lua `domain`, which `Catalog:domain` and domain.lua `of_cast` give, `caster` the values of `CAST`): parsexml.lua reads the syntax (`later_parsers("xml")`) into calls with `opts`, their type made by a `cast` node as SQL/JSON's; sqlxml.lua has the functions, reached through stdfunctions.lua; xmlmap.lua has the XML of names and values, `d.plan` (sqlxml.lua `named`) the names of columns without `AS`; parsexml.lua resolves prefixes in the namespaces its `scope` has; xmlparse.lua and xmlwrite.lua make trees of texts and texts of trees, the writer declaring what a name needs; xquery.lua reads an expression, with the statement (its errors are the statement's) and when the call is planned, xqueryrun.lua compiles it to closures and runs it, xmlatomic.lua has the atomic values; the option is `session.xml_document`, `T.xml_document` while a statement runs | 0.13.0 | done |
| The simplified accessor (T860–T864): the parser makes `t.j.a[1].integer()` the call of `JSON_QUERY` or `JSON_VALUE` it stands for (parsejson.lua `P.accessor`), marked `accessor`; planner.lua finds its column (`find_column`: `schema.table.column` first) and checks that it is JSON; a bare `a.b.c` is tried as a member when no such column exists; a result column ending in `[1]` keeps both readings (`accessor` of the column, `subscripted`) | 0.13.0 | done |
| `JSON_TABLE` (T821, T824, T827, T838): parsejson.lua reads it in FROM into the item's `args` (the document, `PASSING`'s values, the `DEFAULT`s) and `json_table` (columns, the plan as scans in scans and joins of them); planner.lua `json_table_def` makes its columns, `table_functions` compiles its arguments over the tables before it, as a table-valued function's; sqljson.lua `json_table` makes its rows, a column's value when a row has it | 0.13.0 | done |
| Datetime templates, `CAST(x AS type FORMAT '...')` (T839), and a path's date and time methods (T867, T873-T878): template.lua reads and writes by a template (cached by its text), after PostgreSQL's formatting.c in its standard mode; planner.lua `cast_format`, not constant when the template takes the current date | 0.13.0 | done |
| SQL/JSON's query functions (T803, T823, T825, T826, T828, T829, T851) and path language (T831-T836, T840, T865, T866, T868-T872): jsonpath.lua parses a path (cached by its text) and runs it over jsonvalue.lua's trees, after PostgreSQL's jsonpath_exec.c; its numbers are decimal.lua's. The functions' descriptors have `build(fs, opts, conv)` in place of `x`: they get the compiled arguments, so a `DEFAULT` is computed when needed, and `RETURNING`'s conversion (planner.lua `returning`) | 0.13.0 | done |
| make slt: 5,934,883 pass, 0 fail, 4,988 skipped, 8 tainted; 0.13.0 tagged | 0.13.0 | done |
| JSON and YAML tables with a `$schema` in their file: tableschema.lua maps a definition to JSON Schema and back; written with every change of the table | 0.14.0 | done |
| Large files read as a stream (`stream_size`, design 14.7): storage/stream.lua; rows passed on one at a time | 0.14.0 | done |
| Temporary files (`work_mem`, design 14.8): spill.lua for sorts, groups, `DISTINCT`, compounds and results; partjoin.lua, windowparts.lua and semijoin.lua for joins, windows and `IN (SELECT ...)` | 0.14.0 | done |
| make slt: as at 0.13.0; 0.14.0 tagged | 0.14.0 | done |
| Workbooks (`.xlsx`) as databases, a sheet a table: ZIP and DEFLATE, codec/xlsx/, workbook.lua; the schema in notes | 0.15.0 | done |
| make slt: as at 0.14.0; 0.15.0 tagged | 0.15.0 | done |

## Overview

A handle (`flatql.open`) mounts a directory, a file or `:memory:` as the `main` database,
plus `temp`, the `flatql` metadata database (the unit's hidden `.flatql/` directory, whose
tables are JSON files like any other) and whatever is attached. Each
statement is tokenized, parsed into an AST, resolved and planned into a tree of
iterators, and run. Reads come from tables decoded from their files and cached; writes
are kept in memory by the transaction until it commits, when every changed file is
re-serialized from its concrete syntax tree (so what was not changed keeps its bytes) and
replaced on disk through a journaled protocol. The file system is reached through one
interface with four backends. Functions, aggregates, collations, data types, file
formats, index types and CLI output modes are all found by name in the handle's realm:
flatql's own and those of the extensions the database declares.

```
──►  a call           ┄┄►  a lookup by name in the handle's realm      ══►  a disk write

┌────────────┐    ┌──────────────────────────┐
│ bin/flatql │───►│ cli (P1)                 │┄┄► cli modes
└────────────┘    │ REPL, dot commands,      │
                  │ .mode, .import, .load    │
                  └──────────────────────────┘
                               │ exec / rows
                               ▼
┌───────────────────────────────────────────────┐     ┌───────────────────────────┐
│ init (P1): open · exec · rows · transaction · │────►│ extension (P1 inside, P2  │
│ close · NULL · real · blob · readonly         │     │ open): search path,       │
└───────────────────────────────────────────────┘     │ .control, realm, versions │
        │ open          │ sql                         └───────────────────────────┘
        ▼               ▼                                           ┆
┌───────────────┐   ┌───────┐   ┌────────┐   ┌──────────┐   ┌─────────────┐
│ databases (P1)│   │ lexer │──►│ parser │──►│ planner  │──►│ executor    │┄┄► functions,
│ storage units,│   └───────┘   └────────┘   │ resolve, │   │ iterators,  │    aggregates,
│ main, temp,   │                            │ indexes  │   │ sort        │    collations,
│ attach, use   │                            └──────────┘   └─────────────┘    types
└───────────────┘                                  │              │
   │         │                                     ▼              ▼
   ▼         ▼                              ┌────────────┐  ┌───────────────┐
┌───────┐ ┌───────────────┐                 │ types (P1) │  │ txn (P1)      │
│ meta  │ │ catalog (P1)  │                 │ values,    │  │ snapshots,    │
│flatql.│ │ .flatql/ JSON │                 │ compare,   │  │ commit 1-5,   │
│ *     │ │ inference     │                 │ key        │  │ journal, lock │
└───────┘ └───────────────┘                 └────────────┘  └───────────────┘
                                                               │        ║
                                                               ▼        ║ tmp, journal,
                                              ┌──────────────────┐      ║ rename
                                              │ storage (P1)     │      ║
                                              │ rows ⇄ CST       │      ▼
                                              │ codec: json, csv,│  ┌───────────────────┐
                                              │ yaml (+ formats) │─►│ fs (P1): ffi_posix│
                                              └──────────────────┘  │ ffi_windows · lfs │
                                                       ┆            │ · stdlib          │
                                                       └┄┄► formats └───────────────────┘
```

## Layers

| Layer | Modules | Owns |
|---|---|---|
| API | `init`, `cli`, `bin/flatql` | handles, options, results, errors as `flatql.Error`; the REPL |
| SQL | `lexer`, `parser`, `planner`, `executor`, `sort` | text → AST → iterator tree → rows |
| Values | `types`, `realm`, `collation`, `pattern`, `regex`, `unicode`, `normalize`, `utf8util` | the runtime representation of values, comparison, arithmetic, built-in functions |
| Data | `databases`, `catalog`, `meta`, `storage/`, `codec/` | what a handle sees: databases, tables, columns, their files |
| Transactions | `txn`, `commit` | changes kept in memory (`txn`); the commit protocol on disk, journal, locks, recovery (`commit`) |
| System | `fs/` | the file system: read, write, rename, list, lock, sync |
| Extensions | `extension` | the realm, the search path, control files, versions, upgrades, backups |

A module calls only its own layer and the layers below it; `fs/` is the only module that
touches the file system, `txn` the only one that writes to it.

## Opening a database

`flatql.open(path, opts)` (and `flatql <path>`) decides the mode from the path:

| path | Mode |
|---|---|
| a directory | directory: the root is `main`, each first-level subdirectory and workbook a database |
| a `.json` / `.jsonc` / `.csv` / `.yaml` / `.yml` file (or a declared extension format) | one file: a database of one table |
| an `.xlsx` / `.xlsm` file | one file: a workbook, a table per sheet |
| `:memory:` | memory: nothing is read or written |
| missing, no extension | a directory, created on the first write |

```
open(path, opts)
  │
  ├─ fs: pick a backend (ffi, lfs, stdlib, or opts.fs)                     see fs backends
  ├─ databases: the storage units — the root (with its subdirectories) or the file;
  │             temp (memory); flatql (.flatql/)                            P1
  ├─ txn: a journal in a unit? its writer alive → wait (busy_timeout); dead → recover
  ├─ catalog: the system tables of .flatql/ (tables, columns, indexes, ...), checked
  ├─ extension: .flatql/extensions.json → enable each (requires first) from the search
  │             path; missing or of another version: unavailable           P2b
  └─ discovery: the tables — listed (ffi, lfs) or registered + probed by name (stdlib);
                the enabled extensions' formats included
```

- A **storage unit** is what can be opened on its own: a directory (with its subdirectory
  databases and workbooks) or a single file. Each unit has its own journal, lock file and
  metadata, all at its root.
- **Metadata** is the `flatql` database: `.flatql/` at the unit's root (a single file's is
  the sidecar `.<file>.flatql/`; `:memory:`'s is in memory). Its stored system tables are
  JSON files written like any table (so losslessly, comments kept): `tables`, `columns`,
  `indexes`, `index_columns`, `constraints`, `databases`, `extensions`, `settings`,
  `backups`, `foreign_data_wrappers`, `foreign_servers`, `user_mappings`, `comments`, `periods`,
  with SQLite's column names (PostgreSQL's where SQLite has none). DDL changes them in the
  same commit as the data; hand edits are checked on open (file and line). Computed,
  read-only tables show the session: `database_list`, `table_list` (inferred tables
  too), `extension_status`, `available_extensions`, `extension_update_paths`.
- Everything flatql creates starts with `.` (hidden on Linux and macOS; `ffi_windows` sets
  the hidden attribute); a database name may not start with `.`.
- Names are case-insensitive for ASCII only (SQLite's rule); file names are matched by
  their ASCII-lowercased key, two files with the same key are an error, new files keep
  the spelling of their CREATE statement, and data keys match column names exactly.
- Unqualified table names look in `temp`, then in the current database (`USE`).
- A table is recorded (`flatql.tables`, `flatql.columns`: declared types and
  constraints, checked on reading), or only a file: then its columns and types are
  inferred from the data (design 7.7) and widen on writes. `CREATE TABLE` over an
  unrecorded file adopts it, checking its data against the declaration. A recorded table
  without a file is empty; its file is made at the first write that leaves it rows.
- Rows are read when a table is first used (`storage.load`, through the CST: the fast
  value-only decode is milestone 9's). temp's metadata rows stay in memory.
- `opts.readonly`: no write, no file created; temp still takes writes.

## A statement

```
"SELECT name FROM notes WHERE id = ?"
  │
  ▼ lexer       tokens: SQLite's tokenize.c rules (quoting, numbers, comments, keywords,
  │             the %fallback keywords usable as identifiers)
  ▼ parser      AST: recursive descent over parse.y's grammar, Pratt for expressions with
  │             parse.y's precedence
  ▼ planner     resolve names (resolve.c: temp first, aliases, DQS, TRUE / FALSE), compile
  │             expressions into closures with their affinity and collation; WHERE's
  │             terms on an index's → its rows, otherwise a full scan; joins
  │             (join.lua) one table at a time, hashed on `=` between the sides
  ▼ executor    scan · filter · group (hash by types.tuple_key) · having · windows
  │             (window.lua) · project · distinct · sort (stable, sort.lua, spill.lua) ·
  │             offset / limit; DML with STRICT
  │             types, NOT NULL, PRIMARY KEY / UNIQUE; every change journaled (txn.lua)
  ▼ rows        to db:rows / the CLI
```

The parser is recursive descent, its functions closures over the token list and the cursor
(`new_parser`). They are made once: `M.parse` keeps an idle parser, whose state is reset
for each text, so a variable that a text changes must be added to that reset, or to the
`reset` of parsexml.lua and parsepattern.lua (`spec/parser_reuse_spec.lua` compares every
record's trees with a new parser's). A text read while another is (a routine's body) gets
a parser of its own, and one that raised is thrown away. The functions of rare statements
are made when first needed (`later_parsers`, `med_parsers`). A DROP and a CREATE FUNCTION
look at the other objects' texts before and after their change with one parse of each: a
view's tree is planned twice, a tree with a call of several routines' name is parsed again
once planned, as its nodes have what was found (`callers.lua` `parsed`;
`spec/ddl_parses_spec.lua` counts). Its output is plain tables (`parser.lua` documents
each kind; `parser.dump` prints them as S-expressions, which `spec/golden/parser/` holds):

```
"SELECT a, count(*) FROM t WHERE a > ? GROUP BY a"
(select
  (column (col a))
  (column (count *))
  (from t)
  (where (> (col a) (param ? 1)))
  (group-by (col a)))
```

- Literals are already values (`types`): with a point, or an integer beyond ±(2⁵³−1), a
  decimal, with an exponent a REAL; a hex literal beyond the integers is an error; parameters
  are numbered as SQLite numbers them (`?`, `?N`, `:a` once per name).
- A double-quoted name keeps its quote: the resolver turns it into a string when no column
  has that name (SQLite's default, DQS).
- Syntax flatql does not have (virtual tables, ...) is recognized and refused as
  `UNSUPPORTED`; errors carry the line and column.
- Joins in parentheses (parse.y:777): one term is that term; several, first in FROM with
  no alias or constraint, are spliced into FROM; else they are a subquery `SELECT *` of
  them marked `nested`, whose columns keep their tables' names (`quals`, SQLite's
  SF_NestedFrom): `lookup_name` finds `b.x` there, and every column of a name counts, so
  a name of two of its tables is ambiguous.
- `WINDOW`, `OVER` and `FILTER` are keywords only where SQLite's tokenizer takes them as
  such (`analyzeWindowKeyword` and the others: `OVER` after `)` before `(` or a name),
  else names, so `SELECT over FROM t AS window` works as in SQLite.

- Comparisons follow SQLite's affinity rules (`sqlite3CompareAffinity`): a column of a
  numeric type against text that is a number compares numbers, a TEXT column against a
  number compares text; a column of a compound has its SELECTs' affinity where they agree
  (`compound_affinity`). The collation is `collation.lua`'s choice (the standard's 9.15, as
  PostgreSQL's parse_collate.c): an explicit `COLLATE`, else a declared one, else CHAR(n)'s, on
  either side; two that order differently raise, not the left one's as in SQLite. A compound's
  column of two gets one that raises when it compares (`conflict`).
  A column of an extension's data type (`xtype.lua`) brings the type's ordering as its
  collation (`type:semver`, over the column's own; an explicit `COLLATE` still wins), and
  a constant or parameter compared with it goes through the type's `input` first.
- A row is an array by column number, the tables of FROM side by side (each scope has an
  offset; one table's rows are its store's arrays as they are); in an aggregate query an
  expression sees the
  group's row (its last row, or the row `min()` / `max()` chose when it is the only
  aggregate, as `select.c`) followed by the aggregates' results. With grouping sets the
  rows are grouped once per set; the group's row also has `gs` (the GROUP BY terms'
  values, NULL outside its set) and `gin` (its set), and in the result, HAVING and ORDER
  BY an expression equal to a term compiles to its value (`grouping_term`,
  `grouping_ref`; PostgreSQL's rule, which SQLite's bare columns cannot give).
- An aggregate that reads only an outer query's columns is that query's (`agg_home`: the
  innermost whose columns it reads, as resolve.c's `sqlite3ReferencesSrcList`). The
  subquery, compiled while that query plans, signals it (`outer_aggregate` raises
  `{ outer_agg, level }`); that query's `select_core` catches the signal and plans again,
  now an aggregate query with the aggregate in its first slots (`cx.outer_aggs`). The
  subquery then reads the slot from the outer row (`env.row`), as it reads an outer
  column. `has_agg` leaves such an aggregate out of the subquery's own.
- Results are materialized (an array of rows); `LIMIT` stops the scan early when nothing
  sorts, groups or removes rows. The standard's `OFFSET` / `FETCH FIRST` are the same
  limit and offset; `WITH TIES` keeps the sort (no index order) and extends the slice
  while the next row's ORDER BY keys equal the last's (PostgreSQL nodeLimit.c).
- Row values (`(a, b) < (1, 2)`) exist only inside comparisons, `IN` and `BETWEEN`, which
  compile them element by element (`codeVectorCompare`); `CASE x WHEN y` compiles each
  WHEN as the comparison `x = y`. A subquery of several columns is one (`is_row`): its
  plan is made once per node (`sub_plan`), and its first item runs it, the others reading
  that row. An aggregate with `ORDER BY` in its arguments keeps each
  row's arguments in its group and steps them, sorted, when the group ends.
- `EXPLAIN QUERY PLAN` (`eqp.lua`) plans the statement with a recorder in
  `session.eqp` (nil otherwise: each hook is one test) and runs nothing. Each line is
  noted where the decision is made: a FROM term's `MATERIALIZE` around its planning, a
  subquery's line around its plan (`planned_sub`), a compound's parts, and a query's table
  lines once `access_plan` (its third result) or `join.plan`'s `describe` (the order and
  how each table is read, computed now as a run would) has decided, put before the lines
  its WHERE's subqueries noted. An expression compiled twice notes its line once (keyed
  by parent, node and tag); `select_core` drops what a try planned again had noted.
- Constant expressions are computed once at compile time (`fold`), keeping their affinity
  and collation (`CAST('5' AS TEXT) = 5` compares text).
- Joins (`join.lua`): FROM is a list as SQLite's SrcList, joined one table at a time,
  in FROM's order with an outer join, else by row counts when the query runs
  (`join_order`): the smallest table first, then the smallest an `=` ties to those joined
  (no cross product where a condition links the tables), each order planned once and
  kept with the statement's plan. Names
  resolve as `lookupName` (USING columns once; RIGHT / FULL JOIN take the right one /
  `coalesce()`). WHERE and ON are split at AND and each term compiled with the set of
  tables it reads, then placed: `=` between the tables so far and the next is a hash key
  (or a probe of an index the next table's column leads), a term of one table filters its rows
  first, the rest is checked on each pair in a scratch row. An inner join's ON is WHERE
  unless a RIGHT or FULL JOIN is in the FROM, and no WHERE term moves before a RIGHT or
  FULL JOIN (it would change which rows have no match). A step's hash of a table with no
  filter of its own and plain-column keys is kept for the statement (`session.runs`)
  while the table's rows, their count and its writes (`databases:touch` counts them)
  stay: a correlated subquery or a recursive CTE's step joins again without hashing
  again (SQLite builds an automatic index once). `executor.run` drops it when the statement
  ends or fails (`session.hashed`), for the plan it hangs on is kept; so too what else a plan
  holds of a run (`planner.until_end`): the rows of subqueries, views, CTEs and table functions,
  the set of an `IN`, window functions' values. A statement run inside another (`EXECUTE`, an
  extension's function) lets go of its own only. A single key is hashed
  by `types.key` itself, several by `types.tuple_key`; a bucket is the row's number until a
  second row has the key, then a list (`spec/join_keys_spec.lua`: each two types of keys).
  The joined rows are not kept: the hashes made, a row of the first table goes through all
  steps in one scratch row before the next is taken, and a copy of what comes out goes to
  the query (planner `feed`, `each_row`), which may say that it has enough (`LIMIT`, `EXISTS`). A
  RIGHT or FULL JOIN's rows without a match come after the others of its step, as each
  step's `finish` runs once the first table is read.
- Subqueries: a plan (`M.select`) compiled inside its outer query's context
  (`cx.outer`). A name not found in the query's tables is looked up in the outer ones; it
  reads the outer row from `env.row`, which the subquery's expression sets before it runs
  the plan, and marks the queries in between correlated. A plan that is not correlated
  runs once per statement (`session.runs`, as `OP_Once`; a trigger's and a procedure's
  statements have runs of their own); an index lookup is chosen when
  the plan is made and its value (a constant, a parameter, an outer column) computed
  each run. `IN (SELECT ...)` of one column is a hash set (so are `= ANY` and `<> ALL`; other
  quantified comparisons test each row, `quantified`); a FROM subquery is a scope
  whose store's rows are the plan's, filled when the query runs. `AS alias (columns)`
  names a subquery's, a view's or a CTE's columns through `subquery_def`, copies a
  table-valued function's definition (`renamed`), and reads a table as `(SELECT * FROM
  t)`, its scope's `base` the table's for ALTER TABLE ... RENAME COLUMN.
- Compound queries combine the plans of their SELECTs (`compound`), left to right: UNION /
  INTERSECT / EXCEPT by `tuple_key` with the SELECTs' collations (`M.set_operation`; INTERSECT
  ALL and EXCEPT ALL counting the right side's keys), the result sorted as
  SQLite's temporary index gives it; ORDER BY resolves to result columns as
  `resolveCompoundOrderBy`.
- CTEs: a WITH clause is pushed on `session.ctes` while the query it belongs to is
  planned (`with_ctes`), so a FROM name without a database finds the innermost CTE of that
  name first (`searchWith`). A CTE is planned once per statement in the scope where it is
  defined, its plan and rows shared by every reference (`cte_plan`); while it is planned
  a reference to it is a circular one. A recursive CTE is a compound whose last SELECTs
  name it (`compound(..., rec)`, as `generateWithRecursiveQuery`): those SELECTs are
  planned with the CTE's name bound to a store holding one row, and the plan's `feed`
  takes rows from a queue (FIFO, or a heap by ORDER BY then arrival), runs the recursive
  SELECTs on each, and queues their rows (UNION: through a `tuple_key` set). A SELECT
  reading only such a plan (`lazy`), with nothing that sorts, groups, joins or removes rows,
  is one too, so an outer LIMIT ends a recursion without end (SQLite's co-routine).
- A plan gives its rows by `feed(take, max)`, one at a time until `take` returns true; `run(max)`
  is the list of them. `chain` is what they go through: DISTINCT, ORDER BY (`spill.sorter`; with a
  LIMIT the best rows only, sorted in when as many more have come), OFFSET and LIMIT. A query
  whose FROM is one subquery, view or CTE takes its rows from its `feed`, the list of `x IN
  (SELECT ...)` keeps the values only (`first_column`), and a `UNION ALL` feeds each SELECT's.
  Rows wanted twice are kept as before (`rows_of`): a CTE's with two references (`cte.uses`), and
  a subquery's in a query run for each row of another (`cx.correlated`) (`spec/feed_spec.lua`).
- Window functions: a call with OVER compiles to a read of the row's value in
  `cx.win.vals`, its arguments, PARTITION BY and ORDER BY to functions of the row
  (`window_call`, `compile_window`; windows equal as ASTs are one, as
  `sqlite3WindowCompare`). `run` keeps a copy of each row that would be emitted (after
  WHERE, GROUP BY, HAVING), `window.compute` sorts them once per window, from the last
  window to the first with a stable sort (so the first window's order is the rows'
  order, as SQLite's nested sorts give it), splits partitions and peer groups, finds each
  row's frame (ROWS by position, GROUPS by peer group, RANGE by a binary search for the
  value moved by the offset in the window's order) and computes the functions; then the
  rows are emitted in that order and DISTINCT, ORDER BY and LIMIT follow. An aggregate
  steps once through a frame that starts at the partition's first row and excludes
  nothing (taking `final` at each row: the built-ins' `final` leaves the state as it
  was); over a frame that slides it steps the rows entering and calls `inverse` on those
  leaving, with the arguments they were stepped with, taking `value` at each row
  (window.c xInverse / xValue); else, or when `inverse` gives nil (it cannot take a row
  out exactly: a `sum` with a REAL), it runs anew over the frame.
- A view is a FROM subquery made from its recorded text (`planner.view_query`, parsed once
  per definition and database name, its unqualified tables, but for its CTEs, put in the
  view's database as SQLite's `sqlite3FixSelect`; an attached database's view reads that
  database); `session.views_busy` catches a view reading itself, and it sees no CTE of
  the query reading it. `dbs:find` gives a view's definition without a store; writing one
  fails in the executor.
  A routine's body is put in its database the same way (`routine.definition`; not temp's).
- A materialized view is a table to everything that reads it (its store, its file, its
  indexes); `def.matview` holds its text and `populated`. Its query is planned as a view's
  (`planner.view_query`) at CREATE and REFRESH only; REFRESH empties the store as TRUNCATE
  does and inserts the rows anew, each step undone by the journal.
- CHECK constraints are compiled once per definition (`planner.checks`, a function of the
  new row) and run after NOT NULL, before the UNIQUE keys; `date('now')` and the like
  raise there through the function context's `not_pure` (`sqlite3NotPureFunc`).
- Generated columns (`columns.generated`, `generated_kind`) are compiled once per
  definition too (`planner.generated`: in their dependencies' order, a loop an error) and
  computed into the row after its values are stored, before `admit`; the row holds them
  like any column, so queries, indexes and CHECKs need nothing else. Storage leaves a
  VIRTUAL one out of the file (`column_names`, `sync`, `text`) and calls the load
  options' `fill` after reading (after a CST store's `orig` copies, so a STORED value
  edited by hand differs from `orig` and is written back at the next sync). ALTER's
  checks of texts (`texts_of`) include their expressions.
- Triggers (`trigger.lua`) are rows of `flatql.tables` (type `trigger`, the text kept).
  A statement looks up its table's (`trigger.of`, cached per definition while
  `Dbs:generation` stays; none costs one lookup) and puts the lists that fire on its
  writer (`w.tb`, `w.ta`; `w.rdb`, `w.rda` for REPLACE's deletes): BEFORE before
  `admit`, AFTER after the write, a DELETE with triggers row by row (`delete_rows`).
  `trigger.select` plans the ones it picks once per program (`alter.check_trigger`), so
  their errors come before any row is written, as SQLite compiles them with the
  statement. A write to a view runs its INSTEAD OF triggers per row
  (`executor.instead_of`: an INSERT's rows, or a SELECT of the view for UPDATE / DELETE).
  Firing sets `session.trigger` (the planner resolves `NEW.x` / `OLD.x` to
  `session.trig_frame`'s row) and a fresh `session.runs`, then runs each statement
  through the executor's own functions (`trigger.exec`), its statements' tables fixed to
  the trigger's database (`planner.fix_schema`). A trigger's statement writes with a
  writer of its own (the store's stays the outer statement's); `pos_of` heals a position
  map a trigger made stale, and `session.moved` follows a row a trigger replaced or
  deleted, so the outer statement updates the row as it is now or skips it.
  `RAISE(IGNORE)` is an error (`trigger.IGNORE`) caught where the trigger fired (under
  `pcall` only for a trigger that has one). Every 64 levels the next one runs in a
  coroutine (a new Lua stack: LuaJIT's holds some 700), so 1000 levels nest on every
  interpreter. ALTER TABLE plans triggers as they would fire (`alter.plan_trigger`) to
  rename in them and to check them after a change.
  The standard's form (`s.std`, from a body that is not a bare `BEGIN ... END`) comes last
  in `trigger.of`'s list, by `place` (`trigger.earlier`). The write paths fire both alike:
  `trigger.fire` runs SQLite's and the `BEFORE` ones at once, but notes an `AFTER` one's
  rows in the statement's frame, `session.trig_rows`. `run_insert`, `run_update`,
  `run_delete` and `run_merge` each run in a frame of their own (`trigger.statement`), so
  a foreign key's action adds to the frame of the statement that caused it, and a
  trigger's statement has its own; when the statement has written all, the frame's
  triggers run in order. A statement failing under FAIL leaves its frames to
  `trigger.finish_failed` (`M.run`). A trigger FOR EACH STATEMENT (`once`) is begun by each
  write path before its first row (`trigger.begin`: once in a frame, so an upsert, a MERGE
  and foreign keys' actions may each call it). `trigger.select` gives it for a row only when
  it has transition tables: then the frame keeps its rows, `trigger.transitions` makes
  relations of them, and the planner finds these as CTEs (`cte.transition`), under the
  table's own definition while ALTER renames.
- Foreign keys (`fkey.lua`, fkey.c) are rows of `flatql.constraints` (type `f`), on the
  child's definition as `def.fkeys`. `fkey.plan` gives a statement the links it owes,
  resolved once per definition while `Dbs:generation` stays (the parent's unique index,
  `foreign key mismatch` kept for the statements that need the link) and bound to the
  statement's stores; a table no key names costs one lookup. The writer's `w.fk` is
  called where a row goes and comes (`remove_row`, `update_row`, `add_row`,
  `delete_rows`): violations are counted, not raised, as SQLite's (`fkey.removing`
  before the row leaves, `fkey.added` after it is in; a parent row's children by a child
  index whose first columns are the key's, else by a scan), an immediate key's in
  `session.fk_stmt`, which `executor.run` checks when the statement ends (what FAIL keeps
  too), a deferred one's in `session.fk_deferred`, journaled, checked at COMMIT, which undoes
  and ends the transaction when it fails (`M.commit`; not SQLite's, 9075-2 4.18.2). A
  key's value is compared as the parent's column stores it (`T.coerce` to its affinity,
  then the parent index's key). The actions (`fkey.actions`, after the write, before
  AFTER triggers) delete or update the very rows the count saw, through `fkey.apply`
  (the executor's `delete_rows` and `update_values`, a level deeper by `trigger.nest`,
  so triggers and further keys follow); RESTRICT fails at once. `DROP TABLE` of a parent
  runs `delete_rows` over its rows first.
- Which constraint an error is about (`constraint.lua`): what raises it leaves what it
  knows in the error's `about` (the definition, the CHECK or the index), and `executor.run`
  makes the names (`catalog.constraints_of`) only when the statement fails, before its
  changes are undone. A foreign key is only counted, so `session.fk_counted` keeps the keys
  whose count rose in the transaction, and `fkey.violated` finds the one with an orphan row.
- A table's `CHECK` with a subquery (`assertion.lua`) is the statement's: `planner.checks`
  only notes the row in `session.checked`, and `executor.run` calls `assertion.check` after
  the keys' checks. `Dbs:touch` notes the stores written (`Dbs.written`). Each condition of the
  session's databases knows the tables it reads (`M.reads` walks its tree, its views' and
  its SQL functions'); one that reads a store written is computed over its table's rows, one
  whose own table alone was written over the rows noted. A domain's is computed at once
  for a value (`domain.check`), and over the domain's columns when what it reads was
  written (`domain.recheck`). An assertion has no rows of its own: its
  expression is computed once, or its name kept in `session.assertions_due` while it is
  deferred. The conditions and their plans are kept for a
  `Dbs:generation()`.
- `delete_rows` goes one row at a time, but a row of a table without triggers (and
  without RETURNING's subqueries) leaves only the indexes at once: it waits in `st.dead`
  (`databases.mark_dead`), its store in the statement's `session.pending`, and the first
  such DELETE of the statement takes them all out of their lists in one pass when it
  ends (`databases.settle`, in place, journaled), the cascades of its actions included.
  Whatever could read a table before then settles first: `trigger.fire` (each program
  runs with a `session.pending` of its own), the UPDATE of a SET NULL or SET DEFAULT
  (`fkey.apply`); `fkey.children` skips the dead rows; a failed statement forgets them
  (`databases.forget_dead`: the rows never left, the journal puts their keys back).
  So k rows of n cost k + n moves, not k × n.
- A table-valued function in FROM (`f(args)`, or a name no table has) is a scope whose
  def lists its columns, then its parameters as hidden columns (left out of `*` and
  NATURAL). `planner.table_functions` gives each its arguments: those written, then
  WHERE's `hidden = expr` terms, taken out of WHERE (whereexpr.c
  sqlite3WhereTabFuncArgs; `hidden IN (...)` calls it for each value), compiled over the
  FROM's row with `cx.used` noting the tables they read, and WHERE's comparisons of its
  columns as `ctx.constraints` (generate_series narrows by them; one reading another
  table function only when that is earlier and reads no table, and none reading a lateral
  subquery that reads one, so none waits for the other: `acyclic`). One that reads no table
  of the FROM is a subquery-like source filled when the query runs (a stream, so a
  LIMIT stops `generate_series(1)`); one that reads some is `sc.lateral`: `join.lua`
  joins it after them (`join_order` waits for them; in an outer join's FROM order it is
  moved after them unless a RIGHT JOIN or their LEFT JOIN forbids it) and makes its rows
  for each joined row, every condition checked on the joined row. A `pragma_<name>` the
  realm does not have is `executor.pragma_function`'s: the PRAGMA's columns and hidden
  `arg` / `schema` (from the `PRAGMAS` table, as pragma.c's pragmaVtab), its rows
  `run_pragma`'s, with the session as `ctx._session`. A `LATERAL (subquery)` is planned
  with this query's context as its outer one, so its names find the FROM terms before it
  (the scopes so far) by the outer queries' path (`colref` with `env`); the scopes it reads
  (`cx.used`) are its `sc.lateral.deps`, its rows `plan.run()` for each joined row
  (`for_row`). One that reads none is a FROM subquery as any. `json.each` walks the
  tree as json.c's cursor walks JSONB, the `id` of an element its JSONB offset computed
  from the payloads the tree keeps (`layout`).
- `CREATE TABLE ... AS SELECT` plans the query first, makes the columns of its names and
  types (`executor.as_select`), then inserts its rows; `SET (a, b) = (SELECT ...)` is a
  `select_column` per column sharing one subquery, run once per row.

DML changes the tables in memory and pushes an undo for each change on the session's
journal (`txn.lua`): a failed statement undoes back to where it began, a failed
`db:transaction(fn)` back to its beginning (a nested one is a savepoint). Nothing reaches
a file before COMMIT (milestones 6 and 7 add the files).

INSERT and UPDATE write each row through `admit` (insert.c
sqlite3GenerateConstraintChecks): NOT NULL, CHECK, then the UNIQUE indexes in SQLite's
order (`check_order`: REPLACE constraints last, an INTEGER PRIMARY KEY's own REPLACE after
every other), a failure resolved by the statement's algorithm, else by the constraint's
ON CONFLICT (`notnull_conflict` of `flatql.columns`, `on_conflict` of `flatql.indexes`),
else ABORT. REPLACE deletes the rows in the
way (each an undo of its own); an upsert's clause for the index turns a conflict into
DO NOTHING or an update of the row in the way, compiled over that row and `excluded.` side
by side (a second scope only a qualified name reaches). A row is written in steps each
whole (admit, then the write; REPLACE's deletes last of its checks), so FAIL keeps what
the statement did before the failure, its triggers' changes too (`executor.run` keeps the
statement on an error whose `resolve` is `fail`); ROLLBACK ends the transaction. When
REPLACE's deletes fired triggers, `recheck` admits the row once more under ABORT
(insert.c:2760), and an UPDATE's REPLACE for a UNIQUE index pins the store
(`st.pinned`): a trigger's write to it fails (SQLite's OP_CursorLock).

UPDATE ... FROM and an UPDATE's or DELETE's ORDER BY / LIMIT are SQLite's rewrite
(update.c updateFromSelect, delete.c sqlite3LimitWhere): `executor.picked` plans a SELECT
of the target's rowid (its INTEGER PRIMARY KEY, else its place) and, with FROM, the SET
values, over FROM's tables and the target (a FROM item `given` its def and rows, the
rowid a column no name reaches; joined after FROM's tables, which its ON clauses do not
see), with GROUP BY rowid when there is a LIMIT. The rows it gives are then changed as
any UPDATE's or DELETE's.

MERGE (`executor.merge_statement`, PostgreSQL's ExecMerge) reads its source first (`SELECT
*` of it, its columns `planner.subquery_def`'s), then plans a SELECT of the places of the
pairs: the target's rows and the source's, each `given` with its place in a column no name
reaches (`given.joined`: both seen by ON), joined INNER, LEFT, RIGHT or FULL by the
clauses' kinds. Its WHEN clauses are compiled over a pair's row (the target's columns,
then the source's: a second scope at an offset, as an upsert's `excluded`), the table a
clause may not read a `hidden` scope (`lookup_name`). Each pair's act goes through
`insert_values`, `update_values` (its values computed first, as `w.vals`) or `delete_loop`
with the writer set as that statement would set it; a target row acted on twice is an
error. `RETURNING` is `planner.returning_in` over both scopes, and `merge_action()` reads
the act from `cx.merge_state`.

A `RETURNING` clause is compiled against the target table (`planner.returning`) and
evaluated on each row as it is stored (DELETE: as it was); the statement returns `{
changes, names, rows }`, so `db:rows` and the CLI show it as a query. A subquery in it
runs again for each row (a fresh `session.runs` key), and DELETE then removes the rows one
at a time, so the subquery sees the table as SQLite's would.

```
db:exec(sql)  → parse → for each statement: mark ─► run ─┬─ ok    → release (kept)
                                                          └─ error → rollback to mark
db:transaction(fn)  depth+1, mark ─► fn(db) ─┬─ returns → release (kept at depth 0)
                                              └─ raises  → rollback to mark, raise again
BEGIN         depth+1, session.tx = { mark }      COMMIT / ROLLBACK: commit or roll back
SAVEPOINT x   session.savepoints += { x, mark }   ROLLBACK TO x: rollback to its mark
```

`BEGIN`, `COMMIT`, `ROLLBACK`, `SAVEPOINT`, `RELEASE`, `ROLLBACK TO` and `SET` are run by
`executor.CONTROL`, outside the per-statement mark. `session.savepoints` is a stack shared
with `db:transaction`, whose entry is a frame (`frame = true`): a name is looked up down to
the nearest frame, and `COMMIT` / `ROLLBACK` fail while one is open (vdbe.c
OP_Savepoint, OP_AutoCommit; a SAVEPOINT outside a transaction begins one that its
RELEASE commits). At a transaction's end `databases:finish()` drops its locks and what it
had pending (dirty stores, removals), which the undo does not track.

`init.lua` keeps parsed statements by SQL text (32, least recently used out), each with a
parameter box its binder reads at run time and a plan cache; `db:prepare` makes one such
entry of its own. `executor.run` reuses a SELECT's plan while `databases:generation()` is
unchanged: it moves when a store is dropped, read again or materialized, a definition is
derived again, at `USE` and at every catalog snapshot (DDL). So plans may hold stores and
indexes, but nothing computed from a parameter: parameters, `LIMIT` and `OFFSET` are read
when the plan runs, and `now` per statement.

The catalog is the rows of the system tables (`flatql.tables`, `columns`, `indexes`,
`index_columns`, `constraints`, and `settings` for the database's own settings;
`catalog.lua`); a table's definition is derived from them (and cached until the next
DDL), so DDL and the hand-edited `.flatql/*.json` of milestone 6 meet in one form. A
PRIMARY KEY or UNIQUE constraint is an index row (`origin` `pk` / `u`, type `hash`) and a
Lua table from the key of its columns to the row; NULLs are not indexed, so they never
clash.

An index of `CREATE INDEX` (`origin` `c`) lives in `index.lua`, one object per row of
`flatql.indexes`, in `st.idx` in `def.indexes`'s order, made by `databases.lua` when a
store gets its definition (`with_indexes`; one whose definition did not change is kept,
contents and all). `index.lua` is the core every index shares: the key of a row, the
partial index's WHERE, the rows' places and the UNIQUE constraint's map (`admit` checks
it, the newest first). The structure is the index type's (`index_types/<name>/init.lua`,
design 16.13), reached only through its callbacks (`build`, `insert`, `delete`, `lookup`;
an ordered one's `scan` and `flush`) with a `ctx` per index (`value`, `compare`, `key`,
`key_of`, `less`, `place`): the built-in `ordered` keeps a list of the rows sorted by key
and then by their place in the table, `hash` buckets of rows by key (a UNIQUE one only
the core's map), and an extension's (`trigram`) whatever it likes, its callbacks guarded
by the realm as a format's hooks are. The planner and joins ask the index's capabilities
(`ix.ordered`, `ix.eq`, the type's `operators`), never its structure. The place is a number per row
(`st.ord`, weak keys): appended rows number on, a row put between two (REPLACE's) takes
a number between theirs, an UPDATE's new row the old one's (`index.placed`,
`index.carry`), all renumbered when there is no room. So rows of one key come in the
table's order, whether a query finds them through an index or not. A list is sorted
lazily: writes record rows added and removed, and the next read applies them, a few by
binary search, many by one merge (an UPDATE of every row would otherwise move the list
once per row). A removed row stays in the list until removals are an eighth of it,
`scan` giving its range without them, so deletes and reads in turn (a CASCADE's) move
nothing each; before the rows are numbered again every write is applied (`flush(st)`:
a removed row has no number to be ordered by). An expression term or a partial index's
WHERE is compiled over the row (`planner.index_expr`, with SQLite's prohibitions); a row
the WHERE is false of is in none of the index's structures.

A query's access path is chosen when it is planned (`planner.access_plan`): WHERE's
AND-terms comparing a column or an expression with a value free of the query's tables
(`index_terms`) are matched to each index's terms, with its collation, a partial index
only when WHERE has each of its own WHERE's terms (`implied`; where.c
whereUsablePartialIndex, simplified); the best fit (`fit`: a whole key of a UNIQUE index,
then the most equal terms, then a range) gives, when the query runs, its rows put back in
the table's order (`index.table_order`, by their numbers). When ORDER BY is the index's
remaining terms in its direction or the reverse, it gives instead an iterator in the
index's order (`index.scan` binary-searches the bounds; `index.walk` goes backward a key
at a time, so ties stay in the table's order), the sort is dropped and LIMIT stops the
loop; min() / max() take the first row WHERE keeps from the right end. A one-term index
whose type serves an operator (`x LIKE v`, `GLOB`, `f(x, v)`) fits last, unless its
`cost` says a scan is as cheap; its rows are candidates the whole WHERE checks. SQLite's
cost model is not copied: no statistics, the rule is the fit's rank. Fits of the same
rank are all kept; when the query runs, each counts the rows it would give for that
run's values (`fit_count`: `index.count`, the type's `count`: a hash bucket's size, an
ordered list's bounds) and the fewest is read (a tie: the first). `ANALYZE` has nothing
to gather (`run_analyze` checks its name).

`ALTER TABLE` (`alter.lua`) changes the catalog's rows, the SQL texts that name the table
and the store in one statement, each with its undo in the journal. A rename edits text as
SQLite's renameColumnFunc does: each view (of the database and `temp`), CHECK, index
expression and partial WHERE is parsed (the parser keeps a name's tokens on its node:
`tok`, `ttok`, `ntok`) and planned while `session.renaming` hears from the planner each
name it resolves (`lookup_name`, FROM, `t.*`); the tokens resolved to the table (or the
column), and of that text's own tree, are replaced from the end, quoted when they were.
Routines' bodies are such texts for a rename only (`texts_of`), planned statement by
statement; a procedure's statement that did not plan before may still not. The hooks `using`
(join.lua) and `param` (a parameter the new name would hide) are the rename's alone.
Then every text is planned again, a failure failing the statement. The data moves by
`storage.altered`: a new store over a copy of the document, edited by the format's
`alter` hook (a key renamed in every record, a CSV header written again), the rows
remapped to it (`ADD COLUMN`'s rows take its DEFAULT, `DROP COLUMN`'s lose a column and
the columns after it renumber in the catalog), so changes not yet written go out at the
commit as any; the old store is the undo. `RENAME TO` puts the new store under the new
name (`Dbs:rename_store`): its file is written at the new path and the old one removed in
the same commit.

## Values

At run time a SQL value is a Lua value, told apart by type and metatable
(`types.lua`; SQLite's `Mem` flags, `vdbeInt.h`):

| Lua value | SQL type |
|---|---|
| `flatql.NULL` (a sentinel) | NULL |
| `number` | INTEGER (always an integer, \|n\| ≤ 2⁵³−1) |
| `{ n = x }` with REAL_MT | REAL (`1.0` included) |
| `{ c = n, e = scale }`, or `{ b = limbs, e = scale }`, with DECIMAL_MT | DECIMAL: n × 10^−scale, \|n\| ≤ 2⁵³−1, else limbs (`numeric.lua`) |
| `{ c = n, x = exponent, p = 16 or 34 }`, or `{ a = limbs, neg, x, p }`, with DECFLOAT_MT | DECFLOAT(p): n × 10^x (`decfloat.lua`) |
| `{ n = cardinality, [1..n], t = type name, hole }` with ARRAY_MT | an array (`array.lua`); `hole`: it has a NULL element |
| the same with MULTISET_MT | a multiset (`multiset.lua`) |
| `{ n = degree, [1..n], ty = row type, hole }` with ROW_MT | a row (`rowvalue.lua`); `hole`: it has a NULL field |
| `string` | TEXT (valid UTF-8 at every entry point) |
| `{ s = bytes }` with BLOB_MT | BLOB |
| `boolean` | BOOLEAN (acts as 1 / 0 in arithmetic and comparison) |
| `{ s = text }` with JSON_MT | JSON (its text as written; its tree parsed when needed) |
| `{ s = text }` or `{ doc = tree }` with XML_MT, `raw` when it comes from a file | XML (`xmlvalue.lua`): each made of the other when asked for |
| `{ k = kind, s = text, d, us, m, zone }` with DATETIME_MT | DATE, TIME, TIMETZ, TIMESTAMP, TIMESTAMPTZ, INTERVAL (`datetime.lua`: days, microseconds, months as integers; `s` PostgreSQL's text) |

- Arithmetic follows `vdbe.c` (`OP_Add` … `OP_Remainder`): integer results past 2⁵³
  become decimals, `%` of REALs truncates both sides first; but division by zero is an error,
  the standard's, as are a math function's argument outside its domain and a `CAST`'s text
  that is no number. So a constant part that fails is not folded (planner `fold`): it fails
  when a row asks for it; and `coalesce` computes its arguments one by one (`lazy`).
- Values are bounded, computations exact: INTEGER stops at ±(2⁵³−1), but where an
  operation needs the integer value of something larger (`%` of `1e300`, of the text
  `'12345678901234567890'`), it takes the mathematical one (`bigint`, 24-bit limbs),
  where SQLite saturates at 2⁶³−1.
- Decimals (`numeric.lua`): exact, of any size; the small form is plain arithmetic on a
  double's integers, about a REAL's cost, and what passes 2⁵³ goes to `decimal.lua`'s limbs
  (SQL/JSON's), with PostgreSQL's scales for a quotient (`select_div_scale`; a divisor below
  9·10⁸ divides seven digits a step, `short_div`). The text `s` and the nearest double `n`
  are made when first asked for, by the metatable's `__index`. `round`, `trunc`, `ceil`,
  `floor`, `abs`, `mod` and `width_bucket` of decimals, `EXTRACT`'s fractions and JSON's
  numbers with a point are decimals too.
  With a REAL the arithmetic and the comparison are a REAL's; a constant compared with a REAL
  column is converted once, when planned (`typed_const`). `limit_of` rounds to a
  `DECIMAL(p, s)` and checks it; loose (a file's value) only pads it to s.
- DECFLOATs (`decfloat.lua`): IEEE 754's decimal64 and decimal128 by precision, exponents and
  the exponent of a result, but halves away from zero and no NaN, infinity or -0. The small form
  is a double's integer, whose results of up to 16 digits need no rounding; the rest are
  `decimal.lua`'s limbs. With a REAL the arithmetic is a DECFLOAT's, the REAL the shortest
  number that gives it back (`numeric.shortest`: its text may have more digits);
  `spec/decfloat_spec.lua` has results of Python's `decimal`.
- Arrays (`array.lua`): a value has its elements' type by name, so that text beside it and what is
  made of it are read as that; the planner knows an expression's array type by
  `overload.type_of`. An array with a NULL element (`hole`) has a key, for `DISTINCT` and
  `UNIQUE`, but equals nothing (`T.equals_none`): `=` looked up by key leaves it out. `[...]` is
  one token, SQLite's name; where a subscript or `ARRAY`'s list may stand the parser reads what
  is in it (`bracketed`), and `subscripted` decides between an element and an alias.
- Rows (`rowvalue.lua`): `ty` is `T.row_type`'s, one table for each type's name, with the fields'
  names and types. A written row stays its items (`vector_items`) in a comparison and becomes a
  value elsewhere; beside a row's expression `row_sides` takes both apart into fields, so that each
  pair has its own affinity and collation. Rows are a join's hash key only with the same field types
  (`sqlrow.alike`). `t.a.x` is a column first, then a field: `resolve_column` marks its node
  (`member`), which `same_expr` compares as `(a).x`, never as a column `x`; so too a JSON member.
- Multisets (`multiset.lua`): elements are matched by their keys, in linear time (dates and times
  also as they compare); a multiset's key is its elements' keys sorted, so that a hash join finds
  the equal ones. A NULL element is a partner for anything left without one: `=` is then unknown.
  `T.compare` gives 0 for the same ones and else no order: what orders or groups refuses them
  when it is planned (planner `groupable`, for a query's columns `groupable_columns`) or declared
  (`T.groupable`, `index.groupable`). These look at types only once a multiset was named or made
  (`T.multisets`). A file is written again when the text of a multiset is another, not only when
  the multisets differ (storage `same`).
- XML (`xmlvalue.lua`): a text's tree is made when a function asks for it, and kept for the texts
  used last, not in the value: a table read into memory would hold them all. `T.coerce` takes any
  text of a file (`raw`); `limit_of` reads it when it is stored, `T.cast` always. Nothing compares
  the values: `compare_affinity`, `groupable` and `index.groupable` refuse them when a statement is
  planned (`T.has_xml`, once `T.xml` says that a type XML was met), `T.compare` and `T.key` at the
  latest; storage's `same` compares their texts.
- XQuery (`xqueryrun.lua`): a sequence is a list of trees' nodes and atomic values, never changed
  once made: functions may return their argument. Nodes have no number of their own: a tree is
  numbered, in a table keyed weakly by its root, when an order is first asked for (`<<`, `union`,
  a step from several nodes). Values passed `BY VALUE` are copied only where the expression could
  tell (`identity`, xquery.lua) or a node has a parent; what an expression gives `BY REF` may have
  one, what a column stores has none (`xmlvalue.alone`).
- One formatter for REAL (`format_real`): SQLite's rules for `%!.17g` (at most 17
  significant digits, fewer when they round-trip, `.0` kept, when to use an exponent) with
  correctly rounded digits, where SQLite rounds its own approximate ones: about 1.6% of
  values end one digit apart from SQLite's, flatql's always the closer to the exact value.
  CAST, the CLI and every file format use it; `tostring` is never used.
- `types.key(v)` normalizes a value for hashing (`1`, `1.0` and `true` share a key). A decimal
  or DECFLOAT that is the shortest number giving a REAL has that double (any of at most 15 digits is
  one, and no two such share one), another its own digits; beside a REAL column the other side
  is made a REAL first (the planner's affinity `real`, `types.real_affinity`), so that a lookup
  finds what a comparison does.
- JSON (`jsonvalue.lua`, design 13.11): one type, `JSONB` an alias, PostgreSQL's ideas
  on SQLite's functions. The text is kept (so files are written back as they were); SQL
  sees a tree and compares, groups and sorts as jsonb does (key order and duplicates
  ignored, numbers exact at any size, null < string < number < boolean < array <
  object); text compared with or stored into a JSON column is read as JSON first (JSON
  affinity); a Lua table parameter is JSON, a JSON result is its text.
- JSON functions (`json.lua`, design 13.11): `json.c` (3.55) ported over a tree of nodes
  (`{t, ...}` with `json.c`'s node types, JSON5 literals kept as written) in place of
  JSONB: the parser, path lookup and edits, minified and pretty output, RFC 7396 merge.
  A parsed argument is cached on the JSON value and in a 4-entry cache of texts, as
  `json.c`'s `jsonParseCached`. `->` and `->>` compile to `json.arrow`; descriptors with
  `affinity = "json"` make their results compare as JSON.
- Dates and times (`datetime.lua`, PostgreSQL's date.c, timestamp.c, datetime.c): a value keeps
  PostgreSQL's text in `s`, so `totext` and the text paths need nothing more (a timestamptz's is
  made when asked for, in the session's zone); its fields are integers (day numbers from 1970,
  microseconds of the day, months), so calendar arithmetic is exact. date, timestamp and
  timestamptz share one comparison class (one time line), time, timetz and interval have their own;
  `types.store` (what a column stores: `coerce`, then the type's parameters by `fit_of`:
  `TIME(p)`, `INTERVAL DAY(3) TO SECOND(3)`: `datetime.qualifier_of` and `qualified`), `cast`
  and `arith` hand these values to `datetime.lua`. A comparison affinity per type (`date`, ...,
  planner `AFFINITY`) reads text beside one as its type, and `types.beside` text beside a value
  of no declared type (a function's); a lookup by key that would miss such rows (`index.misses`,
  a hash join's `mixed`) compares row by row instead; files hold PostgreSQL's JSON text
  (`datetime.xsd`, from `storage.encoding`).
- The session's time zone (`SET TIME ZONE`, `session.east`): `executor.run` puts it in
  `types.east` for the statement and takes it away after, giving the result's timestamptz
  values their text (`datetime.shown`). Outside a statement, and in `types.in_utc` (reading
  files, generated columns, an index's expressions), it is 0. A change makes the plans anew
  (`dbs.gen`); constants of a CHECK or a DEFAULT are kept with the zone they are of. In another
  zone than UTC a timestamptz equals the timestamp of its local time, so `types.beside` makes the
  two alike before they are compared, a lookup by key compares row by row (`index.misses`,
  `mixed`), and an index with an expression of the zone is not used (`planner.other_zone`).
- String functions are ported byte loop by byte loop from `func.c`, so they agree with
  SQLite even on invalid UTF-8.

## Functions and collations

The realm (`realm.lua`) finds functions, aggregates and collations by lowercase name. Each
is a descriptor table in a file of its own, named by the file (design 16.12): the built-in
ones in `lua/flatql/{functions,aggregates,collations}/`, an extension's in the same
directories of its own tree (phase 2).

```
f(a, b) in a query
  realm:find_function("f", 2) ── aggregates/f.lua takes 2? ──► "aggregate", init/step/final
                               └─ functions/f.lua takes 2?  ──► "scalar", fn
                               └─ neither: "wrong number of arguments" / "no such function"
realm.call(d, ctx, args, n)    returns_null_on_null → NULL without calling fn
                               an extension's fn: pcall, errors as "f: message", the result
                               read as a bound parameter (13.7); built-ins return values
```

- An aggregate is `init`, then `step` once per row returning the new state, then `final`;
  `min` / `max` also say whether the row was chosen, for bare columns (`select.c`
  `updateAccumulator`: a bare column is of the group's first row unless a `min` / `max`
  chose another). `FILTER` is applied by the planner before `step`.
  `DISTINCT` arguments are removed by the executor, not by the aggregate.
- `sum` adds integers exactly in any order (big × 2⁵³ + a remainder), an INTEGER within
  ±(2⁵³−1) and a decimal past it (SQLite raises `integer overflow` at 2⁶³), and
  decimals beside them, of the largest scale in the frame; `avg` is that over the count;
  `round` rounds the exact binary value, halfway away from zero, as SQLite 3.54 does.
- A collation has `compare` and `key`; `key` (equal exactly when `compare` gives 0) is what
  GROUP BY, DISTINCT and hash indexes hash. BINARY (UCS_BASIC and "C" are others of its order),
  NOCASE (ASCII only) and RTRIM. A CHAR(n) column without one gets `type:char` when the catalog
  reads it: RTRIM's, but no index row or CREATE text has it, and it wins over a VARCHAR column's
  BINARY. One of CREATE COLLATION's is another's order, `pad:` before it when it is of PAD
  SPACE (`collation.padded`); a column's and an index's definition has the order (`collation`,
  `colls`), the name as written (`coll_name`, `coll_names`) and its row (`coll_row`, `coll_rows`).
- Lengths and ranges are `types.lua`'s `limit_of`, cached by type name: `store` (a written
  value: an error), `cast` (cut) and loose (a file's or a foreign table's value: as it is).
- `pattern.lua` is SQLite's `patternCompare` for LIKE (case-sensitive, `ESCAPE`) and
  GLOB (`*`, `?`, `[...]`), and SIMILAR TO's matcher: the pattern parsed as PostgreSQL's
  `similar_escape` reads it (up to three parts between escape-double-quotes, each its own
  `|`), compiled to a Thompson NFA (`{m,n}` as copies, at most 255) and run over the
  text's code points with a set of states, so no pattern backtracks; compiled patterns
  are kept (256). SUBSTRING ... SIMILAR runs the first part forwards and the last and middle
  ones backwards (of the reversed patterns): the first place all three allow is the
  shortest first part; then the middle forwards from there, to its longest.
- `regex.lua` is the standard's regular expressions (XQuery's): a pattern is parsed to a tree
  and compiled to an NFA whose splits are in order of preference, run with a list of threads
  in that order (Pike's machine), each with its groups' places. So it gives what a
  backtracking matcher would, in linear time. A pattern with a back-reference is run by
  backtracking, with a limit of steps. A text every match begins with is looked for with
  `string.find` first. Compiled patterns are kept (256). `LIKE_REGEX` keeps its row's before.
- `unicode.lua` has Unicode's categories, blocks and case mappings as short strings, decoded
  at first use (33 KB of source, about 2 ms and 1 MB). `scripts/unicode.lua` writes
  them from the files pinned in `scripts/pins.sh`, by hand; no build step needs those.
  regex.lua uses it, and `upper()` and `lower()` (the full mappings, a final sigma's rule
  included, as PostgreSQL's `pg_unicode_fast`; ASCII text does not load them): names
  and `NOCASE` are ASCII, as SQLite's.
- `normalize.lua` has the decompositions, combining classes and composition exclusions the same
  way (46 KB of source, about 6 ms and 1 MB at first use), written by the same script. Text
  without a character from U+0300 on is in NFC and does not load them. Hangul is computed.
- `printf.lua` is SQLite's `sqlite3_str_vappendf` as SQL calls it (`printf`, `format`,
  `quote`). Its floating-point digits come from the double's exact decimal value
  (`bigint.decimal`), rounded halfway away from zero to at most 16 digits (20 with `!`),
  where SQLite rounds an 18-digit approximation (`sqlite3FpDecode`). A decimal gives its own
  digits, with no limit; `%d` and `%x` of one beyond ±(2⁵³−1) work on its 64 bits (`halves`).
- `date.lua` is SQLite's `date.c` (3.55, with its fixes after the pinned 3.54.1): a
  DateTime table with the C struct's fields, C's integer arithmetic. `'now'` is the
  statement's time: `executor.run` forgets `session.now`, the first date function of the
  statement reads `session.clock` (the `clock` option, else `date.clock`).
- `mathfn.lua` holds what the math functions share (func.c `SQLITE_ENABLE_MATH_FUNCTIONS`:
  `ceilingFunc`, `logFunc`, `math1Func`, `math2Func`): an argument that
  `sqlite3_value_numeric_type` makes a number, a NaN result as an error. The C library's
  function where Lua has one; `acosh`, `asinh`, `atanh` (and `sinh`, `cosh`, `tanh` on a
  Lua 5.3 / 5.4 without `LUA_COMPAT_MATHLIB`) computed, within a few ulps. `log(B, X)`
  follows SQLite trunk (3cf93639e3: a base between 0 and 1).
- `aggregates/percentile.lua` is func.c's percentile family (`SQLITE_ENABLE_PERCENTILE`):
  its `acc` keeps the Ys as doubles, sorted when a result or an `inverse` needs them, then
  kept so (a binary search for each row); `median` and `percentile_cont`
  are descriptors over it. The parser turns `f(P) WITHIN GROUP (ORDER BY y)` into
  `f(y, P)` for these four (`SQLITE_ENABLE_ORDERED_SET_AGGREGATES`, `SQLITE_SELFORDER1`),
  `DESC` as `ctx.opts.desc`. `aggregates/percentile_disc.lua` is the standard's (the first
  value whose `CUME_DIST` is not below P, computed with P as a decimal), not SQLite's lower
  neighbour: it keeps the Ys as they are, in `T.compare`'s order, and gives one of them.
- `changes()`, `total_changes()`, `last_insert_rowid()` read the session's `n_changes`,
  `n_total`, `last_rowid` (`ctx.connection`, given to a descriptor with `connection`;
  `db:changes()` ...). `executor.lua`'s `counted` sets them when an `INSERT`, `UPDATE` or
  `DELETE` ends (`M.run`, a trigger's statement, a foreign key's action: sqlite3VdbeHalt,
  OP_ResetCount); `insert_values` sets `last_rowid`; `trigger.fire` and `trigger.nest` put
  `n_changes` and `last_rowid` back when a firing ends (VdbeFrame).
- `iif` / `if` are not functions: the planner compiles them as `CASE`, so only the chosen
  branch is computed (SQLite's `INLINEFUNC_iif`).
- `spec/golden/sqlite/{functions,aggregates,pattern}.tsv` hold SQLite's results for each
  case (`make golden`); the specs compare every one.

## Storage and CST

```
file text ──codec.parse──► CST (document → records → fields; every token, its leading
    ▲                          whitespace and comments, its trailing comment)
    │                                    │ value view
    │                                    ▼
    │                      storage: rows and columns (13.8: numbers built by a callback)
    │                                    │ changes of the transaction
    │                                    ▼
    └────serialize◄──── CST edited in place: a value token replaced, a missing key added,
                        a record removed with its comments, a record appended
```

A workbook (`.xlsx`) is a ZIP archive of XML parts. Its format's descriptor has `container = true`:
the file is a database, a place in `Dbs.dirs` with `book` instead of files (`workbook.lua`), read at
its first use. The stores of its sheets share its text and stamp (`Dbs.books`), so a change of the
file renews them together. A unit of one file has one table when `unit.table` says so; a workbook's
has none. `codec/zip.lua` reads the directory and writes the archive again with some
entries changed, the others' compressed bytes as they were; `codec/deflate.lua` is DEFLATE and
CRC-32 in arithmetic, as Lua 5.1 has no bitwise operators. `codec/xlsx/book.lua` finds the
sheets, the shared strings and the styles; `sheet.lua` makes the table of a sheet: its first row
with a value names the columns, or an Excel table on it says where they are. A date is a number
whose cell has a date's format (`styles.lua`); a formula's value is the one Excel saved. The
parts are read as text (`xml.lua`), never as trees.

A sheet's tree (`rows.lua`) has cst.lua's shape, a record a `<row>`, a value its whole `<c>`:
storage syncs it as any other. Its text is a part, not the file: `plan_of` gives the stores of one
workbook that changed to `workbook.text`, one write with one text expected on disk, so two sheets
changed by two processes are a conflict as one file is. New text is written in its cell, the
shared strings stay as they are; a number format that is needed is added at the end of the styles.

Rows that go, or come in above an Excel table's total, are operations of the commit: `rows.lua`
gives the rows below their new numbers, once for all of them (`settle`), and `shift.lua` changes
whatever in the workbook names a cell of the sheet. `formula.lua` reads a formula only as far as
its references; `map` says what a list of operations makes of a row or an area. Formulas that cells
share are written out in each first. A sheet whose formulas were changed so is read again by its
other tables' next use (`workbook.committed`). Rows that may not go are refused by the statement
(`storage.guard_delete`), before anything is changed.

A sheet's own schema is in the notes of its header cells, as SQL. The format's decode gives them as
`schema = { notes, columns }`, where a JSON file gives its members; `tableschema.describe` hands
them to `noteschema.lua`, which puts them together as one `CREATE TABLE` for the parser and takes
the definition from a catalog of its own (`tableschema.define`, the back half of both). To write
them it says each column's note from the definition, compares it with what the note there means,
and changes those that differ (`workbook.note`; `codec/xlsx/notes.lua` writes the text and its box,
a VML shape). What does not parse is the reader's note and stays.

DDL changes a list, `entry.view`: the sheets there are to be, `{ name, sheet }` each. A statement
puts another list in its place, its undo the one before; a new sheet is an object without a part
(`book.sheet`), its tree made by `rows.new`. At the commit `codec/xlsx/package.lua` makes the
workbook as the list says: parts, relationships and content types of new sheets, those only a
dropped one reaches taken out, `<sheets>` and what counts by its order. `shift.names` puts the new
names of sheets and of Excel tables' columns into every formula. Columns that move are operations
as rows are (`doc.cops`), and `rows.retype` gives a column's cells their new type's format.

`VACUUM` has another hook, `tidy`: the store's document is copied, its blank rows taken out as
DELETE's are, and the commit puts every cell's text into the shared strings (`Book:share`). A copy
(`workbook.copy`, VACUUM INTO) is made of the bytes on disk, or of new documents a sheet a table.

A table that is only read needs no CST: `databases` loads it with `storage.load_fast`
(the codec's `decode`, values only: a tenth of the memory, half the time) and marks the
store `lazy`. The executor's first write to it (`writable`) calls `databases:materialize`:
the source text, kept with the store, is parsed again with its CST, the rows replaced by
the CST's (equal values) and the indexes rebuilt. An error found by the fast path is
found again by `storage.load`, which says where.

`cache_size` (design 14.6; an open option, `PRAGMA [db.]cache_size`, KiB, per unit) bounds
the stores a unit keeps. A store's weight is estimated, never measured: its source's
bytes times a per-format multiple for the values, another for the CST
(`databases.CACHE_MULTIPLIERS`, measured once on 10k-row files). Each lookup stamps the
store with a tick; `Dbs:shrink` runs after a store is loaded, at a transaction's end and
on the PRAGMA, and while the estimate is over, takes the least recently used stores that
are evictable (from a file, not dirty, not new or altered, not in `reads`: what the
transaction read stays, so a REPEATABLE READ snapshot never changes): first their CST
goes (`doc`, `recof`, `orig` dropped, the store `lazy` again, so `materialize` parses the
source at the next write), then the stores themselves (read again at the next lookup).

<a id="temporary-files"></a>
**Temporary files** (`spill.lua`, design 14.8). `work_mem` (an open option, a `PRAGMA`, KiB, of
the handle; 16 MB, 0: no limit) bounds the rows a statement keeps:

- `session.mem` is the statement's account (`spill.account`): the limit, the bytes its operations
  keep by an estimate (`spill.size`), its open files. `executor` `M.run` begins each statement
  without one, gives an outer statement its own back and closes the files, also after an error.
- The operation that passes the limit writes, unless it holds less than an eighth of it (many
  small files would be slower and free little). `spill.sorter` (ORDER BY) writes what it has as a
  sorted run and goes on; the runs are merged 16 at a time, equal rows in the order they came, as
  SQLite's `vdbesort.c`. `spill.list` (a SELECT's result) writes its rows as they come.
- Groups beyond the limit (planner `feed`): those made go on taking their rows, the rows of new
  ones go to a sorter, behind their GROUP BY values. After the last row these come group by group
  (`M.peers`) and are merged with the sorted list of the others. An aggregate's state, an
  extension's say, is never written, and each group takes its rows in the order they were read.
  They are compared by `types.compare_keys`, which finds only values of one key equal; `compare`
  has 2^53 as a REAL equal to two decimals that differ, so it cannot bring equal ones together.
- An aggregate's DISTINCT (`M.distinct_values`): a set a group; without room, new values go to one
  sorter an aggregate, by group number and value, and `settle` steps the first of each, in the
  order they came (`count`: in any), before the groups are given.
- Window functions (`windowparts.lua`): the rows go to a sorter by PARTITION BY and ORDER BY
  values, each a record with room for its functions' values, for each window in `window.compute`'s
  order. A partition of less than half the limit is given to `window.partition`, as in memory. A
  larger one goes through stages, each giving some functions their values and the records on:
  `slide` (blocks with the rows their ROWS frames reach), `partition` and `peers` (records wait in
  a sorter for the last row, or peer), `row`, `lead`. `stage_of` says which; one function without
  a stage has the partition in memory.
- DISTINCT (`M.distinct`) likewise: the rows with values that have no room are sorted by them, and
  the first of each then by when it came. UNION, INTERSECT and EXCEPT (`M.set_operation`) give
  their rows sorted by all columns: from the lists in memory, or from one sorter with both sides'
  rows, the right side's before the left's that are equal to them. Each is a feed of the feeds of
  its sides.
- A join's step (`join.lua` `held`) whose streamed table has no room goes on in parts
  (`partjoin.lua`, `spill.parts`): the table's rows by a hash of the key (`part_of`), the rows of
  the steps before too, each with its place. When the last of these has come (`finish`) one part
  of the table at a time is held and looked up; the joined rows carry both places, and the parts
  are merged by them, so their order is that of the join in memory. A key that may equal one with
  another hash (text beside a date, `mixed`) is compared with every row. Without an `=`,
  partitioned (`PARTITION BY`) or from an index, nothing changes.
- An `IN (SELECT ...)` that AND joins to a WHERE (`semijoin.lua`): `semi_terms` finds them,
  `in_select` makes each a `semi`, whose `values` are a list, or parts on disk (`late`). A late
  one says yes to each row; `semijoin.filter`, between FROM and the rest of the query, keeps the
  rows the WHERE lets through, by the same hash, and looks them up part by part. A row whose WHERE
  raised an error is kept with the rest, and the WHERE is computed again with the IN's answer.
- A result is written only for who takes its rows one at a time: `db:rows`, `stmt:rows` and the
  command line pass `reading` to `executor.program` and may get the result's `more`, an iterator,
  instead of `rows`. The statement has ended by then; the file is closed after the last row, or
  when collected.
- On LuaJIT a chunk is gathered in a `string.buffer`, on Lua 5.4 a row of numbers and texts is
  packed in one call (`string.pack`); otherwise a string is made for each value.
- A value is written as a letter and its text, exactly (`spill.put`); a boxed value (REAL, BLOB,
  JSON, DECIMAL, DECFLOAT, date and time) as its fields. An array, a row, XML or a structured
  value cannot be: the operation keeps in memory what it has from there on. So it does when no
  file can be made.
- `fs.tempfile` takes the first directory that works of `FLATQL_TMPDIR`, `TMPDIR` (Windows: `TMP`,
  `TEMP`) and the system's own (`/tmp`, `GetTempPath`). The file is made for the user only (0600)
  and removed at once; Windows deletes it when it is closed. lfs and stdlib have C's `tmpfile()`,
  which reads no variable. A write that fails is an `IOERR` (`spec/spill_spec.lua`).

A file of `stream_size` bytes or more (design 14.7; an open option, a `PRAGMA`, per unit; 8 MB) is
not loaded for a query that only scans it (`storage/stream.lua`):

- `databases` `streamed` gives it a store without rows. Its metatable loads the table whole
  (`whole`) when anything asks for `rows`, `idx` or the CST, so code that knows nothing of streams
  works on it as on any store. Who does know asks `planner.scanned(session, scope)` for an iterator
  (a SELECT of one table, `join.lua`'s first table) and `join.held` for a table that is looked up:
  an array for each column used, for the statement. `colref` notes the columns used
  (`scope.columns`); only those are converted.
- A file is cut into blocks where a record ends (`FORMS`, by format) and each block is given to the
  format's `decode` as a small file of its own. A cut at a wrong place leaves a text or a bracket
  open, which `decode` refuses.
- The first time, `Stream:survey` reads it from end to end: types of an undeclared table, every
  value, the `UNIQUE` keys, the number of rows (join orders are so the same as in memory). Anything
  wrong or unusual there and the table is loaded, which raises what there is to raise, with its
  place. So a stream never has to stop half way for what the file says.
- What was read once is not checked again: `ctx.checked` (UTF-8) and `ctx.wanted` (the columns used,
  `"integer"` for an INTEGER one) let a codec pass over the rest. `ctx.integers`, for every read of
  storage's, takes short integers from the bytes (`txt.digits`) and not through a string.
- The arrays and the hash of a streamed table are let go at the statement's end by a function in
  `session.hashed`, for LuaJIT's compiled code keeps the closures that use them.
- `stream.shape` has the table's indexes, compiled and not filled: `access_of` and `join.lua`
  `indexes` ask them whether an index would answer; then the table is loaded. A scope's second scan
  in one statement loads it too.
- The file is open to the transaction's end (`Dbs.files`): a commit puts another in its place and
  leaves it as it is. Each block read is followed by a `stat`: the same inode with another size or
  time is a change in place, `BUSY_SNAPSHOT`. When a DDL changes the definition, the new store goes
  on with the open file.

- `serialize(parse(text)) == text` for every valid input: what SQL did not change keeps
  its bytes (layout, comments, key order, number spelling, quoting, BOM, line endings).
- A value set to what it was is not touched; a key missing in a record stays missing.
- New content (appended records, new files) uses the canonical form: JSON one record per
  line, YAML block style, CSV quoted only when needed; new CSV files use CRLF.
- Read-only queries use a fast value-only decode; the CST is built only for files a
  transaction writes, and kept after the commit.
- A format is `cst` (as above), `rewrite` (re-encoded whole on every commit) or
  `readonly`; json, csv and yaml are `cst` and are written as formats like any other.
- `VACUUM` (`vacuum.lua`, `storage.vacuumed`) rewrites a file in the canonical form: the rows
  appended to an empty document as INSERT appends them; the format's optional `vacuum` hook
  gives that document the old one's line ending, BOM and comments (a record's on lines
  above it). `VACUUM INTO` writes such a copy of a database, metadata included.

The generic CST (`codec/cst.lua`) and its edits:

```
document  head · record · record · … · tail       head "[", the CSV header line; tail "\n]"
record    lead · parts · sep · trail               lead: whitespace, comments before it
          parts: text and fields                   sep: "," (JSON), the line end (CSV)
field     parts: key, ":", …, value                trail: comments after it on its line
value     text (the literal), kind, data           replaced whole by set_value
```

- `delete`: the record, the comments right before it (after the lead's last blank line),
  its trail and its separator; a record that was last without a separator takes the
  separator off the record now last (no trailing comma or final newline appears).
- `append` and `add_field` ask the format: `prepare_append` (the record now last gets its
  comma, a file without a final line break gets one only where needed, `[]` makes way),
  `new_record` (one line, indented as the record before it; YAML block style),
  `new_field` (on the record's line, or a line of its own indented as its last field;
  after a trailing comma).
- One scanner per codec builds either the CST or the values only (`parse` / `decode`). At its
  end it lets go of the text, the lines and the lists its inner functions share: LuaJIT's
  compiled code holds those functions, so a large file's would stay (`codec_memory_spec`);
  errors are `CORRUPT` with the file, line and column. Input must be UTF-8: a UTF-16 byte
  order mark or invalid bytes (a GBK file) are refused with a hint.
- YAML's and CSV's `decode` read plain records without the scanner's table for each line or
  field (`quick`, `quick_items`): a YAML record like the first in its indentation with a field
  a line, a CSV record without doubled quotes. Any other record is read by the scanner,
  alone; at what may be an error the YAML scanner reads the whole text, so what is accepted
  and every message are its own (`spec/codec/quick_spec.lua` compares them on random texts).
- JSON: RFC 8259 plus comments and trailing commas (JSONC); a table is an array of
  objects, a key appears once in a record; other JSON parses but is no table; nesting
  stops at 512; a nested value is a JSON value, written spaced (`{"a": [1, 2]}`) when
  SQL changes it.
- A JSON object or YAML mapping with `$schema` and `rows` is a table too: what is around the
  records is the document's head and tail, so the edits are the same; the other keys are
  given as a tree (`schema`, of the document and of `decode`). `tableschema.lua` maps it to a
  definition and back: an undeclared table's comes from it (`databases.lua` `describe`,
  `storage`'s `opts.describe`), through a catalog of its own so that `Catalog:add_table` and
  `Catalog:def` make it as any other (`def.described`, `def.comments`); a column with `infer`
  has its type from the values. A store whose schema is in another file is read again when
  that file changes (`load_opts.schema_file`).
- The other way: `plan_of` calls `describe_files`, the one place that writes schemas. The rows of
  the system tables that changed (`storage.changes`) say which tables to look at, so no DDL
  statement knows of files' schemas; `tableschema.members` merges the definition into what
  the file has, and the format's `describe` changes only the members that differ, in the text
  around the records: a store read for its values only is written from its source, without a
  CST. `storage.empty` gets `itself` for tables, not for `.flatql/`'s files.
- CSV: RFC 4180 with any one-character delimiter (`WITH (delimiter = ';')`); an unquoted
  empty field is NULL, `""` empty text; a quote inside an unquoted field is an error;
  blank lines at the end are kept as they are.
- YAML: a sequence of block or one-line flow mappings; plain, quoted and `|` block
  scalars; nested block mappings and sequences and one-line flow collections, read as
  JSON trees (design 13.11) and rewritten in their style; the 1.2 core schema; new
  strings quoted whenever they could read back as something else; a value keeps its
  quoting style (and `|`) when replaced. What is outside the subset is refused, saying
  what.
- `formats/<ext>/init.lua` (json, csv, yaml; jsonc and yml are aliases, `{ alias =
  "json" }`) are the descriptors of design 16.13 over these codecs, found by extension in
  the realm (`realm:format(ext)`, `d.name` the format's name). The interface (flatql_api 1,
  in `storage/init.lua`'s header) is what storage needs and nothing format-specific is
  left in storage: `classify(token)` says how a CST value reads (string, number, null,
  true, false, json text, tree); `nonfinite` and `nested` say how NaN, infinities and
  JSON values are written (`encode_value` gets `nonfinite` / `tree` kinds only when the
  format asks for them); `options` declares `WITH (...)` (checked at CREATE TABLE by
  `storage.options`, an unknown one ignored when read back: flatql 0.1 recorded any).
- A `rewrite` format gives `decode` and `encode(columns, rows, ctx)`: no CST, the file
  encoded whole at each commit; a `readonly` one only `decode`, and a write to its table
  fails with `READONLY` before anything changes (`spec/storage/format_api_spec.lua`).

## Commit

`databases.commit` finds what changed with `storage.sync` (each dirty table, and the
system tables when the catalog changed: a record per row that differs from what was
read, a value per changed column) and hands `commit.lua` a plan: files to write, files to
remove, and the text each file read or written must still have. A statement outside a
transaction commits when it ends, `db:transaction` when its function returns. A failed
commit undoes the transaction in memory and reads the files again; the stores of a
successful one keep their CSTs (design 14.3). The steps run under the unit's EXCLUSIVE
lock (ffi, lfs). The journal is `.flatql-journal` at a directory's root, or
`.<file>.flatql-journal` beside a single file, with paths relative to the unit.

```
COMMIT (one storage unit)
  1 check     directories, targets writable; on Windows each target opened r+b (a file
  │           locked by another program fails here, before anything changed)
  2 prepare   new directories; every file written as .<name>.flatql-tmp; fsync (ffi)
  3 journal   .flatql-journal: each operation and each tmp's size; fsync (ffi)
  │           then the optimistic check: every file read or written still equals its
  │           snapshot, else BUSY_SNAPSHOT (see Concurrency)
  4 apply     POSIX: rename(tmp, target) for each; remove dropped files
  │           Windows (no atomic replace, or opts.three_phase):
  │                    4a move targets to .<name>.flatql-old (fully undoable)
  │                    4b move tmps in   4c delete .flatql-old
  5 done      remove the journal
```

Recovery reads only the disk, so it can run again after a crash in the middle:

| target | tmp | old | state | action |
|---|---|---|---|---|
| yes | yes | no | not applied | apply (POSIX: rename; Windows: 4a) |
| no | yes | yes / no | moved out, or a new file | 4b |
| yes | no | yes | moved in | 4c |
| yes | no | no | done | — |

- A removed file is removed if it is still there; then every old file goes.
- Sizes in the journal are checked first: a truncated tmp (power loss) stops recovery.
- A journal that does not parse to its `"end": true` was cut while written: nothing was
  applied yet, so it is removed.
- `.flatql-rollback` marks a Windows undo in progress: recovery goes backwards. The
  journal is removed before the marker, so a marker alone is just removed.
- `spec/commit_spec.lua` crashes a commit after each of its file operations (an fs
  wrapper that stops changing anything) and checks that reopening gives the files before
  or after it, on every backend and both protocols, and under Wine.
- A transaction writing several units (`commit.commit_all`) writes a super-journal
  (`.flatql-super-<hex>` in the first unit's root, JSON listing every unit journal's
  absolute path) after every unit's journal (and, on Windows, after every 4a): its
  existence is the commit point. Each unit journal names it (`"super"`). Unit journals
  are removed before it, so a unit journal whose super-journal is missing means "not
  committed": that unit rolls back (`reverse`). A super-journal no unit journal names is
  removed when its directory is opened. Units lock in the order of their absolute lock
  paths. `spec/commit_spec.lua` crashes a two-unit commit after each file operation and
  recovers each unit alone, in either order.
- An attached database is a whole `Dbs` of its own (`databases.lua`: `attached`,
  `unit_of`); the parent routes a schema name to it and runs `begin`, `statement`,
  `finish` and `commit` over every unit.
- `CREATE DATABASE` adds a `mkdir` before step 1 (with the parents), `DROP DATABASE` an
  `rmdir` op in the journal after the files: step 1 lists the directory again and fails
  on a file the commit does not remove; when `rmdir` fails anyway (stdlib), the directory
  is renamed to its `aside` (`.<name>.flatql-dropped`), so recovery never blocks on it.
- Without fsync (lfs, stdlib backends) a process crash is safe and a power loss is best
  effort.

## Concurrency

| Isolation level | Reads | Checked at commit | How |
|---|---|---|---|
| READ UNCOMMITTED | as READ COMMITTED | | |
| READ COMMITTED | latest committed, per statement | write set | optimistic |
| **REPEATABLE READ** (default) | each file fixed at its first read | read and write sets | optimistic |
| SERIALIZABLE | SHARED lock held to the end | write set | locks (ffi, lfs) |

The level of a transaction is, from the weakest: `.flatql/settings.json`
(`catalog:setting`), `opts.isolation_level`, `SET SESSION CHARACTERISTICS`, then `SET
TRANSACTION` / `BEGIN ISOLATION LEVEL` (`executor.take_level`).

SERIALIZABLE follows SQLite's pager: `databases:access(write)`, before each statement,
takes SHARED at the transaction's first read (then validates the cached stores, as other
levels do at `begin`) and RESERVED at its first write, without waiting when it already
holds SHARED (two writers would wait on each other's SHARED); the commit's EXCLUSIVE
waits for the readers. `BEGIN IMMEDIATE` / `EXCLUSIVE` take RESERVED / EXCLUSIVE at once.
A read-only handle locks only when the lock file exists; the stdlib backend cannot lock,
so it reads unlocked and refuses to write.
A transaction starts with `databases:begin()` (each statement outside one:
`executor.run`; `db:transaction`): a journal is settled (`commit.settle`), and cached
stores whose files changed are dropped (all of them when a system table changed).
`databases:find` records each store read; READ COMMITTED refreshes the stores it has not
written at each statement (`databases:statement()`).

- Every level uses the same lock file (`.flatql-lock`, byte-range locks as `os_unix.c` /
  `os_win.c`) and differs only in when it locks: so processes on different levels mix.
- The optimistic check compares bytes with the snapshot, so it also catches an editor
  that saved the file. `BUSY` is a lock not obtained; `BUSY_SNAPSHOT` a stale read.
- A journal found on open: ffi / lfs take the lock to tell a live writer from a crashed
  one; stdlib trusts the journal's age (30 s). Readers wait rather than read a unit
  mid-commit (up to `busy_timeout`, the delays of SQLite's `sqliteDefaultBusyCallback`).
- A streamed table (Storage and CST) is a snapshot by its open file, not by its text.
- Cached tables are revalidated per transaction: stat (size, mtime, inode) with ffi /
  lfs, the raw text otherwise.

## Metadata

The `flatql` database has two kinds of tables. The stored system tables (`tables`,
`columns`, `indexes`, `index_columns`, `constraints`, `periods`...; `catalog.SYSTEM`) are the
catalog's rows, loaded from `.flatql/*.json` as stores of the json format and written back by the
commit like any table; a definition (`catalog:def`) is derived from them, and
`catalog.create_sql` turns one back into its CREATE TABLE text (a table's text is never
kept; a view's is, in `tables.sql`, as SQLite keeps it). The computed
tables (`meta.lua`: `database_list`, `table_list`) have fixed definitions and rows made
by `meta.rows` each time `databases:find` resolves them; `table_list` finds every table,
the inferred ones by loading their stores. The standard's INFORMATION_SCHEMA
(`infoschema.lua`) is made the same way, a second built-in database that is in no list
of databases (`databases:is_system`; a database of that name hides it). While its rows
or `table_list`'s are made (`dbs.listing`), a user's view that reads them is planned and
finds no rows, so it does not call itself. Both kinds are read-only stores to the
executor, but for an INSERT, UPDATE or DELETE on `tables`, `columns`, `indexes`,
`index_columns` or `constraints` (`syswrite.lua`): the statement runs on a copy of the
table's rows (`dbs.scratch`, which `databases:find` gives in their place), and what it
changed is done as the DDL with that effect does it. A name changed, a row inserted or
deleted becomes `alter.lua`'s RENAME / ADD COLUMN / DROP COLUMN or the executor's
CREATE VIEW / DROP TABLE / DROP INDEX; what no DDL changes (a column's type, DEFAULT, NOT
NULL, collation; an index's or a CHECK's definition) replaces the rows, then the table's
data is converted under the new definition into a new store (types without loss, NOT
NULL, CHECK, the indexes filled: UNIQUE). Renames go first, so the store the second pass
converts is the renamed one. Last, `databases.validate` checks the rows as it checks
hand edits on open, with SQL's errors (`flatql.columns: ...`) in place of `CORRUPT`.

SQL/MED's tables (`foreign_data_wrappers`, `foreign_servers`, `user_mappings`) are stored
system tables too, written only by their statements (`med.lua`): each replaces the rows of
its table (`catalog:set_rows`, undone by the journal as other catalog changes are) and
checks options with the wrapper's validator, a module of the realm's kind `fdw`
(`realm:fdw_routine`; built in under `fdw/`, or an enabled extension's). `med.check`
checks hand edits when the database is opened.

A foreign table is a `tables` row of type `foreign` (`server`, `ftoptions`; its columns'
`fdw_options`) and a store without a file (`{ foreign = true }`, never dirty, never
written). Its rows live for one statement: `select_once` gives each scope of one a store
of its own, and `foreign_scans` (planner.lua) adds a `subs` entry that fills it from the
handler's `scan` when the query runs, with the quals of `WHERE` that compare one of its
columns with an expression reading no scope, of BINARY collation, the value with the
comparison's affinity (none for an outer join's table). `INSERT`, `UPDATE` and `DELETE` of
one run in `med.statement`, which counts the statements writing each store and empties it
when the outermost ends: that one fills it (`med.fill`; a trigger's statement on the same
table uses the rows already read), then they go row by row:
`add_row`, `update_row` and the delete loop call `med.write`, which calls the handler with
the row `scan` gave (`origs`) and puts the row it returns in place. `admit` checks no
constraint of a foreign table. The handler joins the session's transaction on first use
(`med.join`: `begin`, `savepoint` for those open, an undo in the journal that aborts
it); `CONTROL` calls the savepoint
hooks, `M.commit` calls `pre_commit` before `dbs.commit` (its failure aborts all) and
`commit` after. Errors in `commit` and `abort` are warnings.

flatql_fdw (`fdw/flatql_fdw_handler.lua`) has no hooks: its server's database is a unit of
the session (`Dbs:attach(path, key, true)`: hidden, keyed by the server and its absolute path, in no
name list, `database_list` or `DETACH`, and named by `Dbs:database` only while
`dbs.internal` is raised, around the handler's own work), so `commit_all`, the journal and
savepoints treat it as any attached one. A path that is an open unit's root is that unit
(`Dbs:attach` refuses a database open already: two units of one directory would commit
over each other); no path is the server's own database. A scan copies the remote store's
rows, by the local names, keeping each copy's remote row (a weak table, postgres_fdw's
ctid); a view or foreign table there is read by a nested SELECT. A write is a statement on
the remote table run by `executor.nested` (a trigger level deeper, `?` parameters):
UPDATE and DELETE with `s.only` (the rows to change, mapped through `st.was` when the
store was read with its CST since, and `trigger.current`; a DELETE of one row takes it out
in place), INSERT and UPDATE with
`s.capture` (the rows written, read back). Statement positions (`st.posof`) are kept on
the store between such statements. `IMPORT FOREIGN SCHEMA` (`med.lua`) runs the texts the
handler's `import` gives, as `CREATE FOREIGN TABLE`s of the statement's database.

## CLI

`cli.main(args, env)` (`bin/flatql` calls it with the standard streams; the specs with
strings) parses sqlite3-style options, opens the database through `flatql.open`, then
runs the commands after the path, or reads stdin line by line: a line starting with `.`
is a dot command, other lines gather until `complete.lua` (a port of `sqlite3_complete`,
`complete.c`) says a statement ended. Statements go through `parser.parse` and
`executor.run`, as `db:exec` does, so a SELECT's names and raw values reach the output
mode: a descriptor found in the realm (`realm:mode`, `cli/modes/<name>.lua`: `header`,
`row`, `footer`, with `opts.text` for a value's text and `opts.state` per result). The
dot commands about tables are queries of the `flatql` database. Whether stdin is a
terminal comes from the fs backend (`fs.isatty`: ffi only; elsewhere it is taken for a
script).

## fs backends

```
fs/init.lua picks the first that works (or opts.fs):
  ffi_posix / ffi_windows   LuaJIT's ffi: libc / Win32       everything
  lfs                       LuaFileSystem if installed       no fsync; Windows: no atomic
                                                             replace, no lock
  stdlib                    io and os only                   no listing, no mkdir, no lock,
                                                             no fsync, no stat; Windows: no
                                                             rmdir, no atomic replace
```

| Interface | |
|---|---|
| `read`, `write`, `remove`, `rename`, `replace` | `replace` is atomic or `nil, "unsupported"` |
| `open` | a file to read in parts (`seek`, `read`, `close`); a backend without it streams nothing (Windows) |
| `tempfile` | an open file that nothing is left of: `append`, `read(from, n)`, `close` ([Temporary files](#temporary-files)) |
| `exists`, `stat`, `listdir`, `mkdir`, `rmdir` | `stat`: `size`, `mtime`, `mtime_nsec`, `inode` (text) |
| `lock`, `unlock`, `downgrade`, `sync`, `sleep`, `abspath` | `downgrade`: EXCLUSIVE back to a level held before |
| `capabilities()` | what the upper layers look at, never the backend's name |

- A failure is `nil, message, kind`, the kind one of `notfound`, `exists`, `denied`,
  `busy`, `unsupported`, `io`.
- The FFI backends declare every function and struct under a `flatql_` name redirected to
  the real symbol (`__asm__("open")`), so declarations made by other code in the same
  LuaJIT (Neovim plugins) never clash; struct layouts are per system and architecture
  (Linux glibc / musl, macOS, x64 / arm64), only the fields used are read, and each struct
  is padded at its end. Linux x64 and Windows x64 (Wine) are tested; the others are
  declared from the system headers.
- Windows: paths go through UTF-16 (`MultiByteToWideChar`); a failure another program can
  cause (sharing and lock violations, access denied) is retried 10 times, 25 ms longer
  each time (`os_win.c` `winRetryIoerr`); a new directory whose name starts with `.` gets
  the hidden attribute. stdlib and lfs retry `EACCES` the same way.
- Locks (`fs/lockfile.lua`): a lock file used for nothing else, SQLite's levels on byte
  ranges of it, never waiting (the caller retries until `busy_timeout`):

```
byte 0        PENDING     held while getting EXCLUSIVE, so no new reader starts
byte 1        RESERVED    one writer preparing; readers go on
bytes 2-511   SHARED      a read lock per reader; EXCLUSIVE is a write lock on them all
shared → reserved → exclusive; unlock drops all; downgrade goes back from exclusive to
shared or reserved (a sequence's commit inside a transaction). One handle per lock file
per process (closing another descriptor would drop POSIX locks); on Windows, EXCLUSIVE
drops the process's own SHARED first (LockFileEx locks do not merge), as os_win.c does.
```

Callers may add single capabilities (`opts.mkdir`, `opts.listdir`), e.g. a Neovim plugin
passing `vim.uv` functions from its own code.

A sequence's value (`sequence.lua`) is the one write outside the transaction's journal:
`nextval`, `setval` and `ALTER SEQUENCE` commit `.flatql/sequence_values.json` alone, by
`commit.commit` with an `expect` of the text they read (another process's commit in
between: read again, done again), then `downgrade` the lock to the level the transaction
held (`opts.held`) instead of unlocking. The definitions stay in the transaction; a
definition's `seqvalue` names its entry, and an `ALTER` with options gives it a new one,
so that `ROLLBACK` goes back to the old entry. AUTOINCREMENT's largest ids are entries of
the file too, but the transaction's: `plan_of` adds a write whose `merge` makes its text
under the commit's lock from the file's then (`sequence.autoinc_merge`: the ops of
`drop_store`, `rename_store`, `RESTART IDENTITY`, then each id at least the store's
`st.seq`); `fold_seq` takes the file's and the table's largest into `st.seq` before a
statement writes the table.

## Extensions

An extension is a directory found in the search path (`opts.extension_path`,
`-ext-dir`, `FLATQL_EXTENSION_PATH`), never in the data directory; there is no trust
mechanism and no sandbox: code in the search path is trusted. `extension.lua` finds a
package and parses its `.control` (PostgreSQL's `key = 'value'` lines, never run);
`realm:enable` registers what it provides.

```
datefns/
├── datefns.control          comment, version, flatql_api, requires, compatible, provides
├── lua/flatql/
│   ├── functions/<name>.lua    aggregates/<name>.lua    collations/<name>.lua
│   ├── types/<name>/           formats/<ext>/           index_types/<name>/
│   ├── table_functions/<name>.lua                       fdw/<name>.lua
│   └── cli/modes/<name>.lua
├── lua/datefns/...          its own modules (realm:require)
└── upgrade/<from>--<to>/    one edge of the version graph: init.lua (+ its files)
```

- Enabling a package registers the names in its `provides` (its `requires` enabled
  first); each object's file is loaded when first used, in the package's environment:
  globals of its own over `_G` (`setfenv` on 5.1 / LuaJIT, `load`'s env on 5.2+) and a
  `require` that finds the enabled packages' `lua/<module>.lua` before flatql's. The realm
  is the handle's, so another handle never sees it. An extension may not shadow a
  built-in, two enabled extensions may not provide the same name, and with a backend that
  lists directories `provides` must match the files.
- An extension's descriptors are not `trusted`: calls go through `pcall`, an error
  becomes `name: message`; a format's hooks are wrapped when it loads, so a plain error
  becomes `format txt: message` (`CORRUPT` from `parse` / `decode`, `MISMATCH` from
  `encode_value`). `extension.check_object` checks a descriptor has what its kind needs
  (the realm when loading it, `check` for its author).
- `extension.check(dir)` (CLI `-check-ext`) is the author's test: the control file,
  `provides` against the files, every object loaded, each format against the package's
  `samples/*.<ext>` (`cst`: `serialize(parse(t)) == t`; `rewrite`: decode, encode,
  decode gives the same rows), each collation's `key` against its `compare` on generated
  strings (Park-Miller, so every interpreter makes the same ones).
- A function may keep what it builds from a constant argument (`ctx.auxdata(i, build)`,
  SQLite's `sqlite3_set_auxdata`) for the statement.
- Data-meaning extensions (types, formats, index types, collations in a schema) must be
  declared with `CREATE EXTENSION` (recorded in `.flatql/extensions.json`); query-only
  ones may be loaded for a session (`LOAD`). `declare.lua` runs CREATE / DROP EXTENSION
  and, after a CREATE TABLE or VIEW, declares the `LOAD`ed extensions the definition
  names (its format, collations, the functions of DEFAULTs, CHECKs and the query: an AST
  walk, the realm saying which extension owns each name), with a notice. Each changes
  the catalog with an undo that also puts the realm back, so ROLLBACK undoes both; a
  format coming or going lists the directories again (`Dbs:rescan`).
- A declared extension that cannot be enabled at open is `unavailable` (the realm keeps
  why): the unit opens, its other tables work, and "no such function / collation
  sequence / table" errors carry the reason (as SQLite opens a database whose function
  is gone and fails when a statement needs it). A single file of an extension's format
  is found through the declarations of its sidecar or its directory's `.flatql/`.
- `DROP EXTENSION` is RESTRICT only: the unit's tables and views are walked for what they
  name, and another declared extension's `requires` counts.
- A data type (`types/<name>/init.lua`) is resolved when the catalog builds a table's
  definition (`Catalog:set_types`, given by `databases.lua`; the defs are rebuilt when the
  realm's generation changes): the column gets `xtype` (`{ name, params, affinity, coll,
  input, to_text }`) and its storage as affinity. `flatql.columns.type_extension` records
  the owning extension, so a column whose extension is missing refuses its table (rather
  than reading its values as another type). `input` runs in `executor.store_value` and in
  the storage's per-column conversion on load.
- Notices (`on_event`, else `db:events()`; the CLI prints them to stderr) are how
  flatql says it changed something the statement did not name.
- Each unit records a data version; the search path has one code version. On open
  `versions.open_unit` decides each declared extension (its `requires` first) and keeps
  the outcome in the unit (`Dbs.ext_state`); a table whose definition or file extension
  names one that is not `enabled` fails before its file is read, saying why:

```
equal, or in `compatible`                        → load
only query objects                               → load, tell the versions differ
an upgrade path without downgrade edges           → upgrade (unless readonly or manual)
only paths with downgrade edges                   → pending: ALTER EXTENSION ... UPDATE
no path                                           → its tables unavailable
```

- An upgrade (automatic or `ALTER EXTENSION UPDATE`, `upgrade.lua`) is one statement's
  transaction, holding EXCLUSIVE: the path with fewest steps (`versions.path`: Dijkstra
  with PostgreSQL's tie-break, `compatible` edges free, downgrade steps only for ALTER),
  each step's `row` hook on every row of the tables in the extension's formats (`nil`
  deletes the row), every new row checked as an INSERT's would be, then the commit:
  changed records edited in place, or, when a step has `decode_old` (the text changed),
  the file read by that decoder and written whole by the new code (`Dbs:replace_store`).
  The automatic ones run in `flatql.open` once the handle exists; one that fails leaves
  the extension pending, the files untouched, a warning saying why.
- Backups (`backup.lua`): the upgrade's commit plan also writes each rewritten file's old
  text as `.<file>.flatql-backup-<id>` in the metadata directory's `backup/` (under the
  file's path from the unit's root; beside the file where `backup/` cannot be made)
  (`Dbs:write_file`: a file written as it is, with the commit's tmp, journal and rename,
  missing directories made first), recorded in `.flatql/backups.json`, so the
  backup is synced before any table file is replaced and exists exactly when the upgrade
  does; `backup_keep` (3) per extension, older backups removed by the same commit. A
  restore is a commit too (each file's text, `extversion` back, the record marked
  `restored`); `versions.decide` does not upgrade that from → to by itself again.

## Interfaces

| Interface | Defined in | Implemented by |
|---|---|---|
| an fs backend | `fs/init.lua` | `fs/ffi_posix.lua`, `fs/ffi_windows.lua`, `fs/lfs.lua`, `fs/stdlib.lua` |
| a format (level, infer, options, decode, parse, encode_value, new_record, encode) | `storage/init.lua` | `formats/<ext>/`: json, jsonc (alias), csv, yaml, yml (alias), extensions |
| the generic CST (document, record, field, token, trivia) | `codec/cst.lua` | every `cst` format's `parse` |
| a function (nargs, deterministic, returns_null_on_null, returns, fn) | `realm.lua` | `functions/<name>.lua` |
| an aggregate (init, step, final; inverse, value) | `realm.lua` | `aggregates/<name>.lua` |
| a table-valued function (columns, params, rows; check), polymorphic too (`ptf.lua`) | `realm.lua` | `table_functions/<name>.lua`: generate_series, json_each, json_tree, extensions' |
| a collation (compare, key) | `realm.lua` | `collations/<name>.lua` |
| a foreign-data wrapper's validator (validate) or handler (scan, ...) | `med.lua`, `extension.lua` | `fdw/<name>.lua`: file_fdw_handler, file_fdw_validator, flatql_fdw_handler, flatql_fdw_validator, extensions' |
| a data type (storage, params, input, compare, key, to_text) | `types.lua` | `types/<name>/` (P3) |
| an index type (unique, ordered, operators, lossy, build, insert, delete, lookup, cost) | `planner.lua` | `index_types/<name>/`: hash, ordered (P1, built-in), extensions (P3) |
| a CLI output mode (header, row, footer) | `cli.lua` | `cli/modes/<name>.lua` |
| an error (`flatql.Error`: code, message, sqlstate, file, line; of a constraint its names) | `init.lua` | every error a caller sees |

## Conventions

The library (`lua/flatql/`) is checked by `make lint` and `spec/meta/conventions_spec.lua`;
the Markdown files by `spec/meta/markdown_spec.lua`, the indexes of the user guide and of
the examples by `spec/meta/doc_spec.lua` and `spec/meta/example_spec.lua`:

- Lua 5.1 / LuaJIT code that also runs on 5.2–5.4: no `goto`, `//`, bitwise operators or
  `utf8` library, and none of the 5.1 functions 5.2+ removed (`table.maxn`, `setfenv`,
  `loadstring`, ...; `unpack` only as `local unpack = unpack or table.unpack`); luacheck
  `std = "lua51"`; lua-language-server `runtime.version` 5.1.
- No globals; every module starts with a comment saying what it does and ends with
  `return M`; a descriptor (`functions/`, `aggregates/`, `collations/`) ends with
  `return { ... }` instead.
- No Neovim (`vim`), no external programs (`io.popen`, `os.execute`), no C modules; `ffi`
  only in `fs/ffi_*.lua`; lfs only through `fs/lfs.lua`, and only if installed.
- Formatting is StyLua's (`.stylua.toml`: 100 columns, 2 spaces, double quotes,
  parentheses on every call); comments fit in 100 columns.
- Markdown files fit in 100 columns (display columns: a wide character counts 2), except
  table rows, which cannot be wrapped (`spec/meta/markdown_spec.lua`).
- Public functions carry LuaLS annotations (`---@param`, `---@return`, `---@class`).
- Errors a caller sees are `flatql.Error` values with a `code` (`BUSY`,
  `BUSY_SNAPSHOT`, `READONLY`, `READONLY_RECOVERY`, ...) and, for data, the file and line.
- SQL behaviour follows SQLite's source (`../sqlite`), cited as `file.c:line` where a rule
  is ported; the standard's syntax SQLite lacks (`doc/sql.md#the-standards-syntax`)
  follows PostgreSQL's (`gram.y`, the executor, `src/test/regress/`), and so does
  extension packaging (`commands/extension.c`).
- Documentation changes with the code, in the same commit: a feature brings its chapter
  of the user guide (`doc/<chapter>.md`, linked from `doc/README.md`), its runnable
  examples (`example/<topic>/*.sql`, linked from `example/README.md`, run and checked by
  the specs), and updates
  README.md (what flatql does) and this file (how it is built) where they no longer
  describe it.
- Everything in the repository is English: code, comments, docs, commit messages.
  Commits are small, `area: summary` in lower case (`build:`, `test:`, `bench:`,
  `docs:`, or the module: `codec/csv:`, `txn:`, ...).

## Testing and benchmarks

- `spec/` mirrors `lua/flatql/`; files are `*_spec.lua`, run by busted on Lua 5.1,
  LuaJIT and Lua 5.4 (`make test`, `LUA=`, `FILE=`). A spec that does not compile stops
  the run before busted starts.
- Golden files: `spec/helpers.lua`'s `golden(name, text)` compares with
  `spec/golden/<name>.txt`; `UPDATE_GOLDEN=1` rewrites, a mismatch leaves `.actual`.
- `spec/fs/backend_spec.lua` runs the same cases on every backend available (LuaJIT: ffi,
  lfs, stdlib; Lua 5.1 / 5.4: lfs, stdlib; busted itself brings lfs), or on the one
  `FLATQL_FS=ffi|lfs|stdlib` names; locks are checked against a second process
  (`helpers.child`).
- Windows: `make deps-wine` cross-compiles the pinned LuaJIT with llvm-mingw
  (`deps/lua/jit-win/`), `make test-wine` runs `spec/fs/` with it under Wine, in a prefix
  of its own (`deps/wine/`), through `spec/wine/runner.lua` (a small busted: describe, it,
  before_each, after_each, pending; luassert for the assertions). Real Windows machines
  later.
- Workbooks: `make test-xlsx` asks programs that are not flatql: Microsoft's Open XML SDK whether
  a file is what Excel's format says (`scripts/xlsxcheck/`, built by `make deps-xlsx` into
  `deps/xlsxcheck/` with the .NET 10 SDK), LibreOffice what its formulas give, openpyxl what its
  values, number formats and notes are. For what moves cells (DELETE, DROP COLUMN, DROP TABLE,
  RENAME TO) LibreOffice is the measure: it does the same to the same workbook, which has all that
  can name a cell, and `oracle.py` compares the two, cell by cell. These must be installed;
  without one the recipe says what it skips, and fails. `make test` needs none of them. `make
  test-xlsx FILE=x.xlsx` shows what they say of one file.
- Workbooks that Excel itself saved, from Apache POI's test data (`make deps-test`), are read and
  changed by `spec/xlsx_real_spec.lua` and by `make test-xlsx`.
- SQLite's own results: `make golden` builds the SQLite release pinned in
  `scripts/pins.sh` into `deps/sqlite/` (from its canonical source: the amalgamation
  generated with `--update-limit`, so that `UPDATE` / `DELETE ... LIMIT` parse, compiled
  with no other option but the three that only add functions:
  `SQLITE_ENABLE_MATH_FUNCTIONS`, `SQLITE_ENABLE_PERCENTILE` and `SQLITE_SOUNDEX`) and
  writes `spec/golden/sqlite/*.tsv` (arithmetic, comparison, text to numbers, REAL to
  text); `spec/golden_types_spec.lua` compares `types` with them, accepting only the
  differences made on purpose (the 2⁵³ range, correctly rounded REAL text, a fix in
  SQLite trunk after the pinned release), each named and checked in that file. The golden
  files are committed; regenerating them needs a C compiler only.
- SQL against SQLite: `spec/sql/*.test` (a simplified sqllogictest, `spec/sqltest.lua`)
  run statement by statement on `:memory:` (`spec/sql_spec.lua`); `make golden` fills in
  each record's results (typed, as `.mode quote`) or error message by running the file
  through the pinned SQLite, its random seed fixed (`.testctrl prng_seed`) so that
  `random()` and `randomblob()` give the same values at every run. Records marked
  `onlyif flatql` are where flatql differs on purpose (booleans, the 2⁵³ range, types
  beyond STRICT's, metadata), written by hand.
  `spec/sql/sqlite/` holds tests of SQLite's own (`test/*.test` of the pinned release),
  converted once into this format from the SQL of their `do_execsql_test` /
  `do_catchsql_test` (the TCL around them left out); a record flatql does not run is
  marked `skipif flatql` after a comment saying why, with an `onlyif flatql` record
  instead where a statement only needed another spelling (no rowid).
  `reset` starts a new database, as their `reset_db`.
- The SQL standard (ISO/IEC 9075): `spec/standard/features.tsv` lists the features of
  its conformance annex (Foundation, SQL/MED, SQL/XML: the list PostgreSQL keeps in
  `src/backend/catalog/sql_features.txt`) with flatql's status of each: `yes`,
  `partial`, `no`, `host` (embedded SQL, modules, locators, routines and foreign-data
  wrappers' interface written in a host language: not for a Lua API; privileges and
  roles: a database is files, the operating system's to protect) or `network`
  (connections, out of scope), and a note saying what is missing.
  `spec/standard/*.test` hold the tests, in `spec/sqltest.lua`'s format with a `feature`
  line before each feature's records; `make golden` fills in their results by running
  them through the PostgreSQL release pinned in `scripts/pins.sh` (`deps-golden` builds
  it into `deps/postgres/`, after the m4, bison and flex its build needs and the libxml2
  its SQL/XML needs, a static library, all pinned too, and makes a cluster with Unicode's
  case mappings), in single-user mode (`postgres --single`: no server, no socket),
  each feature on a new database. PostgreSQL is the reference where the standard
  leaves room or where it differs from it; a record it cannot run is
  `skipif postgresql`, its results written by hand after a comment saying why (it takes
  `SET TRANSACTION` only within a transaction, it has no `CLOB`; these come
  from the standard's public working drafts of 2011-12, whose part and subclause the comment
  names: `by hand: 9075-2, 7.7`; what is newer, from the publications it names). Results
  are written in one notation for both (`spec/standardtest.lua`): values, not types, are
  compared (a number whatever its spelling within ±2⁵³, `TRUE` as 1), and an error
  record checks that flatql fails with a SQLSTATE of the class of PostgreSQL's, which is in
  the file.
  Each record has an expectation: it passes, or, after a comment saying what flatql
  lacks and an `xfail flatql` line, it fails. `spec/standard_spec.lua` runs each
  feature's records on a new `:memory:` database (`spec/standardcheck.lua`) and fails
  when a record does otherwise (an unmarked one failing: a regression, even in a
  `partial` feature; a marked one passing: done, remove the mark) and when the table
  disagrees with the marks: a `yes` feature has no `xfail` record and has records
  (through its subfeatures' if it has any); a `partial` or `no` one has an
  `xfail` one, or no records and a note that ends with `no records: ` and the reason
  (nothing SQL can show without what the implementation defines); `host` and `network`
  ones have none; a feature is `yes` exactly when all its subfeatures are. Nothing
  changes the table but a hand: the tests only report.
  `lua/flatql/sqlfeatures.lua` is the table for `INFORMATION_SCHEMA.SQL_FEATURES`: after
  changing the table run `scripts/sqlfeatures.lua`, or standard_spec fails.
  After the specs `make test` prints a report (`scripts/standard_report.lua`): the
  features by status, the disagreements, and how many have no records for a reason
  (`STANDARD_REPORT=1`: these reasons, and each `xfail` record and why it fails).
- Examples: `spec/examples_spec.lua` runs every `example/**/*.sql` and compares each
  statement's result with the comments under it (`spec/exampletest.lua`), then checks
  that no file under `example/` changed; `UPDATE_GOLDEN=1` writes the comments.
- sqllogictest: `make slt` runs its 622 files (`deps/slt/test/`, a pinned commit of a Git
  mirror of sqlite.org/sqllogictest, `make deps-slt`) as the `sqlite` database of their
  `skipif` / `onlyif` lines, and reports, without failing: passed, failed, skipped (a
  record flatql refuses as UNSUPPORTED) and tainted (failed after a skipped statement of
  the same file, whose tables then differ from SQLite's). The first failures of each file
  go to `deps/slt/report.txt`. `scripts/slt.lua`, LuaJIT only (`scripts/md5.lua` uses
  its `bit` library for the hashed results). At milestone 3: 5,034,816 passed, 0 failed,
  890,473 skipped, 14,590 tainted, in about 6 minutes; with joins (phase 2a N3):
  5,743,408 passed, 0 failed, 181,881 skipped, 14,590 tainted, in about 8 minutes; with
  subqueries and compound queries (N4): 5,851,241 passed, 0 failed, 64,328 skipped, 24,310
  tainted (the new ones query views, which come with N5), in about 9 minutes; with views
  and CHECK (N5), and still at 0.1.0 and 0.2.0: 5,919,293 passed, 0 failed, 20,578
  skipped, 8 tainted; at 0.3.0 (REPLACE INTO and INSERT OR run): 5,919,301 passed, 0
  failed, 20,574 skipped, 4 tainted; at 0.4.0 (indexes run): 5,936,618 passed, 0 failed,
  3,257 skipped, 4 tainted; at 0.5.1 (joins in parentheses, bitwise operators):
  5,939,850 passed, 0 failed, 25 skipped (23 triggers; two `1 << 63`, beyond flatql's
  integers, listed as deliberate in `scripts/slt.lua`), 4 tainted; at 0.6.0 to 0.12.0
  (triggers run): 5,939,873 passed, 0 failed, 2 skipped (the deliberate two), 4 tainted;
  with division by zero an error, 5,934,890 passed, 0 failed, 4,985 skipped (119 queries
  that divide by zero, where SQLite gives NULL; 4,860 `DROP VIEW`s of a view another reads
  and four changes of a view; the two), 4 tainted; with
  lengths checked, two more skipped (a text too long for its VARCHAR(16)) and two more
  tainted; with exact decimals the same: 5,934,886 passed, 0 failed, 4,987 skipped, 6
  tainted; at 0.13.0 (an `UPDATE` that sets a column twice is an error): 5,934,883 passed,
  0 failed, 4,988 skipped, 8 tainted, and the same
  at 0.14.0 and 0.15.0.
- JSONTestSuite (`make deps-test`, a pinned commit, part of `make test`): every `y_` case
  parses and serializes back byte for byte, every `n_` case is refused except six that
  JSONC accepts on purpose (trailing commas, comments; listed in
  `spec/codec/json_spec.lua`). CSV and YAML: samples written back byte for byte, and
  every edit against golden files (`spec/golden/codec/`).
- The commit protocol: `spec/commit_spec.lua` crashes a commit after each file operation
  and runs other processes for the locks (see [Commit](#commit)). The command line:
  `spec/cli_spec.lua`, sessions against `spec/golden/cli/`. The rockspecs list every
  module (`spec/meta/rockspec_spec.lua`).
- Benchmarks: `bench/*_bench.lua` are busted files (task `bench`) whose cases call
  `measure(name, fn)` (`bench/helpers.lua`: CPU time, the median of samples, allocation
  per call). `make bench` runs them on LuaJIT and Lua 5.4 and prints each case against
  `bench/baseline/<rt>.json`; slower is reported, never a failure. `make bench-baseline`
  keeps the last results. `bench/flatql_bench.lua`: open, queries, primary key lookups,
  one-row commits and retained memory for 1k and 10k rows of each format (100k: `TAGS=
  large`, one sample each), and 1k INSERTs in a transaction and one by one; the data is
  generated in `deps/bench/data/`, written to on copies in `deps/bench/work/`. The
  numbers are in `doc/performance-and-limits.md`.

## Directory map

```
lua/flatql/
  init.lua            the public API (P1); the version (P0)
  cli.lua             the command line (P1); complete.lua (sqlite3_complete); dbcopy.lua (.save)
  lexer.lua, parser.lua, planner.lua, executor.lua, sort.lua     SQL (P1)
  spill.lua, partjoin.lua                     rows in temporary files (work_mem)
  window.lua          window functions: partitions, peers, frames (P3a)
  windowparts.lua     their rows in temporary files (work_mem; 0.14.0)
  semijoin.lua        IN (SELECT ...) in temporary files (work_mem; 0.14.0)
  index.lua           a table's indexes in memory: keys, places, UNIQUE maps (P3b, P3c)
  index_types/        ordered/, hash/: the built-in index types (P3c)
  alter.lua           ALTER TABLE: catalog, SQL texts, data file (P3b)
  delta.lua           FINAL / NEW / OLD TABLE (a change) in FROM (0.13.0)
  trigger.lua         triggers: programs found and planned, fired with NEW / OLD (0.6.0)
  fkey.lua            foreign keys: violations counted, actions, PRAGMA foreign_key_* (0.6.0)
  partial.lua         MATCH PARTIAL: which rows of parent and child match
  eqp.lua             EXPLAIN QUERY PLAN: the lines planning notes (0.9.0)
  med.lua             SQL/MED: wrappers, servers, user mappings, foreign tables (0.10.0)
  comment.lua         COMMENT ON, obj_description, col_description (0.12.0)
  sequence.lua        sequences: their statements, nextval and its value file (0.12.0)
  domain.lua          domains: their statements and checks (0.12.0)
  distinct.lua        distinct types: their statements, conversions and checks (0.13.0)
  altertype.lua       ALTER TYPE: attributes, methods, new names for the values there are (0.13.0)
  tableschema.lua     a table's structure as JSON Schema and back: files with $schema
  noteschema.lua      the same as SQL in the notes of a sheet's header cells
  typedtable.lua      typed tables: CREATE TABLE t OF type (0.13.0)
  subtable.lua        subtables: CREATE TABLE t OF type UNDER s, the rows of a family (0.13.0)
  inherit.lua         subtables: constraints, keys and triggers of their supertables (0.13.0)
  typedview.lua       views of a structured type: CREATE VIEW v OF type UNDER w (0.13.0)
  reference.lua       reference types: REF(t), SCOPE, ->, DEREF, self-referencing columns (0.13.0)
  structured.lua      structured types: attributes, NEW, observers and mutators (0.13.0)
  method.lua          methods of structured types: specifications, CREATE METHOD, calls (0.13.0)
  ordering.lua        CREATE and DROP ORDERING, how structured types are compared (0.13.0)
  transform.lua       CREATE, ALTER and DROP TRANSFORM, values that leave SQL and come in (0.13.0)
  usercast.lua        user-defined casts: CREATE and DROP CAST, CAST by a function (0.13.0)
  matview.lua         materialized views: CREATE, REFRESH, DROP (0.12.0)
  viewwrite.lua       automatically updatable views: a write rewritten on the table (0.13.0)
  viewjoin.lua        updatable views of joins and UNION ALL: which tables, their writes (0.13.0)
  routine.lua         SQL routines: CREATE / DROP FUNCTION, PROCEDURE; bodies, calls, CALL (0.13.0)
  overload.lua        which of the routines of one name a call is of; expressions' types (0.13.0)
  sqlpath.lua         SQL paths: SET PATH, the databases' own, calls bound to them (0.13.0)
  callers.lua         what uses what a DROP takes away, what calls a routine (0.13.0)
  cursor.lua          cursors: DECLARE, OPEN, ALLOCATE, FETCH, CLOSE, WHERE CURRENT OF (0.13.0)
  dynamic.lua, parsedynamic.lua, paramtype.lua  dynamic SQL: PREPARE, EXECUTE; its syntax
                      and the cursors'; the types of a text's parameters (0.13.0)
  descriptor.lua      SQL descriptor areas: DESCRIBE, GET and SET DESCRIPTOR (0.13.0)
  flagging.lua        F812 flagging: warnings for non-standard SQL (0.13.0)
  typeflag.lua        F813 flagging: types the standard does not let together
  sqlstate.lua        an error's SQLSTATE, by its code and message (0.13.0)
  diagnostics.lua     GET DIAGNOSTICS: a CALL's diagnostics area and its items (0.13.0)
  assertion.lua       assertions, CHECKs with a subquery, at a statement's end (0.13.0)
  constraint.lua      which constraint an error is about: its names (0.13.0)
  sysversion.lua      system-versioned tables: their times, old versions, hidden column
  syswrite.lua        INSERT / UPDATE / DELETE on the system tables, done as DDL (P3b)
  vacuum.lua          VACUUM: files rewritten canonically; VACUUM INTO a copy (P3b)
  txn.lua             the journal of undos in memory (P1)
  commit.lua          the commit protocol, journal file, recovery, commit lock (P1)
  types.lua, bigint.lua, utf8util.lua, pattern.lua, printf.lua, date.lua  values (P1, P2)
  numeric.lua         DECIMAL: exact decimals as values, over decimal.lua (0.13.0)
  array.lua           arrays: text, comparison, casts, operations (0.13.0)
  rowvalue.lua, sqlrow.lua  rows: values and types; fields, SET a.x (0.13.0)
  multiset.lua, parsemultiset.lua, sqlmultiset.lua  multisets: values, syntax, operators (0.13.0)
  decfloat.lua        DECFLOAT: decimal floating point, over decimal.lua's limbs (0.13.0)
  regex.lua, unicode.lua  the standard's regular expressions, Unicode's data
  parsepsm.lua        the syntax of a body's variables, SET, IF and WHILE (0.13.0)
  parseptf.lua, ptf.lua  polymorphic table functions: their arguments, partitions (0.13.0)
  sqlptf.lua          ... made in SQL, of component procedures (0.13.0)
  parsepattern.lua, rowpattern.lua  row patterns: MATCH_RECOGNIZE's syntax, the matcher (0.13.0)
  period.lua          periods: their predicates, the checks of a table's (0.13.0)
  hypothetical.lua    rank(a) WITHIN GROUP (ORDER BY x) and the like (0.13.0)
  normalize.lua       Unicode's normal forms: NORMALIZE, IS NORMALIZED (0.13.0)
  datetime.lua        DATE, TIME, TIMESTAMP(TZ), INTERVAL: values, operators, functions (0.12.0)
  parsetype.lua       the syntax of CREATE TYPE, NEW t(...) and methods' calls (0.13.0)
  parsejson.lua, sqljson.lua    SQL/JSON: its syntax, what it calls (0.13.0)
  xmlparse.lua, xmlwrite.lua, xmlvalue.lua   XML: text to tree, tree to text, values (0.13.0)
  parsexml.lua, sqlxml.lua      SQL/XML: its syntax, what it calls (0.13.0)
  xmlmap.lua          the XML names of identifiers, the XML of values (0.13.0)
  xmltables.lua       tables, queries, schemas as XML and as XML Schema (0.13.0)
  xmlschema.lua, xsdbuiltin.lua   registered XML Schemas; those always there (0.13.0)
  xsd.lua, xsdtype.lua, xsdmodel.lua   XML Schema: components, simple types, content (0.13.0)
  xsdcheck.lua, xmlvalid.lua    XML against a schema; XMLVALIDATE, IS VALID (0.13.0)
  xquery.lua, xqueryrun.lua     XQuery: text to tree; its evaluation and functions (0.13.0)
  xmlatomic.lua       XQuery's atomic values: types, texts, casts, comparison (0.13.0)
  jsonpath.lua, decimal.lua     SQL/JSON's path language; its exact decimals (0.13.0)
  template.lua        datetime templates: CAST ... FORMAT, a path's datetime() (0.13.0)
  stdfunctions.lua    functions only the standard's syntax calls: SUBSTRING FROM (0.11.0),
                      EXTRACT, AT TIME ZONE (0.12.0), the *_REGEX functions (0.13.0)
  mathfn.lua          what the math functions share (0.8.0)
  compileoptions.lua  the SQLite build options flatql reports it behaves as (0.9.0)
  version.lua         the version: flatql._VERSION, sqlite_version() (0.8.0)
  realm.lua           functions, aggregates, collations, wrappers' modules (fdw) by name (P1)
  charset.lua         character sets: their names, what characters each has (0.13.0)
  usercharset.lua, parsecharset.lua   CREATE and DROP CHARACTER SET (0.13.0)
  translation.lua     CREATE TRANSLATION, TRANSLATE(x USING t) (0.13.0)
  collation.lua       which collation compares two operands; SET, CREATE and DROP COLLATION (0.13.0)
  xtype.lua           extensions' data types on columns: input, ordering, params (P3c)
  databases.lua, catalog.lua, meta.lua (computed tables)        data (P1)
  workbook.lua        a workbook as a database: its sheets found as tables
  infoschema.lua, sqlfeatures.lua   the standard's INFORMATION_SCHEMA (0.13.0)
  nullable.lua        whether a query's column can be NULL (0.13.0)
  extension.lua, declare.lua, versions.lua, upgrade.lua, backup.lua   extensions (P2)
  fs/        init, ffi_posix, ffi_windows, lfs, stdlib, lockfile (P1)
  codec/     cst, text (UTF-8, error places), json, csv, yaml     (P1)
             deflate, zip (what a workbook is); xlsx/: book (its parts, sheets), sheet
             (cells as a table), rows (as a CST), formula (its references), shift (all that names
             cells, once rows moved), notes (cells' notes and their
             boxes), package (sheets made and dropped, a new workbook), styles
             (number formats), xml (parts as text)
  storage/   rows ⇄ CST, the format interface; large files as streams (P1)
  formats/, functions/, aggregates/, collations/, types/, index_types/, cli/modes/,
  table_functions/, fdw/ (foreign-data wrappers' handlers and validators)
             built-in objects, found as extensions' are           (P1+)
bin/flatql            the command (#!/usr/bin/env luajit)
doc/                  the user guide: README.md (the chapters) and one file per chapter
example/              runnable SQL examples, one directory per topic (with its db/), their
                      expected results as comments; README.md lists the topics
spec/                 busted specs; helpers.lua; meta/ (conventions); golden/; codec/; sql/ (SQL
                      tests, sqltest.lua); standard/ (the SQL standard's tests and
                      features.tsv, standardtest.lua, standardcheck.lua); exampletest.lua
                      (the examples' format); fs/;
                      commit_spec.lua (crashes, concurrency); cli_spec.lua (sessions,
                      golden/cli/); wine/runner.lua (the specs under Wine)
bench/                busted benchmarks; helpers.lua (measure); report.lua; output.lua;
                      baseline/
scripts/              pins.sh (every pinned version and checksum); bootstrap.sh (make
                      deps); tools.lua, lint.lua, test.lua, bench.lua, golden.lua,
                      example.lua, slt.lua, md5.lua, test_wine.lua, standard_report.lua,
                      sqlfeatures.lua, unicode.lua, test_xlsx.lua; xlsxcheck/ (its
                      validator in C#, what openpyxl reads and makes, LibreOffice's deletion)
                      (run by deps' LuaJIT)
deps/                 git-ignored: lua/{5.1,5.4,jit}, rocks/<rt>, tools/, cache/, bench/,
                      sqlite/, postgres/, slt/, test/, example/, lua/jit-win/, wine/,
                      xlsxcheck/, xlsx-test/
```
