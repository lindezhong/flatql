# Command line

`flatql` is to flatql what `sqlite3` is to SQLite: a shell for SQL on a database, with
dot commands and output modes. It needs no install beyond the library: run `bin/flatql`
from a checkout (LuaJIT; any Lua 5.1-5.4 works too, see [Terminals](#terminals)).

```
flatql [OPTIONS] [PATH] [SQL | .COMMAND]...
```

`PATH` is a directory, one `.json` / `.jsonc` / `.csv` / `.yaml` / `.yml` file, an Excel workbook
(`.xlsx` / `.xlsm`), or `:memory:` (the default), as for
[`flatql.open`](lua-api.md#opening-and-closing).

```sh
flatql mydb                                   # a REPL on the directory mydb/
flatql mydb "SELECT count(*) FROM notes"      # run, print, exit
flatql users.csv "SELECT * FROM users"        # one file: one table
flatql shop.xlsx "SELECT * FROM orders"       # a workbook: a table per sheet
flatql -json mydb "SELECT * FROM notes"       # another output mode
echo "SELECT 1;" | flatql mydb                # statements from stdin
flatql -readonly mydb                         # never writes a file
```

With SQL or dot commands after the path, flatql runs them in order and exits; the first
that fails ends it, with status 1. Without them it reads stdin: on a terminal a REPL with
prompts, otherwise one statement after another, each error reported with its line
(`Error: near line 3: no such column: x`) and the rest still run, unless `-bail`. The
status is 1 when anything failed.

A statement ends at a semicolon outside strings, quoted names and comments (SQLite's
`sqlite3_complete`), so it may span lines; the prompt then shows `   ...>`. The prompt
names the current database when it is not `main`: `flatql(sales)>`.

## Options

| Option | |
|---|---|
| `-bail` | stop at the first error |
| `-batch` | no banner and no prompts, even on a terminal |
| `-cmd COMMAND` | run COMMAND (SQL or a dot command) first |
| `-csv`, `-json`, `-line`, `-list`, `-table`, `-yaml` | the output mode |
| `-check-ext DIR` | check the extension package DIR ([Extensions](extensions.md#checking-a-package)) and exit |
| `-ext-dir DIR` | look for extensions in DIR (again for more directories, in that order) before `FLATQL_EXTENSION_PATH` |
| `-format FORMAT` | the format of new tables without `USING` (default `json`) |
| `-header`, `-noheader` | column names on or off (list and csv modes) |
| `-help`, `-version` | |
| `-interactive` | banner and prompts, even when stdin is not a terminal |
| `-meta DIR` | one file's metadata directory (default `.FILE.flatql/` beside it) |
| `-nullvalue TEXT` | the text of NULL (default empty) |
| `-readonly` | open read-only: writes fail with `READONLY`, no file is created |
| `-separator SEP` | the list mode's separator (default `\|`) |

An option may be written with one dash or two (`--json`).

## Output modes

`.mode NAME` or the option `-NAME`:

| Mode | Shows |
|---|---|
| `list` (default) | values joined by the separator; names first with `.headers on` |
| `csv` | RFC 4180, as flatql writes CSV files: quotes when needed, `""` for an empty string, nothing for NULL, CRLF |
| `json` | an array with one object per row, one row per line; JSON values as they are, BLOBs in base64 |
| `table` | a grid with the column names on top, as wide as the values (CJK characters count two) |
| `yaml` | a sequence of mappings, as flatql writes YAML files |
| `line` | `name = value` lines, a blank line between rows |

A mode is a descriptor in `lua/flatql/cli/modes/` (`header`, `row`, `footer`); extensions
will add theirs in phase 2.

## Dot commands

A line starting with `.` is a command, not SQL. A command may be shortened to any prefix
that names only it: `.tab` is `.tables`.

| Command | |
|---|---|
| `.databases` | the databases, their paths, `r/w` or `r/o`, the current one |
| `.tables ?PATTERN?` | the tables, views and foreign tables (of the current database by name, others qualified), `LIKE PATTERN` in any case |
| `.schema ?PATTERN?` | the `CREATE TABLE` of each table (`CREATE FOREIGN TABLE ... SERVER s` of a [foreign table](sql.md#foreign-tables), `CREATE MATERIALIZED VIEW` of a [materialized view](sql.md#materialized-views)), then its indexes and triggers; an undeclared table's as `-- inferred from FILE`, or `-- by the $schema of FILE`, and the statement that would declare it |
| `.use NAME` | make NAME the current database (as `USE NAME`) |
| `.open ?--readonly? PATH` | close this database and open PATH |
| `.save PATH` | copy `main` and its other databases (not `temp`, nor attached ones) to a directory database at PATH (made if needed), or to a workbook when PATH ends in `.xlsx`, which has room for `main` only: tables with their rows and indexes, views, triggers, domains, types, routines, casts, collations, XML schemas, assertions, comments, sequences with their values, and the settings. Nothing is computed or fired again. A database that is a workbook is one there too; a workbook's tables saved to a directory's `main` are JSON files. An object of a name PATH has already is an error; foreign tables (a note says so), whose rows are their servers', wrappers and servers are not copied |
| `.import FILE TABLE` | add the rows of a `.json` / `.csv` / `.yaml` file, or of the first sheet of an `.xlsx` that is a table, to TABLE, in one transaction; a new TABLE is created with the types inferred from the file, or as its [`$schema`](schema-and-types.md#a-tables-schema-in-its-file) says |
| `.load NAME` | load the extension NAME for this session (`LOAD NAME`); its output modes join `.mode`'s. Notices (an extension declared by a table that uses it) are printed to stderr as `notice: ...` |
| `.mode ?MODE?` | set (or show) the output mode |
| `.headers on\|off` | column names in list and csv modes |
| `.separator SEP`, `.nullvalue TEXT` | as the options |
| `.output ?FILE?` | write results to FILE; without it, back to the screen |
| `.read FILE` | run the statements and commands of FILE |
| `.restore ID ?DB?` | restore the backup ID of an extension's upgrade (`flatql.backups`; [Extensions](extensions.md#backups)) |
| `.timeout MS` | wait up to MS milliseconds for another process's commit ([busy_timeout](transactions-and-concurrency.md#waiting-busy_timeout)) |
| `.timer on\|off` | the CPU time of each statement |
| `.changes on\|off` | after each line of SQL that did not fail, `changes: N   total_changes: M` (`changes()`, `total_changes()`) |
| `.eqp on\|off` | the [plan](sql.md#explain-query-plan) of each statement before its result, as `EXPLAIN QUERY PLAN` draws it |
| `.print TEXT` | print TEXT |
| `.show` | the current settings |
| `.help` | the list of commands |
| `.quit`, `.exit ?CODE?` | leave (with CODE) |

`.save` turns a `:memory:` session into files:

```
$ flatql
flatql> CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT);
flatql> INSERT INTO notes (title) VALUES ('first');
flatql> .save mydb
```

`mydb/notes.json` now holds the row and `mydb/.flatql/` its declaration.

## Terminals

flatql shows its banner and prompts when stdin is a terminal. Telling that takes the
`ffi` file system backend (LuaJIT); under another Lua, flatql reads stdin as a script:
pass `-interactive` for prompts. Line editing is the terminal's; for history, run it
under `rlwrap flatql`.
