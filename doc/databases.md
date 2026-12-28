# Databases

`flatql.open(path)` decides what a database is from its path:

| Path | Database |
|---|---|
| a directory | `main` is the directory, each subdirectory and each workbook another database |
| a `.json`, `.jsonc`, `.csv`, `.yaml` or `.yml` file | `main` has one table, named after the file |
| an `.xlsx` or `.xlsm` file (an Excel workbook) | `main` has a table per sheet |
| `":memory:"` | in memory only, as SQLite's; nothing is read or written |
| missing, without an extension | a directory, made at the first write |

Every handle also has `temp` (in memory: `CREATE TEMP TABLE`) and `flatql`, the
metadata (`flatql.tables`, `flatql.columns`, ...), and up to 10 attached databases
(`ATTACH`, below).

## A directory

```
mydb/
├── .flatql/          the metadata: tables.json, columns.json, indexes.json, ...
├── notes.json        main.notes
├── users.csv         main.users
├── sales/            the database "sales"
│   └── orders.yaml   sales.orders
└── shop.xlsx         the database "shop": shop.products, shop.orders, ... (its sheets)
```

- A table is a file whose extension is a format; other files, and anything whose name
  starts with `.`, are ignored. A subdirectory is a database (one level deep), and so is a
  [workbook](#a-workbook).
- `SELECT * FROM sales.orders`, or `USE sales` (or `db:use("sales")`) and then
  `SELECT * FROM orders`. Unqualified names look in `temp`, then in the current database.
  SQLite also looks in every attached database; flatql does not, so that adding a file to
  one never changes what a name in another means.
- Names are case-insensitive for ASCII letters, as in SQLite. Two files that differ only
  in case or extension (`Notes.json` and `notes.csv`), or two such directories, or a
  directory and a workbook (`sales/` and `sales.xlsx`), make the directory fail to open, as
  does a subdirectory or a workbook named `main`, `temp` or `flatql`.
- A new table's file takes the name as written in `CREATE TABLE` and the format of
  `USING` (else the `format` option, json by default); it is made at the first write that
  leaves the table rows.

## One file

```lua
local db = flatql.open("people.csv")      -- the table people
```

The database has that one table: `CREATE TABLE` of another one and `DROP TABLE` fail.
Declaring it (`CREATE TABLE people (...)`) writes its metadata beside it, in
`.people.csv.flatql/` (or the `meta` option's directory).

## A workbook

An Excel workbook is a database, its sheets are its tables ([how a sheet is
read and written](tables-and-files.md#excel); example/excel/).

```sql
CREATE DATABASE sales USING xlsx;         -- a new workbook, sales.xlsx
CREATE TABLE sales.orders (id INTEGER PRIMARY KEY, amount DECIMAL(8,2));     -- its sheet "orders"
SELECT * FROM shop.orders;                -- in the directory shop.xlsx is in: no ATTACH needed
ATTACH '/reports/2026.xlsx' AS r;         -- one elsewhere
```

```lua
local db = flatql.open("shop.xlsx")       -- alone: main.products, main.orders
```

- In a directory it is part of the directory's unit, as a subdirectory is: the same metadata
  (`.flatql/`), `USE shop`, joins with the other files, and one commit for a change of both.
  Opened alone or attached, its metadata is beside it, in `.shop.xlsx.flatql/`, made by the first
  statement that has some to keep (`CREATE VIEW`, `CREATE INDEX`, ...): reading a workbook, and
  changing its rows, makes none.
- Only the directory opened has databases: a workbook in a subdirectory is none (`ATTACH` it), and
  `DROP DATABASE` refuses to remove a subdirectory with one.
- It is read when a statement first names it: a damaged workbook, or one with a password, does
  not keep the directory from opening. Excel's `~$shop.xlsx`, there while the workbook is open, is
  passed over.
- `CREATE TABLE` makes a sheet, `ALTER TABLE ... RENAME TO` renames it, `DROP TABLE` removes it:
  [what else changes](tables-and-files.md#excel). A workbook has at least one sheet that is seen,
  so an empty database has a blank `Sheet1`; a new table takes its place.

## Creating and dropping databases

```sql
CREATE DATABASE sales;             -- the directory sales/, recorded in flatql.databases
CREATE DATABASE report USING xlsx; -- the workbook report.xlsx
CREATE TABLE sales.orders (id INTEGER PRIMARY KEY, amount REAL);
DROP DATABASE sales;               -- its tables' files, its directory, its metadata
```

- `CREATE DATABASE [IF NOT EXISTS] name` makes a subdirectory and records it in
  [`flatql.databases`](metadata.md#flatqldatabases), so that it is a database even
  where directories cannot be listed. On a subdirectory that exists already it only
  records it.
- `CREATE DATABASE name USING xlsx` (or `xlsm`) makes a [workbook](#a-workbook) instead. It fails
  when the file is there already and is not a database of the directory.
- `DROP DATABASE [IF EXISTS] name` drops every table of the database and removes its
  directory. It fails when the directory holds a file that is not a table's (a
  `README.txt`, a subdirectory): flatql never removes what it does not know. It checks
  when the statement runs and again at `COMMIT`. A workbook's file is removed, but not when it has
  a sheet that is no table and is not blank. Dropping the current database makes
  `main` current.
- Both are transactional: the directory or the workbook is made or removed at `COMMIT`, and
  `ROLLBACK` undoes them.
- `main`, `temp` and `flatql` cannot be created nor dropped, nor can a name starting with
  `.`. A database of one file or `:memory:` has no subdirectories: `CREATE DATABASE` there
  fails (attach another database instead), except on `:memory:`, where the database is
  in memory too (and cannot be `USING xlsx`).
- With the `stdlib` backend, which cannot list a directory, `DROP DATABASE` cannot see
  the files it does not know: it removes the tables' files, then moves the directory,
  if it is not empty, aside as `.<name>.flatql-dropped` rather than lose anything.

## Schemas

```sql
CREATE SCHEMA sales
  CREATE TABLE orders (id INTEGER PRIMARY KEY, amount REAL)
  CREATE VIEW big AS SELECT * FROM orders WHERE amount > 100;
SET SCHEMA 'sales';                -- USE sales
DROP SCHEMA sales;                 -- fails: it holds orders and big
DROP SCHEMA sales CASCADE;         -- drop cascades to 2 other objects
```

The standard's schema is flatql's database (the first part of `sales.orders`):

- `CREATE SCHEMA [IF NOT EXISTS] name` is `CREATE DATABASE name`, except that a schema
  there already is an error (`schema "sales" already exists`), or a notice with `IF NOT
  EXISTS`.
- Its elements are made in it, in one statement: `CREATE TABLE`, `VIEW`, `INDEX`,
  `SEQUENCE` and `TRIGGER`, not separated by `;`. An element naming another schema fails
  (`CREATE specifies a schema (other) different from the one being created (sales)`), as
  does `IF NOT EXISTS` with elements, and a [`GRANT`](sql.md#privileges-and-roles)
  is `UNSUPPORTED`.
- `PATH name, ...` after the name is where the calls its objects keep are looked for
  ([SQL paths](sql.md#sql-paths)).
- `DEFAULT CHARACTER SET c`, before or after `PATH`, is the [character set](sql.md#character-sets)
  of the columns, domains and types made in it that name none.
- `AUTHORIZATION user` is taken and recorded nowhere: a handle has one user. Without a
  name the schema is named after the user, as in PostgreSQL.
- `DROP SCHEMA [IF EXISTS] name, ...` is `RESTRICT` unless `CASCADE`: a schema that holds a table,
  a view, a materialized view, a sequence, a domain, a distinct or a structured type, a collation,
  an XML schema, a character set, a transliteration, an assertion, a function or a procedure is not
  dropped (`cannot drop schema sales because other objects depend on it`). `CASCADE` drops it as
  `DROP DATABASE` does, with PostgreSQL's notice (`drop cascades to table sales.orders`).
- `SET SCHEMA 'name'` is `USE name`, but takes a schema that does not exist, as the standard
  and PostgreSQL do: `CURRENT_SCHEMA` gives it, a name without a schema is then in none
  (`no such table: orders`), and a `CREATE` fails (`schema "sales" does not exist`) until the
  schema is made. The value is any expression: `SET SCHEMA ?`, `SET SCHEMA CURRENT_SCHEMA`.

## The catalog

```sql
SELECT flatql.sales.orders.amount FROM flatql.sales.orders;
SET CATALOG 'flatql';
SET NAMES 'UTF8';
```

The standard puts schemas in a catalog. A handle has one, named `flatql` (`CURRENT_CATALOG`):

- `flatql.` may stand before the schema and the name of a table, view, index, trigger,
  sequence, domain, routine or constraint, before a column's (`flatql.sales.orders.amount`,
  `flatql.sales.orders.*`), in `CREATE` and `DROP SCHEMA`, and in the text `nextval` and `SET
  SCHEMA` take. Another catalog is an error (`cross-database references are not implemented:
  "other"`), as PostgreSQL's.
- With two parts `flatql` is the [system database](metadata.md): `flatql.tables` is its table.
  So `flatql.tables.name.x` is a member of its column `name`, not the column `x` of a table
  `name` in a database named `tables`.
- `SET CATALOG` takes `flatql` only (`invalid catalog name: "other"`). `SET NAMES`
  gives the [character set](sql.md#character-sets) of the strings in the statements that follow,
  `UTF8` before (`invalid character set name: "nope"`).

## Attaching another database

```sql
ATTACH DATABASE '/data/archive' AS archive;    -- a directory
ATTACH 'people.csv' AS people;                 -- one file
ATTACH ':memory:' AS scratch;
INSERT INTO archive.orders SELECT * FROM orders WHERE year < 2020;
DETACH archive;
```

`ATTACH [DATABASE] path AS name` opens another database in this handle under `name`, as
`flatql.open(path)` would (the path is an expression: `ATTACH ? AS name` takes it from a
parameter). It is a unit of its own: its own `.flatql/`, journal and lock, recovered from
a crash when attached. Its tables are `name.table`; `USE name` makes it current. A
transaction may write to several databases: they commit together, or none does (see
[Transactions and concurrency](transactions-and-concurrency.md#several-databases)).

`DETACH [DATABASE] name` closes it. Inside a transaction, a database the transaction has
read or written cannot be detached (`database name is locked`). As in SQLite, `ROLLBACK`
does not undo an `ATTACH`, a name in use (`main`, `temp`, any database) cannot be taken
again, and a handle attaches 10 databases at most. Attached databases are not part of
the handle's own metadata: `flatql.database_list` shows them with `origin = 'attach'`.

A database ATTACHed cannot be ATTACHed again under another name, nor `main` under any:
`database path is already open in this session`. Two handles of one database in a
session would each commit over the other's files.

The standard's way to another database is SQL/MED: a [flatql_fdw](sql.md#flatql_fdw)
server names it once, in the database's own catalog, and foreign tables map its tables,
by name, to tables of this one. Choose ATTACH for a database a session uses for a while
by its own names; flatql_fdw for one this database always reaches, whatever opens it,
under names of its own (`IMPORT FOREIGN SCHEMA` maps all its tables at once). Either
commits with the handle's databases atomically; a flatql_fdw server's database is
opened when a statement first uses it and is in no list of the session's databases.

## Declared and inferred tables

A table recorded in the metadata (by `CREATE TABLE`) has declared types and constraints:
reading its file checks every value. A file nobody declared is still a table: its
columns are the keys of its records (or the CSV header) and their types are inferred from
the data (see [Schema and types](schema-and-types.md)), unless the file has a
[`$schema`](schema-and-types.md#a-tables-schema-in-its-file) that gives them.

`CREATE TABLE` on a file that exists but is not recorded **adopts** it: the declaration is
checked against the data, and the statement fails, recording nothing, if a value does
not fit.

## Writing

A statement changes the tables in memory; when it ends (or when `db:transaction`'s
function returns) the changed files are written back, each edited only where rows
changed (see [Tables and files](tables-and-files.md)). A file is written whole to a
hidden temporary file first, then renamed over the old one, so a reader sees the old
file or the new one, never half of one. A statement or transaction that fails writes
nothing. A commit of several files is atomic across a crash too, and checked against
other processes (see [Transactions and concurrency](transactions-and-concurrency.md)).

## Read-only handles

`flatql.open(path, { readonly = true })` never writes or creates a file: writes fail
with `READONLY` (except to `temp`), and the path must exist.
