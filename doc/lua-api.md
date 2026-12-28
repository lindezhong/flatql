# Lua API

```lua
local flatql = require("flatql")
```

## Opening and closing

`flatql.open(path, opts)` returns a database handle, or `nil` and an error. The path is a
directory, one `.json` / `.jsonc` / `.csv` / `.yaml` / `.yml` file, an Excel workbook (`.xlsx` /
`.xlsm`), or `":memory:"` (see [Databases](databases.md)). A path that does not exist and has no
extension is a directory made at the first write.

| Option | |
|---|---|
| `readonly` | `true`: never write, never create a file (writes fail with `READONLY`; `temp` still takes them); the path must exist |
| `format` | the format of new tables without `USING`: `"json"` (the default), `"csv"`, `"yaml"`, ... |
| `meta` | one file's metadata directory (default `.<file>.flatql/` beside it) |
| `busy_timeout` | milliseconds to wait for another process's commit before `BUSY` (default 0) |
| `cache_size` | KiB of tables to keep in memory, estimated (0, the default: no limit; [Performance](performance-and-limits.md#memory-and-cache_size)); also `PRAGMA cache_size` |
| `stream_size` | bytes from which a table's file is read as a stream, not into memory (default 8388608, 8 MB; 0: never; [Performance](performance-and-limits.md#large-files-stream_size)); also `PRAGMA stream_size` |
| `work_mem` | KiB of rows a statement keeps in memory, estimated, before it writes them to temporary files (default 16384, 16 MB; 0: no limit, nothing is written; [Performance](performance-and-limits.md#temporary-files-work_mem)); also `PRAGMA work_mem` |
| `isolation_level` | `"read_committed"`, `"repeatable_read"` or `"serializable"`, over the database's own default (`repeatable_read` unless `.flatql/settings.json` says otherwise; see [Transactions and concurrency](transactions-and-concurrency.md#choosing-the-level)) |
| `foreign_keys` | `false`: do not check [foreign keys](sql.md#foreign-keys), `true`: check them, over the database's setting (on unless `.flatql/settings.json` says `foreign_keys` off); also `PRAGMA foreign_keys` |
| `fs` | force a file system backend: `"ffi"`, `"lfs"` or `"stdlib"` (for tests); or an fs table as `require("flatql.fs").open()` returns, to wrap one |
| `three_phase` | `true`: commit with Windows' three-phase protocol on any system (for tests) |
| `clock` | a function returning the time in milliseconds since 1970, for `'now'` and `CURRENT_TIMESTAMP` (for tests; default the system's clock) |
| `on_event` | a function called with each notice, `{ kind = "notice", message }` (an extension declared, ...), and each warning, `{ kind = "warning", message }` (a foreign-data wrapper's commit that failed, ...); without it `db:events()` returns them |
| `flagging` | `true`: a warning event for what each statement uses that is not the standard's SQL, types that do not go together too ([Flagging](sql.md#flagging)); also `PRAGMA flagging` |
| `extension_path` | a directory, or a list of them, to find extensions in, before `FLATQL_EXTENSION_PATH`'s ([Extensions](extensions.md)) |
| `extension_upgrade` | `"manual"`: do not upgrade a declared extension's data when its code is newer; wait for `ALTER EXTENSION ... UPDATE` ([Versions and upgrades](extensions.md#versions-and-upgrades)) |
| `mkdir`, `listdir` | functions to make a directory and list one (`{ names }`), for a backend without them, e.g. from a Neovim plugin's `vim.uv` |

`db:fs_backend()` says which backend a handle uses. `db:cache_stats([schema])` says what
its [cache](performance-and-limits.md#memory-and-cache_size) holds: `{ kib, bytes, tables,
evicted, evicted_cst }`. `db:events()` returns the notices since its last call (when
`on_event` was not given).

`db:close()` closes the handle, rolling back a transaction still open (`BEGIN` without
`COMMIT`); any later call fails with `MISUSE`.

## Running statements

`db:exec(sql, params)` runs every statement of `sql` in order and returns `true`, or
`nil` and an error at the first statement that fails. That statement changes nothing
(but for `OR FAIL`'s rows before the failure, [SQL](sql.md#conflicts-and-upsert)); those
before it stay done. `assert(db:exec(...))` turns the error into a Lua error.

`db:rows(sql, params)` runs one statement (more is `MISUSE`) and returns an iterator over
its rows; it raises its errors. A statement that returns no rows (an `INSERT`) gives an
empty iteration; an `INSERT`, `UPDATE`, `DELETE` or `MERGE` with `RETURNING` gives its
rows, as do `stmt:rows` and the command line (`exec` runs it and drops them), and so does a
cursor's `FETCH` ([cursors](sql.md#cursors)).

```lua
for row in db:rows("SELECT id, title AS t FROM notes WHERE id > ?", { 1 }) do
  print(row.id, row.t, row[1], row[2])
end
```

A row is a table with each value under its column's name and its number. The name is the
`AS` alias, else the column's name, else the expression as written (`count(*)`); when two
columns have the same name, the name gives the first and the number gives each.

`db:changes()` is the number of rows the last `INSERT`, `UPDATE`, `DELETE` or `MERGE` that
ended changed (0 after one that failed), `db:total_changes()` the rows all of them changed since
the handle opened (triggers' and foreign keys' actions included), and
`db:last_insert_rowid()` the `INTEGER PRIMARY KEY` of the last row an `INSERT` added: the
SQL functions `changes()`, `total_changes()` and `last_insert_rowid()`
([Functions](functions.md#connection-functions)).

```lua
assert(db:exec("INSERT INTO notes (title) VALUES ('a'), ('b')"))
print(db:changes(), db:last_insert_rowid()) --> 2   the id of 'b'
```

`exec` and `rows` keep the last 32 SQL texts they parsed: a loop that runs the same text
with other parameters parses it once, and plans a `SELECT` once while the tables it reads
stay as they were.

## Prepared statements

`db:prepare(sql)` parses one statement (more is `MISUSE`) and returns a statement, or
`nil` and an error:

```lua
local find = assert(db:prepare("SELECT title FROM notes WHERE id = ?"))
for _, id in ipairs(ids) do
  local row = find:rows({ id })()
  print(row and row.title)
end
find:close()
```

| Method | |
|---|---|
| `stmt:rows(params)` | its rows, as `db:rows` gives them; raises its errors |
| `stmt:exec(params)` | runs it: `true`, or `nil` and an error |
| `stmt:close()` | forgets it; later calls fail with `MISUSE` |

A `SELECT` is planned once, and again when something it depends on changed: a table's
file changed by another process, a `CREATE`, `DROP` or `USE`, a rollback of one (as SQLite
prepares a statement again on `SQLITE_SCHEMA`). Parameters are read on each run.

SQL's own [`PREPARE` and `EXECUTE`](sql.md#dynamic-sql) keep statements under names, for the
session. They check a statement when it is prepared, `db:prepare` only its syntax; and they
convert each value to the type its place asks for, where the values of `params` stay as they
are: with `WHERE id = ?`, `'1'` is the number 1 by the column's affinity only. In a text of
`PREPARE`, `$1` is the first value; here it is a name.

## Parameters

`?`, `?N`, `:name`, `@name` and `$name` take their values from `params`:

| In SQL | From `params` |
|---|---|
| `?` | the next number: `params[1]`, `params[2]`, ... |
| `?N` | `params[N]` |
| `:name`, `@name`, `$name` | `params.name` (or `params[":name"]`), else its number |

A missing value is NULL. Numbering is SQLite's: a name takes the next number the first
time it appears, and keeps it.

## Values

| SQL | In Lua (rows) | From Lua (parameters) |
|---|---|---|
| NULL | `flatql.NULL` | `flatql.NULL` (or a missing value) |
| INTEGER | a number | a number that is an integer (an integer subtype on Lua 5.3+) |
| REAL | a number | a number that is not an integer (a float on 5.3+); `flatql.real(x)` |
| DECIMAL | its text (`"1.50"`), which a number would round | `flatql.decimal("1.50")`, from text or a number |
| DECFLOAT | its text (`"1.50"`, `"1E+400"`) | its text, which the column or a `CAST` reads |
| TEXT | a string | a string, which must be valid UTF-8 |
| BLOB | a string | `flatql.blob(s)` |
| BOOLEAN | `true` / `false` | `true` / `false` |
| JSON | its text (a string) | a table (encoded as JSON) |
| [XML](sql.md#xml) | its text (a string) | its text, which the column, a `CAST` or `XMLPARSE` reads; bytes in another encoding as `flatql.blob(s)` for `XMLPARSE` |
| [array](sql.md#arrays) | a table of its elements, each as in this table, NULL as `flatql.NULL` | a table, for an array column or in a `CAST` to an array type |
| [multiset](sql.md#multisets) | a table, as an array's | a table, in a `CAST` to a multiset type |
| [row](sql.md#rows) | a table by field name, each as in this table, NULL as `flatql.NULL` | a table by field name, for a row column or in a `CAST` to a row type |
| of a [structured type](sql.md#structured-types) | a table by attribute name, as a row's | a table by attribute name, for a column of the type, beside a value of it or in a `CAST` to it |
| [reference](sql.md#references) | its integer or string | the same, as a parameter for a column of references or beside one |
| DATE, TIME, TIMETZ, TIMESTAMP, TIMESTAMPTZ, INTERVAL | its text, PostgreSQL's (`"2024-01-31 08:00:00+00"`) | its text, which the column or the comparison reads |

A row's numbers do not say whether they were INTEGER or REAL:
`flatql.typeof(row, column)` gives the SQL type (`"integer"`, `"real"`, `"decimal"`,
`"decfloat"`, `"text"`, `"blob"`, `"boolean"`, `"null"`; `"json"`, `"date"`, `"time"`,
`"timetz"`, `"timestamp"`, `"timestamptz"`, `"interval"`, `"array"`, `"multiset"`, `"row"`,
`"xml"`), by name or number.

For JSON, `flatql.json_decode(text)` gives Lua tables (null as `flatql.NULL`; arrays and
objects marked so that `[]` and `{}` stay apart); `flatql.json_array(t)` and
`flatql.json_object(t)` mark a table for a parameter (an empty table is an array).

Integers are exact up to ±(2⁵³−1) on every Lua (5.1 and LuaJIT have only doubles); a
result beyond that is a DECIMAL, an integer parameter beyond it an error (give it as
`flatql.decimal("9007199254740993")`).

A number with a point in SQL is a [decimal](sql.md#exact-decimals), so `SELECT 0.5` gives the
string `"0.5"`, and so does `price * 1.2` of a `DECIMAL` column (of a `REAL` one, a number).
For a number, write `tonumber(v)` in Lua or `CAST(... AS REAL)` in the query.

A value of a distinct or a structured type is what its [transform](sql.md#transforms) makes of it
once the session has named a group (`SET DEFAULT TRANSFORM GROUP 'g'`), and a parameter for one goes
through the group's `TO SQL` function. A statement of `db:prepare` keeps the groups there were.

## Transactions

```lua
db:transaction(function(db)
  for _, t in ipairs(titles) do
    assert(db:exec("INSERT INTO notes (title) VALUES (?)", { t }))
  end
end, { retry = 3 })
```

`db:transaction(fn, opts)` calls `fn(db)`: when it returns, its changes are kept and its
results returned; when it raises, every change it made is undone and the error raised
again. A transaction inside another, or inside SQL's `BEGIN`, is a savepoint: undoing it
keeps the outer one's changes; `COMMIT` and `ROLLBACK` in `fn` fail. `opts.retry` runs
`fn` again when it fails with `BUSY_SNAPSHOT` (another process changed a file it read), at
most that many times. The outermost one fails, undone, while a deferred foreign key has
child rows without a parent ([Transactions and
concurrency](transactions-and-concurrency.md#deferred-foreign-keys)). Its changes reach
the files when the outermost transaction returns ([Transactions and
concurrency](transactions-and-concurrency.md)).

## Databases

`db:use(name)` makes a database the current one, as `USE name`; `db:current()` gives its
name. A `:memory:` handle has `main`, `temp` (`CREATE TEMP TABLE`) and `flatql`, the
metadata (`SELECT * FROM flatql.columns`). `CREATE DATABASE`, `ATTACH` and `DETACH` are SQL
statements ([Databases](databases.md)); a `:memory:` handle can attach a directory or a
file, and a transaction writing to several commits them together.

## Extensions

`extension_path` (a directory or a list) is where `LOAD` and `CREATE EXTENSION` find
extensions, before `FLATQL_EXTENSION_PATH`'s directories; `on_event` receives the notices
they give (`{ kind = "notice", message }`), else `db:events()` returns them.
[Extensions](extensions.md) tells how to use and write them.

`db:restore_backup(id [, db])` puts back the files an extension's upgrade rewrote, as
`flatql.backups` records them ([Backups](extensions.md#backups)): `true`, or `nil` and the
error.

```lua
local db = assert(flatql.open("data", { extension_path = "extensions", on_event = print }))
assert(db:exec("LOAD textkit"))
for row in db:rows("SELECT slugify(title) FROM notes") do print(row[1]) end
```

## Errors

Every error is a `flatql.Error`: a table with `code`, `message`, `sqlstate` and, when it is
about some text, `file`, `line` and `col`; `tostring(err)` gives all but the `sqlstate`.

| code | when |
|---|---|
| `SYNTAX` | the SQL does not parse |
| `ERROR` | a statement cannot run: no such table, column or function, ... |
| `CONSTRAINT` | a NOT NULL, PRIMARY KEY, UNIQUE or CHECK constraint failed |
| `MISMATCH` | a value does not fit its column's type; a non-integer `LIMIT` |
| `UNSUPPORTED` | valid SQL that flatql does not run (a virtual table, plain `EXPLAIN`, an unknown `PRAGMA`) |
| `MISUSE` | the API used wrongly: a closed handle or statement, a bad parameter |
| `RANGE` | a number out of flatql's range (an integer parameter beyond 2⁵³−1) |
| `CANTOPEN` | `flatql.open` was given a path it cannot open |
| `CORRUPT` | a file does not parse, or does not fit its table's declaration; a cut commit |
| `IOERR` | a file operation failed |
| `READONLY` | a write on a read-only handle |
| `BUSY`, `BUSY_SNAPSHOT`, `READONLY_RECOVERY` | another process: see [Transactions and concurrency](transactions-and-concurrency.md#errors) |

`sqlstate` is the standard's SQLSTATE, five characters whose first two are the class; it says
more than `code` about an error of a statement:

```lua
local ok, err = db:exec("INSERT INTO notes (id) VALUES (1)")
if not ok and err.sqlstate == "23505" then print("there is a note 1") end
```

| sqlstate | |
|---|---|
| `22...` | a value is wrong: `22012` division by zero, `22001` text too long, `22003` a number out of range, `22008` a date or time out of range, `22P02` text that is no value of the type, `22030` ... `2203F` of JSON |
| `23...` | a constraint failed: `23502` NOT NULL, `23503` FOREIGN KEY, `23505` UNIQUE or PRIMARY KEY, `23514` CHECK; `44000` a view's `WITH CHECK OPTION` |
| `25...`, `24000`, `34000`, `36001`, `02001`, `0M000`, `3B001` | the state of the transaction, of a cursor, of result sets, a savepoint: `25006` a write in a read-only one |
| `07...`, `26000`, `30000`, `33000`, `3C000` | [dynamic SQL](sql.md#dynamic-sql): the values are not as many as the parameters, there are none, a cursor's statement is no query, a query in a body has no `INTO`, `07002`, `07006` to `0700F` for descriptors; no such statement, a name that is none, one of two cursors |
| `2F002` | a [component procedure](sql.md#table-functions-with-component-procedures) of a table function writes |
| `35000` | [`GET DIAGNOSTICS`](sql.md#get-diagnostics)' condition number: there is no such condition |
| `40001` | the transaction met another process's writes: run it again |
| `42...` | the statement is wrong: `42601` its syntax, `42P01` no such table, `42703` no such column, `42883` no such function; `42000` anything else |
| `0A000` | not supported |
| `2BP01` | other objects depend on it |

The class is the standard's where it has one; the other characters, and the classes the
standard leaves to products (`42P01`, `55000`, `58030` for a file operation, `XX000` for a
failure inside flatql), are PostgreSQL's. A `RAISE(ABORT, ...)` of a trigger is `23000`.

An error of a constraint also says which one, in fields named as PostgreSQL's error fields:

| field | |
|---|---|
| `constraint_name` | the constraint, as `INFORMATION_SCHEMA` has it: the name written, or the one made (`notes_pkey`); a unique index's name |
| `schema_name`, `table_name` | the database and the table; the child table of a foreign key; the view of a `WITH CHECK OPTION`, which has no `constraint_name` |
| `column_name` | the column that was `NULL`, for a NOT NULL |
| `datatype_name` | the domain, for a domain's constraint, which has no table (nor has an assertion: `constraint_name` and `schema_name` only) |

```lua
local ok, err = db:exec("INSERT INTO notes (id) VALUES (1)")
if not ok and err.constraint_name == "notes_pkey" then print("there is a note 1") end
```

They are absent (`nil`) when they do not apply, and from every other error, a `RAISE`'s too.
