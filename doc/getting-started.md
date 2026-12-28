# Getting started

> The command line is still to come (see [ARCHITECTURE.md](../ARCHITECTURE.md#status));
> from Lua, flatql opens directories, single files and `:memory:`.

## From Lua

flatql is plain Lua: put `lua/` on `package.path` (or install the rock, once released) and
`require` it. It runs on Lua 5.1 to 5.4 and LuaJIT.

```lua
local flatql = require("flatql")

local db = assert(flatql.open("notes"))       -- a directory; made at the first write
assert(db:exec([[
  CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL, done BOOLEAN DEFAULT false);
  INSERT INTO notes (title) VALUES ('write the parser'), ('write the executor');
]]))
assert(db:exec("UPDATE notes SET done = ? WHERE id = ?", { true, 1 }))

for row in db:rows("SELECT id, title FROM notes WHERE NOT done ORDER BY id") do
  print(row.id, row.title) --> 2  write the executor
end
db:close()
```

- `db:exec(sql, params)` runs one or more statements and returns `true`, or `nil` and an
  error: wrap it in `assert` to raise instead.
- `db:rows(sql, params)` runs one statement and iterates its rows; each row is a table by
  column name and by number.
- A statement that fails changes nothing; `db:transaction(fn)` makes several statements
  one change.
- The directory now has `notes.json` (the table: its records in `rows`, after a `$schema` that
  [describes them](tables-and-files.md#a-table-in-an-object)) and `.flatql/` (what `CREATE TABLE`
  declared); edit the records by hand if you like: flatql keeps your layout and comments.

The [Lua API](lua-api.md) chapter has the details, [SQL](sql.md) what flatql understands,
and [Functions](functions.md) the built-in functions.

## Examples

[example/](../example/README.md) has runnable SQL, one topic per directory, with the
result of each statement written under it. To run a topic:

```sh
make example TOPIC=basics
```
