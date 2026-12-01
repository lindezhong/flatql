# Databases

`flatql.open(path)` decides what a database is from its path:

| Path | Database |
|---|---|
| a directory | `main` is the directory, each subdirectory another database |
| a `.json`, `.jsonc`, `.csv`, `.yaml` or `.yml` file | `main` has one table, named after the file |
| `":memory:"` | in memory only, as SQLite's; nothing is read or written |
| missing, without an extension | a directory, made at the first write |

Every handle also has `temp` (in memory: `CREATE TEMP TABLE`) and `flatql`, the
metadata (`flatql.tables`, `flatql.columns`, ...).

## A directory

```
mydb/
├── .flatql/          the metadata: tables.json, columns.json, indexes.json, ...
├── notes.json        main.notes
├── users.csv         main.users
└── sales/            the database "sales"
    └── orders.yaml   sales.orders
```

- A table is a file whose extension is a format; other files, and anything whose name
  starts with `.`, are ignored. A subdirectory is a database (one level deep).
- `SELECT * FROM sales.orders`, or `USE sales` (or `db:use("sales")`) and then
  `SELECT * FROM orders`. Unqualified names look in `temp`, then in the current database.
- Names are case-insensitive for ASCII letters, as in SQLite. Two files that differ only
  in case or extension (`Notes.json` and `notes.csv`), or two such directories, make the
  directory fail to open, as does a subdirectory named `main`, `temp` or `flatql`.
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

## Declared and inferred tables

A table recorded in the metadata (by `CREATE TABLE`) has declared types and constraints:
reading its file checks every value. A file nobody declared is still a table: its
columns are the keys of its records (or the CSV header) and their types are inferred from
the data (see [Schema and types](schema-and-types.md)).

`CREATE TABLE` on a file that exists but is not recorded **adopts** it: the declaration is
checked against the data, and the statement fails, recording nothing, if a value does
not fit.

## Writing

A statement changes the tables in memory; when it ends (or when `db:transaction`'s
function returns) the changed files are written back, each edited only where rows
changed (see [Tables and files](tables-and-files.md)). A file is written whole to a
hidden temporary file first, then renamed over the old one, so a reader sees the old
file or the new one, never half of one. A statement or transaction that fails writes
nothing.

> The commit journal that makes a commit of several files atomic across a crash, and
> the checks against other processes, are the next step (see
> [ARCHITECTURE.md](../ARCHITECTURE.md#status)).

## Read-only handles

`flatql.open(path, { readonly = true })` never writes or creates a file: writes fail
with `READONLY` (except to `temp`), and the path must exist.
