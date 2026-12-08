# Lua API

```lua
local flatql = require("flatql")
```

## Opening and closing

`flatql.open(path, opts)` returns a database handle, or `nil` and an error. The path is a
directory, one `.json` / `.jsonc` / `.csv` / `.yaml` / `.yml` file, or `":memory:"` (see
[Databases](databases.md)). A path that does not exist and has no extension is a
directory made at the first write.

| Option | |
|---|---|
| `readonly` | `true`: never write, never create a file (writes fail with `READONLY`; `temp` still takes them); the path must exist |
| `format` | the format of new tables without `USING`: `"json"` (the default), `"csv"`, `"yaml"`, ... |
| `meta` | one file's metadata directory (default `.<file>.flatql/` beside it) |
| `busy_timeout` | milliseconds to wait for another process's commit before `BUSY` (default 0) |
| `isolation_level` | `"read_committed"`, `"repeatable_read"` or `"serializable"`, over the database's own default (`repeatable_read` unless `.flatql/settings.json` says otherwise; see [Transactions and concurrency](transactions-and-concurrency.md#choosing-the-level)) |
| `fs` | force a file system backend: `"ffi"`, `"lfs"` or `"stdlib"` (for tests); or an fs table as `require("flatql.fs").open()` returns, to wrap one |
| `three_phase` | `true`: commit with Windows' three-phase protocol on any system (for tests) |
| `clock` | a function returning the time in milliseconds since 1970, for `'now'` and `CURRENT_TIMESTAMP` (for tests; default the system's clock) |
| `on_event` | a function called with each notice, `{ kind = "notice", message }` (an extension declared, ...); without it `db:events()` returns them |
| `extension_path` | a directory, or a list of them, to find extensions in, before `FLATQL_EXTENSION_PATH`'s ([Extensions](#extensions)) |
| `mkdir`, `listdir` | functions to make a directory and list one (`{ names }`), for a backend without them, e.g. from a Neovim plugin's `vim.uv` |

`db:fs_backend()` says which backend a handle uses. `db:events()` returns the notices
since its last call (when `on_event` was not given).

`db:close()` closes the handle, rolling back a transaction still open (`BEGIN` without
`COMMIT`); any later call fails with `MISUSE`.

## Running statements

`db:exec(sql, params)` runs every statement of `sql` in order and returns `true`, or
`nil` and an error at the first statement that fails. That statement changes nothing;
those before it stay done. `assert(db:exec(...))` turns the error into a Lua error.

`db:rows(sql, params)` runs one statement (more is `MISUSE`) and returns an iterator over
its rows; it raises its errors. A statement that returns no rows (an `INSERT`) gives an
empty iteration.

```lua
for row in db:rows("SELECT id, title AS t FROM notes WHERE id > ?", { 1 }) do
  print(row.id, row.t, row[1], row[2])
end
```

A row is a table with each value under its column's name and its number. The name is the
`AS` alias, else the column's name, else the expression as written (`count(*)`); when two
columns have the same name, the name gives the first and the number gives each.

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
| TEXT | a string | a string, which must be valid UTF-8 |
| BLOB | a string | `flatql.blob(s)` |
| BOOLEAN | `true` / `false` | `true` / `false` |
| JSON | its text (a string) | a table (encoded as JSON) |

A row's numbers do not say whether they were INTEGER or REAL:
`flatql.typeof(row, column)` gives the SQL type (`"integer"`, `"real"`, `"text"`,
`"blob"`, `"boolean"`, `"null"`), by name or number.

For JSON, `flatql.json_decode(text)` gives Lua tables (null as `flatql.NULL`; arrays and
objects marked so that `[]` and `{}` stay apart); `flatql.json_array(t)` and
`flatql.json_object(t)` mark a table for a parameter (an empty table is an array).

Integers are exact up to ±(2⁵³−1) on every Lua (5.1 and LuaJIT have only doubles); a
result beyond that is a REAL, an integer parameter beyond it an error.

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
most that many times. Its changes reach the files when the outermost transaction returns
([Transactions and concurrency](transactions-and-concurrency.md)).

## Databases

`db:use(name)` makes a database the current one, as `USE name`; `db:current()` gives its
name. A `:memory:` handle has `main`, `temp` (`CREATE TEMP TABLE`) and `flatql`, the
metadata (`SELECT * FROM flatql.columns`). `CREATE DATABASE`, `ATTACH` and `DETACH` are SQL
statements ([Databases](databases.md)); a `:memory:` handle can attach a directory or a
file, and a transaction writing to several commits them together.

## Extensions

An extension is a directory of Lua files that adds functions, aggregates, collations,
command-line output modes and file formats. flatql runs extension code only from the
directories it is given: the `extension_path` option, then `FLATQL_EXTENSION_PATH` (`:`
between directories, `;` on Windows); never from the data directory.

```lua
local db = assert(flatql.open("data", { extension_path = "extensions" }))
assert(db:exec("LOAD strkit"))   -- extensions/strkit/strkit.control
for row in db:rows("SELECT slugify(title) FROM notes") do print(row[1]) end
```

`CREATE EXTENSION name` declares it in the database (`.flatql/extensions.json`): it is
enabled whenever the database is opened, by any program, as long as the search path has
it. `CASCADE` declares what it `requires` too; `VERSION` must be the code's. `DROP
EXTENSION` is refused while a table or view uses it (its format, a collation, a function
of a DEFAULT, CHECK or view) or another declared extension requires it. Both are undone
by `ROLLBACK`. An extension that provides a file format can only be declared: its files
become tables.

`LOAD name` lasts for the handle: another handle does not see it, `ROLLBACK` does not
undo it. A table or view that uses a `LOAD`ed extension declares it, in the same
transaction, with a notice: data that needs an extension says so.

```lua
local db = assert(flatql.open("data", { extension_path = "extensions", on_event = print }))
db:exec("LOAD strkit")
db:exec("CREATE TABLE words (w TEXT COLLATE natural)")
-- {kind = "notice", message = "extension strkit is now declared in this database ..."}
```

Opened without the extension (another machine, no search path), the database still
opens and its other tables work; using what needs it fails, saying why: `no such
collation sequence: natural (unavailable: extension strkit is not in the search path
(none given))`. An extension's code has globals of its own (`_G` read through), and its
`require` finds its own modules first: flatql's `package.path` and globals do not change.
An error raised by an extension function is the statement's error, prefixed with the
function's name (`slugify: ...`). A name flatql already has, or that another loaded
extension provides, is refused. `flatql.extension_status` and
`flatql.available_extensions` list them ([Metadata](metadata.md#computed)).

## Errors

Every error is a `flatql.Error`: a table with `code`, `message` and, when it is about some
text, `file`, `line` and `col`; `tostring(err)` gives all of it.

| code | when |
|---|---|
| `SYNTAX` | the SQL does not parse |
| `ERROR` | a statement cannot run: no such table, column or function, ... |
| `CONSTRAINT` | a NOT NULL, PRIMARY KEY, UNIQUE or CHECK constraint failed |
| `MISMATCH` | a value does not fit its column's type; a non-integer `LIMIT` |
| `UNSUPPORTED` | valid SQL that a later phase of flatql brings |
| `MISUSE` | the API used wrongly: a closed handle or statement, a bad parameter |
| `RANGE` | a number out of flatql's range (an integer parameter beyond 2⁵³−1) |
| `CANTOPEN` | `flatql.open` was given a path it cannot open |
| `CORRUPT` | a file does not parse, or does not fit its table's declaration; a cut commit |
| `IOERR` | a file operation failed |
| `READONLY` | a write on a read-only handle |
| `BUSY`, `BUSY_SNAPSHOT`, `READONLY_RECOVERY` | another process: see [Transactions and concurrency](transactions-and-concurrency.md#errors) |
