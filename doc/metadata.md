# Metadata

What tables a database has and how they are declared is itself a database, named
`flatql`. It has two kinds of tables: system tables stored as files, and tables computed
from the session.

```sql
SELECT name, format FROM flatql.tables WHERE schema = 'sales';
SELECT * FROM flatql.columns WHERE tbl_name = 'notes';
SELECT schema, name, type_source FROM flatql.table_list;
USE flatql;                     -- then: SELECT * FROM columns;
```

The SQL standard's views of the same are in the schema
[`information_schema`](#information_schema).

See [example/metadata](../example/metadata/metadata.sql).

## Stored: `.flatql/`

`CREATE TABLE`, `CREATE VIEW` and `CREATE INDEX` record a table, view or index as rows of
system tables, which are JSON files in a hidden directory: `mydb/.flatql/` for a directory
(one for its subdirectories too, the `schema` column telling them apart),
`.notes.csv.flatql/` beside a single file (or the `meta` option's directory), in memory
for `:memory:`. They are arrays, without the [`$schema`](tables-and-files.md#a-table-in-an-object)
of new tables. `DROP TABLE`, `DROP VIEW` and `DROP INDEX` remove the rows. They change in
the same commit as the data files.

| Table | Like SQLite's | Columns |
|---|---|---|
| `tables` | `sqlite_schema` | `schema`, `name`, `type` (`table`, `view`, `trigger`, `foreign` or `matview`), `format` (`USING`), `format_options` (`WITH (...)`, a JSON object), `sql` (a view's `CREATE VIEW name AS ...`, a trigger's `CREATE TRIGGER name ... END`, a materialized view's `CREATE MATERIALIZED VIEW name (columns) AS ...`), `without_rowid` (`WITHOUT ROWID`; not written while NULL); a [foreign table](sql.md#foreign-tables)'s `server` and `ftoptions` (its options, a JSON object; PostgreSQL's `pg_foreign_table`), not written while NULL; a [materialized view](sql.md#materialized-views)'s `populated` (false after `WITH NO DATA`; PostgreSQL's `relispopulated`), not written while NULL; a trigger's `created` (when it was made, UTC), not written while NULL; a [typed table](sql.md#typed-tables)'s or [view](sql.md#views-of-a-type)'s `of_type` and a [subtable](sql.md#subtables)'s or subview's `under` (what it is under), which for a view are those of its `sql`, not written while NULL |
| `columns` | `PRAGMA table_info` | `schema`, `tbl_name`, `cid`, `name`, `type`, `notnull`, `dflt_value` (the DEFAULT expression's text), `pk` (position in the primary key, 0 if not), `collation`, `autoincrement`, `notnull_conflict` (`NOT NULL ON CONFLICT`'s algorithm, `NULL` without one), `type_extension` (the extension whose [data type](extensions.md#data-types) `type` is, else `NULL`), `generated` (a [generated column](sql.md#generated-columns)'s expression), `generated_kind` (`virtual` or `stored`), `fdw_options` (a foreign table's column's options, a JSON object; not written while NULL), `identity` (an [identity column](sql.md#identity-columns-and-serial)'s `always` or `by default`, PostgreSQL's `attidentity`; not written while NULL) |
| `indexes` | `PRAGMA index_list` | `schema`, `tbl_name`, `seq`, `name`, `unique`, `origin` (`pk`, `u` for UNIQUE, `c` for CREATE INDEX), `partial`, `type` (`hash`, `ordered`, or an extension's [index type](extensions.md#index-types)), `where_sql` (a partial index's WHERE), `on_conflict` (a `PRIMARY KEY` or `UNIQUE` constraint's `ON CONFLICT` algorithm, `NULL` without one), `deferrable` (`immediate` or `deferred` for a [deferrable](sql.md#statements) one, `NULL`: not deferrable), `constraint_name` (a `PRIMARY KEY`'s or `UNIQUE`'s `CONSTRAINT name`, `NULL` without one), `nulls_not_distinct` (true: `UNIQUE NULLS NOT DISTINCT`, else `NULL`), `entire_row` (true: `UNIQUE (VALUE)`, else `NULL`), `period` (the [period](sql.md#periods) of a key `WITHOUT OVERLAPS`, else `NULL`) |
| `index_columns` | `PRAGMA index_xinfo` | `schema`, `tbl_name`, `index_name`, `seqno`, `cid` (-2 for an expression), `name` (NULL for an expression), `desc`, `coll`, `expr` (an expression's text) |
| `constraints` | PostgreSQL's `pg_constraint` | `schema`, `tbl_name`, `name` (`CONSTRAINT name`, NULL without one), `type` (`c`: CHECK, `f`: [foreign key](sql.md#foreign-keys)), `sql` (a CHECK's expression's text), `cid` (the column a column's CHECK or `REFERENCES` is written on, NULL for a table's: `DROP COLUMN` drops it); a foreign key's `columns` (a JSON array of the table's column names), `ref_table` (the parent, of the same database), `ref_columns` (its columns, a JSON array; NULL: its PRIMARY KEY), `on_delete` and `on_update` (`set null`, `set default`, `cascade`, `restrict`; NULL: no action), `deferred` (true: `DEFERRABLE INITIALLY DEFERRED`; false: `DEFERRABLE [INITIALLY IMMEDIATE]`; NULL: not deferrable), `match` (`full`: `MATCH FULL`, `partial`: `MATCH PARTIAL`; NULL: `MATCH SIMPLE`); `enforced` (false: `NOT ENFORCED`; NULL: enforced); in the order declared, `period` and `ref_period` (a `PERIOD` key's [periods](sql.md#periods), its own and the parent's, else NULL) |
| `periods` | the standard's `PERIODS` | `schema`, `tbl_name`, `name`, `start_column`, `end_column`: the [periods](sql.md#periods) of tables; `SYSTEM_TIME`, the [system's](sql.md#system-versioned-tables), whose table is versioned when `columns` has its hidden `_flatql_history` |
| `settings` | PostgreSQL's `pg_settings` | `name`, `setting`: the database's own settings |
| `databases` | MySQL's `SCHEMATA` | `name`, `origin` (`create`), `path` (`CREATE SCHEMA ... PATH`'s, a list of names in double quotes), `character_set` (`DEFAULT CHARACTER SET`'s, as written), both not written while NULL: the databases `CREATE DATABASE` made |
| `extensions` | PostgreSQL's `pg_extension` | `extname`, `extversion`: the extensions `CREATE EXTENSION` declared |
| `backups` | flatql's | `id`, `extname`, `from_version`, `to_version`, `created` (UTC), `files` (JSON: `[{"file", "bytes"}]`), `restored`: the backups of extensions' upgrades ([Extensions](extensions.md#backups)) |
| `foreign_data_wrappers` | PostgreSQL's `pg_foreign_data_wrapper` | `fdwname`, `fdwhandler`, `fdwvalidator` (NULL: none), `fdwoptions` (a JSON object, in the order given; NULL: none): [SQL/MED](sql.md#foreign-data-sqlmed)'s wrappers |
| `foreign_servers` | PostgreSQL's `pg_foreign_server` | `srvname`, `srvfdw` (its wrapper), `srvtype`, `srvversion`, `srvoptions` |
| `user_mappings` | PostgreSQL's `pg_user_mapping` | `umuser` (`public` or `current_user`), `srvname`, `umoptions` |
| `sequences` | PostgreSQL's `pg_sequence` | `schema`, `name`, `seqid` (its identity), `seqtypid` (`smallint`, `integer`, `bigint`), `seqstart`, `seqincrement`, `seqmax`, `seqmin`, `seqcache`, `seqcycle`, `owned_table` and `owned_column` (`OWNED BY`; NULL: none), `seqvalue` (its entry in `sequence_values.json`), `seqidentity` (an identity column's, the one it owns): the definitions of [sequences](sql.md#sequences) |
| `domains` | PostgreSQL's `pg_type` | `schema`, `name`, `type` (the base type as written, a domain's name for a domain over one), `collation`, `dflt_value` (the DEFAULT's text; a domain over a domain took its base's collation and DEFAULT when it gave none): [domains](sql.md#domains) |
| `domain_constraints` | PostgreSQL's `pg_constraint` | `schema`, `domain`, `name`, `type` (`n`: NOT NULL, at most one; `c`: CHECK), `sql` (a CHECK's expression's text), `validated` (false: added `NOT VALID`, the rows there not checked): a domain's constraints, in the order made |
| `assertions` | the standard's | `schema`, `name`, `sql` (the condition's text), `deferred` (NULL: `NOT DEFERRABLE`; false: `DEFERRABLE`; true: `INITIALLY DEFERRED`): [assertions](sql.md#assertions) |
| `routines` | PostgreSQL's `pg_proc` | `schema`, `name`, `kind` (`function`, `procedure` or `method`), `params` (a JSON array of `{"name", "mode", "type", "default"}`, `name` and `default` there when given, `mode` `out` or `inout`, absent for `IN`), `returns` (the result's type; `ONLY PASS THROUGH` and the parameters' types `TABLE` and `DESCRIPTOR` are a [polymorphic table function](sql.md#table-functions-with-component-procedures)'s), `deterministic`, `null_call` (false: `RETURNS NULL ON NULL INPUT`), `data_access` (`CONTAINS SQL`, `READS SQL DATA`, `MODIFIES SQL DATA`, `NO SQL`), `sql` (its `CREATE FUNCTION` or `CREATE PROCEDURE`, which is what it is; the others say what it says), `created` and `altered` (UTC; when it was made, and last replaced or rewritten by a `RENAME`), `specific` (its [specific name](sql.md#overloading)): [functions and procedures](sql.md#functions). A [method](sql.md#methods) has the `type` it is of too, and in `params` its first one, `SELF`, unless it is `STATIC` |
| `types` | PostgreSQL's `pg_type` | `schema`, `name`, `source` (the source type as written), `to_distinct` and `to_source` (the functions `CREATE TYPE` names; NULL: of the type's and the source type's names): [distinct types](sql.md#distinct-types). Of a [structured type](sql.md#structured-types) `source` is NULL, and it has `attributes` (a JSON array of `{ name, type, default, collate }`, the last two where there is one), `final`, `instantiable` and `supertype` (the type it is [under](sql.md#subtypes), whose attributes come before its own) and `methods` (the specifications of its [methods](sql.md#methods), a JSON array of `{ name, kind, params, returns, specific }`, `kind` `instance`, `static` or `constructor`, and `overriding`, `result` (`SELF AS RESULT`), `deterministic`, `null_call` and `data_access` where they are given), and `ordering` (`ORDER FULL BY MAP`, ...) and `ordering_routine`, the specific name of the function of its [ordering](sql.md#orderings), and `reference`, what [references](sql.md#references) to it are made of (`USING ...` or `FROM` and the attributes; NULL: system-generated), and `transforms` (its [transform groups](sql.md#transforms), of a distinct type too: a JSON array of `{ group, to_sql, from_sql }`, the specific names of the functions); these nine are not written while NULL |
| `collations` | PostgreSQL's `pg_collation` | `schema`, `name`, `source` (the built-in collation or the extension's whose order it has), `pad` (true: `PAD SPACE`; false: `NO PAD`; NULL: as the source), `character_set` (the one it is `FOR`, as written; not written for Unicode's): [your own collations](functions.md#your-own-collations) |
| `casts` | PostgreSQL's `pg_cast` | `schema`, `source` and `target` (the types as written, a distinct type by its name), `routine` (the [specific name](sql.md#overloading) of the function; NULL: of a distinct type's own cast), `assignment` (true: `AS ASSIGNMENT`; NULL, with a NULL `routine`: a distinct type's own cast that was dropped): [casts of your own](sql.md#casts-of-your-own) |
| `xmlschemas` | flatql's | `schema`, `name`, `namespace` (the target namespace, `''` for none), `location` (`LOCATION`, NULL without one), `text` (the document, as written): registered [XML schemas](sql.md#xml-schemas), in the order they were made |
| `character_sets` | flatql's | `schema`, `name`, `source` (the built-in character set whose characters it has), `collation` (`COLLATE`, NULL without one): [character sets of your own](sql.md#character-sets-of-your-own) |
| `translations` | flatql's | `schema`, `name`, `source` and `target` (the character sets it is `FOR` and `TO`, as written), `routine` (the [specific name](sql.md#overloading) of its function): [transliterations](sql.md#transliterations) |
| `comments` | PostgreSQL's `pg_description` | `schema`, `tbl_name`, `objtype` (`table`, `view`, `materialized view`, `foreign table`, `sequence`, `domain`, `column`, `index`, `trigger`, `server`, `foreign data wrapper`), `objname` (the column's, index's, trigger's, server's or wrapper's name; NULL for a table's, a sequence's or a domain's own, `tbl_name` its name), `description`: the comments of [`COMMENT ON`](sql.md#comment-on); a server's and a wrapper's have no `schema` or `tbl_name` |

A sequence's value is not in `sequences`: it changes outside transactions, so it has a
file of its own, `.flatql/sequence_values.json`, an array of `{"seqid", "last_value",
"is_called"}` keyed by the definitions' `seqvalue`, which `nextval`, `setval` and `ALTER
SEQUENCE` commit on their own ([Transactions](transactions-and-concurrency.md#sequences)).
A definition without an entry has not given a value yet; an entry no definition names
(its sequence dropped, its `ALTER SEQUENCE` rolled back) stays, and changes nothing.

The file also has the largest id each `AUTOINCREMENT` table ever had (SQLite's
`sqlite_sequence`): the entry `"autoincrement db.table"`, its `last_value` the id. Unlike a
sequence's, it is the transaction's, written by its commit with the tables' files (made
from the file's text under the commit's lock, so a sequence's value committed meanwhile
stays). It goes with its table: renamed by `RENAME TO`, removed by `DROP TABLE` and
`TRUNCATE ... RESTART IDENTITY`. Before 0.12.0 the largest id was kept in memory only; a
database of then gets the entry at its first write to the table, from the largest id
there.

The columns `notnull_conflict`, `where_sql`, `on_conflict`, `expr` and `constraints.cid`
came in 0.4.0; a row has their keys only when they are not NULL. flatql 0.3.0 refuses a
key it does not know (`the data has a column "where_sql" the table indexes does not
declare`), so it opens a database that 0.4.0 wrote unless that uses a constraint's `ON
CONFLICT`, a partial or expression index, or a CHECK written on a column. Earlier
versions' databases open in 0.4.0 as they are. `columns.type_extension` came in 0.5.0 the
same way: 0.4.0 opens a database that 0.5.0 wrote unless a column has a data type from an
extension or an index is of an extension's index type (`the type of index at is hash or
ordered, not trigram`). A database of 0.4.0 opens in 0.5.0 as it is. `columns.generated`
and `generated_kind` came in 0.6.0 the same way: 0.5.1 refuses a database with a
generated column. A trigger is a row of `tables` of type `trigger` (0.6.0): 0.5.1 refuses a
database that has one (`the type of tr is trigger: table or view`). One of the
[standard's form](sql.md#the-standards-triggers) came in 0.13.0: an older flatql refuses a
database with it (`the trigger tr is not CREATE TRIGGER ... END`). A foreign key's columns
of `constraints` came in 0.6.0 too: 0.5.1 refuses a database with one (`the data has a
column "columns" the table constraints does not declare`), and the `foreign_keys` setting
(`unknown setting foreign_keys`); dropped again, they no longer keep 0.5.1 out. A database
of 0.5.1 opens in 0.6.0 as it is. The SQL/MED tables came in 0.10.0: 0.9.0 and earlier
do not read their files and leave them as they are, so they open such a database, without
its servers. A foreign table's `tables.server` and `ftoptions` came with them: 0.9.0
refuses a database that has one (`the data has a column "server" the table tables does not
declare`); dropped again, it no longer keeps 0.9.0 out. The `user_version` and
`application_id` settings came in 0.11.0: 0.10.0 refuses a database that has one (`unknown
setting user_version`), even at 0; taken out of `settings.json` again, it no longer keeps
0.10.0 out. `comments` came in 0.12.0: 0.11.0 and earlier do not read its file and leave
it as it is, so they open such a database without its comments. A table one of them drops
leaves its comments in the file; 0.12.0 opens the database with them, and drops them when
an object of that name is made. `sequences` and `sequence_values.json` came in 0.12.0 the
same way: 0.11.0 opens such a database without its sequences (a `DEFAULT (nextval('s'))`
then fails when used), and a table it drops leaves the sequences it owned.
`columns.identity` came in 0.12.0 too: 0.11.0 refuses a database with an identity column
(`the data has a column "identity" the table columns does not declare`); a `SERIAL` one is
an ordinary column with a `DEFAULT` to it. `domains` and `domain_constraints` came in
0.12.0 as `comments` did: 0.11.0 opens such a database without its domains, a column of
one being of a type of that name (its constraints not checked, its `DEFAULT` not taken).
Materialized views (`tables.type` `matview`, `tables.populated`) came in 0.12.0: 0.11.0
refuses a database that has one (`the data has a column "populated" the table tables does
not declare`). A column declared `DATE`, `TIME`, `TIMESTAMP`, `TIMESTAMPTZ` or `INTERVAL`
holds such values from 0.12.0 on, where 0.11.0 gave it NUMERIC affinity: 0.11.0 fails to
read a table whose column holds dates (`column d: TEXT value 2024-01-31 does not fit its
type DATE`), and 0.12.0 one whose column holds the numbers 0.11.0 took (`column d: INTEGER
value 20240131 does not fit its type date`). `constraints.match` came in 0.13.0: 0.12.0
refuses a database with a `MATCH FULL` key (`the data has a column "match" the table
constraints does not declare`). So with `indexes.deferrable` and a deferrable `PRIMARY KEY`
or `UNIQUE` (`the data has a column "deferrable" the table indexes does not declare`), and
with `indexes.constraint_name` and a named one, `indexes.nulls_not_distinct` and a `NULLS
NOT DISTINCT` one, `indexes.entire_row` and a `UNIQUE (VALUE)`, `constraints.enforced` and a
`NOT ENFORCED` one. A
view's `WITH CHECK OPTION` came in 0.13.0, in its `sql`: 0.12.0 refuses a database with
one (`the view v is not CREATE VIEW ... AS SELECT ...`); dropped again, it no longer keeps
0.12.0 out. `routines` came in 0.13.0 as `comments` did: 0.12.0 opens such a database
without its functions and procedures, leaving the file as it is (a view calling one fails there: `no
such function: f`). `assertions` came in 0.13.0 the same way: 0.12.0 does not check them. So
did `types`: 0.12.0 takes a column of a distinct type, or of a structured one, for one of a type it
does not know; and
`casts`, `xmlschemas`, `character_sets` and `translations`; but it refuses a database in which a
schema has a default character set or a collation is for another than Unicode's
(`databases.character_set`, `collations.character_set`). So did `periods`,
whose rows 0.12.0 does not check; but it refuses a database with a key `WITHOUT OVERLAPS` or a
`PERIOD` foreign key (`indexes.period`,
`constraints.period`). A new JSON or YAML table is an object with a `$schema` since 0.14.0,
which 0.13.0 does not read, unless made `WITH (schema = 'none')`. A column declared `TIMETZ` or
`TIME WITH TIME ZONE` holds such values from 0.13.0 on, where 0.12.0 gave it NUMERIC affinity,
as the other date and time types before 0.12.0: neither reads a table in which the other wrote a
value of its own (`column t: INTEGER value 5 does not fit its type timetz`).

### `flatql.settings`

Five settings:

- `isolation_level`, the database's default isolation level (`read_committed`,
  `repeatable_read` or `serializable`; see [Transactions and
  concurrency](transactions-and-concurrency.md#choosing-the-level));
- `backup_keep`, how many backups of upgrades to keep per extension (default 3; 0: none;
  see [Extensions](extensions.md#backups));
- `foreign_keys`, whether a session that opens it checks [foreign
  keys](sql.md#foreign-keys) unless it says (`on`, the default, or `off`; the main
  database's counts);
- `user_version` and `application_id`, 32-bit integers for the application's own use, as
  in SQLite's file header (default 0; `PRAGMA user_version = 2`; from 0.11.0).

`PRAGMA isolation_level = serializable` writes one, or edit `.flatql/settings.json`:

```json
[
  {"name": "isolation_level", "setting": "serializable"}
]
```

An unknown name or value is an error (`CORRUPT`) when the database is opened.

### `flatql.databases`

`CREATE DATABASE sales` adds `{"name": "sales", "origin": "create"}`, `DROP DATABASE` removes
it. A recorded database is one even where directories cannot be listed (the `stdlib`
backend), and even before its directory holds a table. A subdirectory that is not recorded
is a database too, where it can be seen. Only a directory's `.flatql/` has rows here.

### `flatql.extensions`

`CREATE EXTENSION textkit` adds `{"extname": "textkit", "extversion": "1.0"}`, `DROP
EXTENSION` removes it; a table or view that uses a `LOAD`ed extension adds it too
([Extensions](extensions.md)). Every extension listed is enabled whenever the
database is opened, found in the search path; one that is not there (or of another
version) does not stop the database from opening: what needs it fails when used. A
directory's `.flatql/` declares them for its subdirectories too, and for one of its files
opened alone.

### `flatql.foreign_data_wrappers`, `foreign_servers`, `user_mappings`

`CREATE FOREIGN DATA WRAPPER`, `CREATE SERVER` and `CREATE USER MAPPING` add a row, `ALTER`
changes it, `DROP` removes it ([Foreign data](sql.md#foreign-data-sqlmed)); options are a
JSON object of strings:

```json
[
  {"srvname": "archive", "srvfdw": "flatql_fdw", "srvtype": null, "srvversion": null,
   "srvoptions": "{\"path\": \"../archive\"}"}
]
```

Opening the database checks them: a server's wrapper, a mapping's server and a foreign
table's server must be recorded, a mapping's user is `public` or `current_user`. Only these
statements write them.

`notnull` and `unique` are keywords: quote them, `"notnull"`, as in SQLite.

The files are written as any table is: the rows that changed, the rest of the file (your
comments included) as it was. You may edit them by hand: flatql checks them when it opens
the database, and an error (`CORRUPT`) names the file and line of anything wrong, e.g. a
row of `columns.json` for a table `tables.json` does not record, an index without
columns, a view, CHECK or index expression whose text does not parse, or an `on_conflict`
that is not an algorithm (`rollback`, `abort`, `fail`, `ignore`, `replace`).

### Writing them with SQL

`INSERT`, `UPDATE` and `DELETE` write `tables`, `columns`, `indexes`, `index_columns` and
`constraints` (the others have their statements: `CREATE DATABASE`, `CREATE EXTENSION`,
`CREATE SERVER`, `CREATE SEQUENCE`, `COMMENT ON`, `PRAGMA`...). A change does what the
DDL with that effect does, in the statement's transaction, data files included:

| Change | Is |
|---|---|
| `tables`: `name` of a table | `ALTER TABLE ... RENAME TO` (views follow, the file is renamed) |
| `tables`: a view's row inserted, deleted, its `name` or `sql` changed | `CREATE VIEW`, `DROP VIEW` (`RESTRICT`; the name is the row's, whatever its `sql` says) |
| `tables`: a trigger's row inserted, deleted, its `name` or `sql` changed | `CREATE TRIGGER`, `DROP TRIGGER` (the name is the row's) |
| `tables`: a table's row deleted | `DROP TABLE` (`RESTRICT`: not while a view or another table's key depends on it; its rows in the other tables and its file go with it) |
| `tables`: a materialized view's row deleted, its `name` changed | `DROP MATERIALIZED VIEW`, `ALTER MATERIALIZED VIEW ... RENAME TO` (its `sql` follows); its `sql` and `populated` are `CREATE MATERIALIZED VIEW`'s and `REFRESH`'s |
| `tables`: a foreign table's row deleted | `DROP FOREIGN TABLE`; its `server` and `ftoptions`, its columns' `fdw_options` are `ALTER FOREIGN TABLE`'s to change, and `CREATE FOREIGN TABLE`'s to add |
| `columns`: a row inserted, deleted, its `name` changed | `ADD COLUMN`, `DROP COLUMN`, `RENAME COLUMN` |
| `columns`: `type`, `notnull`, `notnull_conflict`, `dflt_value`, `collation` | the data converted to the new type without loss, checked against NOT NULL, CHECK and UNIQUE; a JSON or YAML record without the key of a column whose `dflt_value` changes gets it, with the value it read as |
| `indexes`: a `CREATE INDEX`'s `name`, `unique`, `type`, `where_sql` (`partial` follows) | the index made again; UNIQUE checked on the rows |
| `indexes`: a PRIMARY KEY's or UNIQUE's `on_conflict` | `ON CONFLICT` changed |
| `indexes`: a row deleted | `DROP INDEX` |
| `index_columns`: a `CREATE INDEX`'s `cid` (`name` follows), `desc`, `coll`, `expr` | the index made again |
| `constraints`: a row inserted, deleted, changed | `ADD CHECK` (the rows must pass), `DROP CONSTRAINT`; a foreign key's row is taken as written (`PRAGMA foreign_key_check` finds the rows it leaves without a parent) |

```sql
UPDATE flatql.columns SET type = 'INTEGER' WHERE tbl_name = 'notes' AND name = 'votes';
-- every value of votes converted, "12" to 12: one that cannot be fails the statement
```

The errors are the DDL's (`UNIQUE constraint failed: t.a`, `cannot drop PRIMARY KEY
column: "id"`...), or name the system table: `flatql.columns: the primary key of t
cannot be changed`. Refused:

- creating a table or an index by inserting its rows (they are in several system tables,
  which one statement cannot write together): `CREATE TABLE` and `CREATE INDEX` do it;
- what no DDL changes: a table's `schema`, `type`, `format` and `format_options`, a
  column's `cid`, `pk` and `autoincrement`, an index's `seq` and `origin`, the columns of
  a PRIMARY KEY's or UNIQUE's index;
- a row of an attached database: its own `flatql` database records it, which SQL cannot
  reach;
- anything on a read-only handle.

After the statement the rows are checked as hand edits are when the database opens.

A table with no rows in `tables` is not an error: its file is read, and its columns are what
[its `$schema`](schema-and-types.md#a-tables-schema-in-its-file) says, else their types are
inferred ([Schema and types](schema-and-types.md)). `CREATE TABLE` over such a
file adopts it, checking its data against the declaration.

## Computed

Read-only, made when queried, never stored.

`flatql.database_list` (SQLite's `PRAGMA database_list`):

| Column | |
|---|---|
| `seq`, `name` | main 0, temp 1, flatql 2, the subdirectories and workbooks by name, then the attached databases in the order attached (not a [flatql_fdw](sql.md#flatql_fdw) server's: SQL does not name it) |
| `file` | the absolute path; `''` in memory |
| `kind` | `dir`, `file` (a table's, or a workbook), `memory` or `temp` |
| `origin` | `main`; `subdir` (a subdirectory or a workbook in the directory), `create` (recorded in `flatql.databases`), `attach` (`ATTACH`); `builtin` |
| `is_current` | whether it is the current database (`USE`, `SET SCHEMA`); none is after `SET SCHEMA` with a name no database has |
| `isolation_level` | `read_committed`, `repeatable_read` or `serializable`, the last transaction's ([Transactions](transactions-and-concurrency.md)); NULL in memory |

`flatql.table_list` (SQLite's `PRAGMA table_list`): every table, the inferred ones too
(their files are read to count their columns).

| Column | |
|---|---|
| `schema`, `name` | |
| `type` | `table`, `view`, `matview` (a [materialized view](sql.md#materialized-views)), `foreign` (a [foreign table](sql.md#foreign-tables)); `virtual` for the computed tables |
| `ncol` | the number of columns (a view's: of its query; NULL when it fails now) |
| `file` | the absolute path (a sheet's: of its workbook); NULL before the table's first write, for a view or a foreign table, and in memory |
| `format`, `format_level` | `json` / `csv` / `yaml`: `cst` (written back without losing a byte that did not change); `xlsx`: `cst` too, by cell |
| `type_source` | `declared` (in `flatql.tables`), `schema` (by the file's [`$schema`](schema-and-types.md#a-tables-schema-in-its-file), or a sheet's notes) or `inferred` |

`flatql.extension_status`: the extensions this handle has enabled, in the order enabled
(an extension's `requires` before it), then those main declares that it could not.

| Column | |
|---|---|
| `extname` | |
| `extversion` | the version of the data (`flatql.extensions`); NULL for `LOAD` |
| `code_version` | the package's (`version` in its `.control`) |
| `scope` | `declared` (`CREATE EXTENSION`, in `flatql.extensions`) or `session` (`LOAD`) |
| `state` | `enabled`; `pending_upgrade`: the data is of another version the code can upgrade, not yet done (a read-only handle, `extension_upgrade = "manual"`, a path only through a downgrade, a failed upgrade); `unavailable`: not in the search path, no path from the data's version to the code's, or requiring one of those |
| `location` | the package's directory (NULL when not found) |

`flatql.available_extensions` (PostgreSQL's `pg_available_extensions`): the packages of
the search path, the first of a name being the one used; a backend that cannot list
directories shows the enabled ones only.

| Column | |
|---|---|
| `name`, `default_version`, `comment`, `requires`, `flatql_api` | from its `.control` (NULL when it does not parse) |
| `installed_version` | the version the data was declared with |
| `location` | the package's directory |

`flatql.extension_update_paths` (PostgreSQL's `pg_extension_update_paths`): for each
enabled extension, every version its package knows (its `upgrade/` steps, `compatible`)
and the path from it to the code's version.

| Column | |
|---|---|
| `extname` | |
| `source`, `target` | from a version to the code's |
| `path` | the versions it goes through, `1.0--1.1--2.0`; NULL when there is none |
| `has_downgrade` | whether a step of it is a downgrade (only `ALTER EXTENSION` takes it) |

`flatql.sequence_list` (PostgreSQL's `pg_sequences`): the [sequences](sql.md#sequences)
of every database, by name.

| Column | |
|---|---|
| `schema`, `name` | |
| `data_type` | `smallint`, `integer` or `bigint` |
| `start_value`, `min_value`, `max_value`, `increment_by`, `cycle`, `cache_size` | its options |
| `last_value` | the last value committed (with `CACHE`, the end of the last block taken); NULL until `nextval` or `setval` gave one |
| `owned_by` | `table.column` of `OWNED BY`; NULL: none |

The command line's `.tables`, `.schema` and `.databases` are queries of these tables, as
are `PRAGMA table_list` and `PRAGMA database_list`.

## `INFORMATION_SCHEMA`

The SQL standard's views (ISO/IEC 9075-11, features F021, F231, F341 and F501), under the
names other SQL products have them, with PostgreSQL's columns in its order. Read-only,
made from the definitions when queried, never stored. A column flatql has nothing for is
NULL.

```sql
SELECT table_name, table_type FROM information_schema.tables
WHERE table_schema = CURRENT_SCHEMA;
```

| View | |
|---|---|
| `information_schema_catalog_name` | `catalog_name`: `flatql` |
| `schemata` | the databases: a schema of the standard is one. `schema_owner` is `flatql`, as `CURRENT_USER`; `sql_path` is where the calls its objects keep are looked for ([SQL paths](sql.md#sql-paths)), as `ROUTINES`' is; `default_character_set_name` is `DEFAULT CHARACTER SET`'s, `UTF8` without one |
| `tables` | tables, the inferred ones too, and views: `table_type` is `BASE TABLE`, `SYSTEM VERSIONED` ([such a table](sql.md#system-versioned-tables)), `VIEW`, `FOREIGN` or `LOCAL TEMPORARY` (all of `temp`'s); `is_insertable_into`; `is_typed` and `user_defined_type_schema`, `user_defined_type_name` of a [typed table](sql.md#typed-tables), its `self_referencing_column_name` and `reference_generation`. The tables of `flatql` and these views are among them; [materialized views](sql.md#materialized-views) are not, as in PostgreSQL |
| `columns` | their columns: `ordinal_position` from 1, `column_default`, `is_nullable`, `data_type` with its lengths and precisions, `collation_name`, `domain_name`, the `identity_*` options, `is_generated`, `generation_expression`, `is_system_time_period_start` and `_end`, `is_self_referencing`, `is_updatable`; a [reference](sql.md#references) has the `data_type` `REF`, its type in the `udt_` columns and its table in the `scope_` ones; not the hidden column of a system-versioned table |
| `views` | `view_definition` (the query, as written), `check_option` (`CASCADED`, `LOCAL`, `NONE`), `is_updatable` (`UPDATE` and `DELETE`), `is_insertable_into`, and `is_trigger_updatable`, ... of its `INSTEAD OF` triggers |
| `table_constraints` | `PRIMARY KEY`, `UNIQUE`, `FOREIGN KEY` and `CHECK` constraints, a `NOT NULL` being a `CHECK`: `is_deferrable`, `initially_deferred`, `enforced`, `nulls_distinct` |
| `key_column_usage`, `referential_constraints`, `check_constraints` | the keys' columns; the foreign keys' parent keys (`unique_constraint_name`), `match_option`, `update_rule` and `delete_rule`; the `check_clause`, as written |
| `constraint_table_usage`, `constraint_column_usage` | what constraints name: a key's own table, a foreign key's parent, the tables an assertion and the subqueries of a `CHECK`, a domain's too, read |
| `periods`, `key_period_usage`, `constraint_period_usage` | the [periods](sql.md#periods) of tables, `SYSTEM_TIME` too, with their columns; those in keys and foreign keys, with the constraint's table; those constraints name, a foreign key's being its parent's. PostgreSQL has none of the views of periods |
| `domains`, `domain_constraints`, `column_domain_usage` | [domains](sql.md#domains), their `NOT NULL` and `CHECK`s, the columns of them |
| `collations`, `collation_character_set_applicability`, `character_sets` | the [collations](functions.md#collations), `pad_attribute` `NO PAD` or `PAD SPACE`: those of `CREATE COLLATION` in their database, the built-in and the extensions' in `flatql`; the [character sets](sql.md#character-sets), the built-in ones in `flatql` too. A built-in collation is for every character set, one of `CREATE COLLATION` for that it is `FOR`, `UTF8` without one |
| `translations` | the [transliterations](sql.md#transliterations): the character sets they are for and to, and as `translation_source_name` the [specific name](sql.md#overloading) of the function |
| `xml_schemas`, `xml_schema_namespaces`, `xml_schema_elements` | the registered [XML schemas](sql.md#xml-schemas) by target namespace, location and name, those always there in the schema `information_schema`; the namespaces and the global elements each has, imported ones too; `xml_schema_is_permanent`, and whether schema, namespace and element are deterministic. PostgreSQL has none of them |
| `assertions` | [assertions](sql.md#assertions): `is_deferrable`, `initially_deferred`; their conditions are among `check_constraints` |
| `routines`, `parameters` | [functions and procedures](sql.md#functions): `routine_definition` is the body, as written; `specific_name` is the `SPECIFIC` name, else the routine's, with a number when [another routine](sql.md#overloading) has it; `is_user_defined_cast` and `is_implicitly_invocable` (`AS ASSIGNMENT`) of the function of a [cast](sql.md#casts-of-your-own). A function that `RETURNS TABLE` or `ONLY PASS THROUGH` has the `data_type` `MULTISET`, of rows whose declared columns are in `fields`; a [polymorphic](sql.md#table-functions-with-component-procedures) one's parameters may be of the `data_type` `TABLE` or `DESCRIPTOR`, and its procedures are in `routine_routine_usage`. A [method](sql.md#methods) that is made has the `routine_type` `INSTANCE METHOD`, `STATIC METHOD` or `CONSTRUCTOR METHOD`, its type in the `udt_` columns, and `SELF` as its first parameter, `is_result` with `SELF AS RESULT` |
| `sequences` | [sequences](sql.md#sequences), an identity column's not among them |
| `triggers`, `triggered_update_columns` | a [trigger](sql.md#triggers)'s event, table, `action_condition` (`WHEN`), `action_statement` (its body), `action_orientation` (`ROW`, `STATEMENT`), `action_timing`, `action_reference_old_row`, `_new_row`, `_old_table` and `_new_table` (`REFERENCING`'s names) and `action_order`, its place among those of the same table, event and time, as they fire (SQLite's form first, the latest made first; then the standard's, the first made first); the columns of `UPDATE OF` |
| `element_types` | the type of the elements of each [array](sql.md#arrays) or [multiset](sql.md#multisets) type: of a column (`object_type` `TABLE`), a domain, a routine's parameter or result (`ROUTINE`, by its `specific_name`), a distinct type, a structured type's attribute or method's result, or a method's parameter (`USER-DEFINED TYPE`, the last by the method's specific name), `collection_type_identifier` the array's `dtd_identifier`. The array itself has the `data_type` `ARRAY` and its `maximum_cardinality`. The rows of `RETURNS TABLE` are elements of the result, `0` |
| `fields` | the fields of each [row type](sql.md#rows), of the same objects and in arrays, multisets and rows too: `field_name`, `ordinal_position`, `data_type` and the columns after it; `row_identifier` is the row type's `dtd_identifier` (a column's `ordinal_position`, `a2` for the elements of the second), the field's is `f1_2`, the first of the second column. PostgreSQL has no such view |
| `user_defined_types` | [distinct types](sql.md#distinct-types): `user_defined_type_category` is `DISTINCT`, `data_type` and the columns after it the source type, `ordering_routine_name` the function back to it; a column, a parameter or a result of one has the `data_type` `USER-DEFINED`, and its name in the `udt_` columns. A [structured type](sql.md#structured-types) is `STRUCTURED`, `reference_type` what [references](sql.md#references) to it are (`SYSTEM GENERATED`, `USER GENERATED`, `DERIVED`), `is_final` and `is_instantiable` as it was made, its `ordering_form` `NONE`, or `EQUALS` or `FULL` and the other `ordering_` columns by its [ordering](sql.md#orderings); with `USER GENERATED` references, `data_type` and the columns after it are the type these are made of |
| `attributes` | the attributes of each [structured type](sql.md#structured-types), those of its supertypes first: `ordinal_position`, `attribute_default`, `data_type` and the columns after it, a user-defined type's name in the `attribute_udt_` columns, `is_derived_reference_attribute` of those its references are made `FROM` |
| `method_specifications`, `method_specification_parameters` | the [methods](sql.md#methods) each type specifies, made (then they are among `routines`) or not: `is_static`, `is_constructor`, `is_overriding`, the result's `data_type`, `sql_data_access`, `is_null_call`; `is_deterministic` is NULL, as the standard has it of a method in SQL, and `created` too: it is not recorded. The parameters, by the method's `specific_name`, `SELF` the first unless it is static |
| `referenced_types` | the type each [reference](sql.md#references) is to: of the objects of `element_types` and of the attributes and methods of types, in arrays, multisets and rows too; `reference_type_identifier` is the reference's `dtd_identifier` |
| `direct_supertypes`, `direct_supertables` | the type a [subtype](sql.md#subtypes) is `UNDER`; the table or view a [subtable](sql.md#subtables) or subview is |
| `transforms` | the functions of the [transform](sql.md#transforms) groups of types, a row for each: `group_name`, `transform_type` (`TO SQL`, `FROM SQL`), `specific_name`; none for the group `flatql`, which has no functions |
| `view_table_usage`, `view_column_usage`, `view_routine_usage` | the tables and views a view's query names, their columns it uses, the functions it calls; not what the views it reads use |
| `routine_table_usage`, `routine_column_usage`, `routine_routine_usage`, `routine_sequence_usage` | the same of a routine's body, its names looked up in its own database |
| `view_period_usage`, `routine_period_usage`, `trigger_period_usage` | the periods a view, a routine or a trigger names, by `FOR SYSTEM_TIME` and `FOR PORTION OF` too |
| `column_column_usage`, `check_constraint_routine_usage` | the columns a [generated column](sql.md#generated-columns) (`dependent_column`) is made of; the functions `CHECK`s and assertions call |
| `table_privileges`, `column_privileges`, `usage_privileges`, `routine_privileges` | flatql has one user, and [no `GRANT`](sql.md#privileges-and-roles): it has every privilege, grantable, of everything; `SELECT` alone of the `flatql` database's tables and of these views |
| `enabled_roles`, `applicable_roles` | that user; empty: no role is granted |
| `sql_features` | the standard's features, and whether flatql has them (`is_supported`): one it has in part is `NO`, `comments` saying what is missing. The list the test suite checks, [features.tsv](../spec/standard/features.tsv) |
| `sql_parts` | the standard's parts: none is flatql's whole, so each is `NO` |
| `sql_implementation_info` | what the standard asks of an implementation, in `integer_value` (its codes) or `character_value`: `DBMS NAME` and `DBMS VERSION`, `IDENTIFIER CASE` 4 (kept as written, compared without case), `NULL COLLATION` 1 (NULLs lowest), `DEFAULT TRANSACTION ISOLATION` 4 (`REPEATABLE READ`) |
| `sql_sizing` | the standard's limits: `supported_value` 0 is no limit of flatql's own, NULL one that has no meaning here |

What the views tell of a type of [XML](sql.md#xml) comes last: `xml_primary_modifier` (`DOCUMENT`,
`CONTENT`, `SEQUENCE`) and `xml_secondary_modifier` (`ANY`, `UNTYPED`, `XMLSCHEMA`) in `columns`,
`domains`, `attributes`, `fields`, `element_types`, `parameters` and `routines`, there with
`xml_passing_mechanism` and `xml_return_mechanism` (`BY REF`, `BY VALUE`, as written). Of a type of
[an XML schema](sql.md#xml-schemas) `xml_schema_catalog`, `xml_schema_schema` and `xml_schema_name`
are that schema, `xml_schema_namespace` and `xml_schema_element` what the type names in it.

`created` and `last_altered` are when a routine was made, and when `CREATE OR REPLACE` or the
renaming of a table or column in its text last changed it; `triggers`' `created` is when the
trigger was made. They are NULL for what was made before 0.13.0. As they are recorded in
`.flatql/`, the same statements run at another time write other files there; and flatql
0.12.0 does not read a database that has such a trigger or routine.

A constraint declared without a name has the one PostgreSQL would give it: `t_pkey`,
`t_b_key`, `t_c_check` (`t_check` when it names no column, or several), `t_x_fkey`,
`t_b_not_null`, with a number after it when the table has that name already (`t_b_check1`).
`ALTER TABLE ... DROP CONSTRAINT` and `SET CONSTRAINTS` take these names, after the ones
declared and those of indexes; a `NOT NULL` is dropped with `ALTER COLUMN ... DROP NOT
NULL` only. They are computed from the definition, not stored: when a constraint before it
is dropped, one with a number can get another.

- `*_catalog` is `flatql` (`CURRENT_CATALOG`), `*_schema` a database's name (`main`,
  `temp`, `sales`; `CURRENT_SCHEMA`), and what is true or false is `YES` or `NO`.
- `data_type` is the standard's name of the declared type, spelled as PostgreSQL's: `INT`
  is `integer`, `VARCHAR(10)` is `character varying` with a `character_maximum_length` of
  10, `BLOB` is `binary large object`. A type the standard has not is as declared, and a
  column without a type is NULL. The lengths and precisions are those the declaration
  says; flatql enforces the [lengths, `SMALLINT`'s range and a `DECIMAL`'s
  precision](sql.md#types), not the 32 bits of an `INTEGER`.
- `character_set_name` is the [character set](sql.md#character-sets) a type names, its synonym
  said as the name it is for, in the schema `flatql`, or one of your own in its database; NULL
  when it names none. The `character_octet_length` is 4 for each character, 1 with a
  character set of single octets.
- `declared_data_type` is the type by the name it was declared with, `INT` and `DEC` in full:
  `DEC(7)` is `decimal`, where `data_type` is `numeric`; `FLOAT(10)` is `float`, where it is
  `real`. `declared_numeric_precision` and `declared_numeric_scale` are a number's as written,
  NULL when they were not: 7 and NULL. A `DECFLOAT` is `decfloat`, its `numeric_precision` 16 or
  34 (radix 10) and its scale NULL.
- A view's column is `is_nullable` `NO` when its query says that it is never NULL (the
  standard's T101; PostgreSQL has `YES` for each): a `NOT NULL` column but of a table an outer
  join may leave out, a literal, `COUNT`, a row number, `COALESCE` with one such, `CASE` with
  `ELSE`, and operators, comparisons and casts of such. Of a `UNION` in each query, of an
  `INTERSECT` in one, of an `EXCEPT` in the first. What cannot be told is `YES`: another
  function's result, a subquery's, a sum, an arithmetic of REALs (∞ − ∞ is NULL), a comparison of
  rows, arrays or multisets (a NULL in them makes it NULL).
- A view's column that is a table's has that column's type; an expression's is known only
  when it can be of one type alone, and is NULL otherwise. A view whose query fails now
  has no columns.
- `FROM t AS x (a, b)` counts as a use of all of `t`'s columns.
- `PRAGMA database_list`, `flatql.table_list` and the command line's `.tables` do not list
  this schema. `USE information_schema` takes it.
- Nothing can be made, written or dropped in it, and `CREATE SCHEMA information_schema`
  fails. A directory that already has this name stays a database, and hides the views.

See [example/metadata](../example/metadata/information_schema.sql).

## PRAGMAs

SQLite's PRAGMAs that describe a schema read these tables, with SQLite's columns
(`pragma.c`), and each is also a table-valued function `pragma_<name>(arg, schema)`
([SQL](sql.md#table-valued-functions)):

| PRAGMA | Gives |
|---|---|
| `table_list [(t)]` | `flatql.table_list`'s rows (`PRAGMA main.table_list`: one database's; `(t)`: that table) |
| `database_list` | `flatql.database_list`'s rows |
| `table_info(t)`, `table_xinfo(t)` | `cid`, `name`, `type`, `notnull`, `dflt_value`, `pk` of a table or a view; `xinfo` also `hidden` and the generated columns |
| `index_list(t)` | `seq`, `name`, `unique`, `origin` (`pk`, `u`, `c`), `partial`: the table's indexes, the latest first |
| `index_info(i)`, `index_xinfo(i)` | `seqno`, `cid` (-2 for an expression), `name`; `xinfo` also `desc`, `coll`, `key` |
| `foreign_key_list(t)`, `foreign_key_check [(t)]` | [Foreign keys](sql.md#foreign-keys) |
| `integrity_check [(N \| t)]`, `quick_check` | `ok`, or what breaks a NOT NULL (`NULL value in t.c`), a CHECK (`CHECK constraint failed in t`), an assertion (`assertion "a" violated`) or a type's length or range (`smallint out of range in t.c`), the files that fail to read (`cannot read t: ...`) and those whose [`$schema`](schema-and-types.md#a-tables-schema-in-its-file) is not the table (`the $schema of FILE is not table t: column c`), up to N (100) |
| `function_list` | `name`, `builtin`, `type` (`s`, or `w` for a window function or an aggregate), `enc`, `narg` (-1: a variable number), `flags` (`0x800` deterministic) |
| `collation_list` | `seq`, `name` |
| `pragma_list` | the PRAGMAs flatql has |
| `compile_options` | the SQLite build options flatql behaves as |
| `user_version`, `application_id` | the settings above |

`integrity_check` is for files changed by something else: a file's rows are checked
against the column types and the keys when it is read (a statement that reads it fails),
but not against NOT NULL, CHECK and lengths, which only writes through flatql check. It reads
every declared table's file, and lists what it finds instead of failing.
[Where flatql differs](sql.md#where-flatql-differs-from-sqlite) lists the rest.
