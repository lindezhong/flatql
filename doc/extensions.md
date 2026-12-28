# Extensions

An extension adds functions, aggregates, table-valued functions, collations, command-line
output modes, file formats, data types and index types to flatql. It is a directory of Lua
files; flatql runs it only when it is in the search path you give, never from a data
directory.
[example/extensions/](../example/extensions/) has one, `textkit`, and a topic that uses it.

- [Using extensions](#using-extensions): the search path, `LOAD`, `CREATE EXTENSION`
- [Writing an extension](#writing-an-extension): the package, each kind of object, data
  types, index types, table-valued functions
- [File formats](#file-formats): the format interface (flatql_api 1)
- [Versions and upgrades](#versions-and-upgrades): `upgrade/`, `ALTER EXTENSION UPDATE`
- [Backups](#backups): what an upgrade rewrote, `.restore`
- [Checking a package](#checking-a-package): `-check-ext`

## Using extensions

### The search path

flatql looks for an extension `name` in each directory of the search path, in order, as
`<dir>/name/name.control`; the first found is used.

| From | |
|---|---|
| `flatql.open(path, { extension_path = { dir, ... } })` | a directory or a list of them, first |
| `FLATQL_EXTENSION_PATH` | directories separated by `:` (`;` on Windows), after |
| `flatql -ext-dir DIR` | the command line's, as many as given, before the variable |

`flatql.available_extensions` lists what the search path has (its name, version,
comment, `requires`); `flatql.extension_status` what this handle has enabled
([Metadata](metadata.md#computed)).

There is no sandbox: an extension's code can do what any Lua code can. Put in the
search path only what you would `require`.

### `LOAD`: for this session

```sql
LOAD textkit;
SELECT slugify(title) FROM notes;
```

`LOAD` (the command line's `.load`) enables an extension for the handle that ran it:
another handle, another program, the same database opened again later do not see it.
`ROLLBACK` does not undo it. An extension that provides a file format, a data type or an
index type cannot be loaded this way (its files would be tables, its values checked, its
indexes kept, for some readers and not others): declare it.

### `CREATE EXTENSION`: for the database

```sql
CREATE EXTENSION textkit;              -- [IF NOT EXISTS] [VERSION '1.0'] [CASCADE]
DROP EXTENSION textkit;                -- [IF EXISTS] [RESTRICT]
```

`CREATE EXTENSION` records the extension in the database's `.flatql/extensions.json`
(`flatql.extensions`). From then on it is enabled whenever the database is opened, by
whoever opens it, as long as their search path has it; nothing else to pass. `CASCADE`
declares the extensions it `requires` too (without it they must be declared already);
`VERSION` must be the version of the code found. Both statements are part of the
transaction: `ROLLBACK` undoes them.

`DROP EXTENSION` is refused while something uses the extension: a table in its format,
a column or key with its collation, a `CREATE COLLATION` made from it, a DEFAULT, CHECK or
view calling its functions, or another declared extension that `requires` it. Drop those
first (there is no `CASCADE`).

A table or view that uses a `LOAD`ed extension declares it, in the same transaction:
data that needs an extension says so in its database. flatql tells you with a notice
(`on_event`, or `db:events()`; the command line prints `notice: ...`):

```sql
LOAD textkit;
CREATE TABLE words (w TEXT COLLATE natural);
-- notice: extension textkit is now declared in this database (by CREATE TABLE words): it
-- loads whenever the database is opened
```

Declarations belong to a storage unit: a directory (with its subdirectory databases), a
single file (its `.<file>.flatql/`, or the `.flatql/` of the directory it is in), an
attached database (its own).

### When an extension is missing

A declared extension that cannot be enabled (not in the search path, a version the code
cannot upgrade, a `requires` that is itself missing) does not stop the database from
opening. Its other tables work; what needs the extension fails
when used, saying why, as SQLite does with a function that is gone:

```
SELECT * FROM todo;
-- error: no such table: todo (unavailable: extension textkit is not in the search path
-- (none given))
```

`flatql.extension_status` shows it as `unavailable`. A table with a column of its [data
type](#data-types) fails too (`column r.v is of the type semver, which extension typekit
provides: it is not enabled (unavailable: ...)`): its values are not read as another
type. A table in its format fails the same way while the extension waits for an upgrade
([below](#versions-and-upgrades)):

```
SELECT * FROM todo;
-- error: table todo needs extension textkit: extension textkit is to be upgraded from
-- 1.0 to 1.1 (ALTER EXTENSION textkit UPDATE)
```

## Writing an extension

```
textkit/
├── textkit.control                    what it is (never run)
├── lua/flatql/functions/slugify.lua   an object: a file named after it, returning a table
├── lua/flatql/aggregates/geomean.lua
├── lua/flatql/collations/natural.lua
├── lua/flatql/cli/modes/markdown.lua
├── lua/flatql/formats/txt/init.lua    a format: a directory named after its file extension
├── lua/flatql/types/semver/init.lua   a data type: a directory named after it
├── lua/flatql/index_types/trigram/    an index type: the same
├── lua/flatql/table_functions/words.lua  a table-valued function
├── lua/flatql/fdw/lines_fdw_handler.lua  a foreign-data wrapper's handler (or validator)
├── lua/textkit/text.lua               its own modules: require("textkit.text")
└── samples/todo.txt                   files of its formats, for -check-ext
```

### The control file

PostgreSQL's format, `key = 'value'` lines and `#` comments; flatql reads it, never runs
it.

```
comment = 'plain-text notes as a table, and text helpers'
version = '1.0'
flatql_api = 1
requires = 'base'                      # optional: extensions to enable first
compatible = '0.9'                     # optional: data versions this code reads as is
provides = 'formats/txt, functions/slugify, aggregates/geomean, collations/natural'
```

`provides` lists every object, `kind/name`; where directories can be listed, the files
must match it exactly. A name flatql has (`upper`, `nocase`, `json`) or that another
enabled extension provides is refused.

### How its code runs

Objects load when first used. Each package's code runs with globals of its own (reading
through to Lua's), and its `require` finds the package's `lua/<module>.lua` first: an
extension does not change `package.path`, flatql's globals or another extension's.

Values are flatql's (13 in the design): NULL is `ctx.types.NULL` (also `flatql.NULL`), a REAL a
table (`ctx.types.real(x)` makes one), a decimal too (`ctx.types.decimal("1.50")`), a DECFLOAT
too, text a string, an INTEGER a number. `ctx.types` has flatql's conversions: `totext(v)`,
`realvalue(v)` (any value as a Lua number; a decimal's nearest), `numeric(v)` (`"int"` or
`"real"` and the number, `"dec"` and the decimal, `"null"`), ... What a function returns is read
as a parameter is ([Lua API](lua-api.md#values)): `nil` is NULL, a whole number an INTEGER. An
error it raises fails the statement, prefixed with its name (`slugify: ...`).

### Functions

```lua
return {
  nargs = 1,                     -- a count, -1 (any number, at least min_nargs), { 1, 2 }
  deterministic = true,          -- the same result for the same arguments
  returns_null_on_null = true,   -- NULL without calling fn when an argument is NULL
  fn = function(ctx, s)
    return text.slug(ctx.types.totext(s))
  end,
}
```

`ctx.auxdata(i, build)` keeps what `build(value)` makes of argument `i` for the
statement when the argument is a constant (a compiled pattern): SQLite's
`sqlite3_set_auxdata`.

A function that is deterministic except when it reads the clock (`date('now')`) is
`deterministic = false, clock = true`, and calls `ctx.not_pure()` before reading it: that
fails the statement where the result must not change (a CHECK constraint, an index), as
SQLite's `sqlite3NotPureFunc`. An index's expression may use it; a function neither
deterministic nor `clock` (`random()`) is refused there.

`returns = "semver"` makes what it returns values of a [data type](#data-types): each
one goes through the type's `input`, and compares as the type's values do.

### Aggregates

`init(ctx)` gives the first state, `step(ctx, state, ...)` the next one for each row,
`final(ctx, state)` the result; `nargs` as for functions. An aggregate of the name wins
over a function of it when both take the count of arguments given (`max(x)` and
`max(x, y)`), as in SQLite.

For a window whose frame slides, an aggregate may also give `inverse(ctx, state, ...)`,
the state without a row that leaves the frame (called with the arguments that row was
stepped with), and `value(ctx, state)`, the current result, the state kept for more rows
(SQLite's xInverse and xValue); both or neither. `inverse` may return nil when it cannot
take the row out exactly: the frame is then computed again from its rows. Without them
each frame is computed from its rows.

```lua
-- lua/flatql/aggregates/lensum.lua: the total length of the strings
return {
  nargs = 1,
  init = function() return 0 end,
  step = function(_, n, s) return n + (type(s) == "string" and #s or 0) end,
  inverse = function(_, n, s) return n - (type(s) == "string" and #s or 0) end,
  value = function(_, n) return n end,
  final = function(_, n) return n end,
}
```

### Collations

`compare(a, b)` returns a negative number, 0 or a positive number for two texts; `key(s)`
is a string equal for two texts exactly when `compare` gives 0 (GROUP BY, DISTINCT and
UNIQUE hash it). `-check-ext` tests that the two agree.

### Data types

A data type (`types/semver/init.lua`) is a name columns are declared with, `v semver` or
`price decimal(10, 2)`: its values are stored as one of flatql's types and checked, made
canonical and compared by the extension.

```lua
return {
  storage = "TEXT",              -- INTEGER, REAL, DECIMAL, DECFLOAT, TEXT, BOOLEAN, JSON, BLOB
  params = function(args)        -- optional: decimal(10, 2) gives { 10, 2 }
    return { p = args[1], s = args[2] or 0 }  -- (an error refuses the declaration)
  end,
  input = function(v, params, ctx)  -- required: the canonical value, or an error
    return canonical(v)
  end,
  compare = function(a, b) ... end, -- optional, TEXT storage only: as a collation's
  key = function(s) ... end,        -- with compare: equal for equal values
  to_text = function(v, params) ... end,  -- optional: CAST(v AS TEXT)
}
```

- **Values.** Every value written (INSERT, UPDATE, a DEFAULT, a column changed to the
  type) and every value read from a file goes through `input` after it is converted to
  `storage`; an error fails the statement (`cannot store nope in semver column r.v:
  semver: not a version: nope`) or the read (at its record). In a query the values are
  the storage type's: `typeof(v)` is `text`, and the file holds what `input` returned.
- **Comparisons.** `compare` and `key` order and group the type's values as a collation
  does, over the column's own collation (an explicit `COLLATE` still wins): `=`, `<`,
  `BETWEEN`, `IN`, ORDER BY, GROUP BY, DISTINCT, `min` / `max`, joins and indexes. An
  index on the column records the collation `type:semver`. A constant or a parameter
  compared with the type's values goes through `input` first: `v = 'v1.2.0'` finds
  `1.2.0`.
- **CAST.** `CAST(x AS semver)` is `CAST(x AS TEXT)` (its storage) then `input`;
  `CAST(v AS TEXT)` of the type's values is `to_text` when it has one.
- **Declared only.** A data type changes what data means, so its extension is enabled by
  `CREATE EXTENSION`, never `LOAD`. A table with a column of the type depends on it
  (`DROP EXTENSION` is refused); `flatql.columns.type_extension` names it. When the
  extension cannot be enabled, the table fails when used, as one in a missing format
  does. `CREATE EXTENSION` is refused while a column is already declared with one of
  its type names (its values were read as another type until then).

The command line shows the storage values; `to_text` is for `CAST`. Without `params`, a
type given arguments (`semver(1)`) is refused.

### Index types

An index type (`index_types/trigram/init.lua`) is what `CREATE INDEX ... USING trigram`
keeps: flatql's own `ordered` and `hash` are index types too
(`lua/flatql/index_types/`), with the same interface. The index lives in memory, made
from the rows when the table is first read and kept by every write, as flatql's are.

```lua
return {
  unique = false,                 -- may it be UNIQUE (the core checks the constraint)
  ordered = false,                -- ranges and ORDER BY: then scan is needed
  lossy = true,                   -- lookup gives candidates (the WHERE checks them anyway)
  operators = { "LIKE" },         -- "=", "<"..., "LIKE", "GLOB", "SIMILAR", a function's name
  build = function(ctx, rows) return idx end,  -- the index's rows, in the table's order
  insert = function(ctx, idx, row) end,
  delete = function(ctx, idx, row) end,
  lookup = function(ctx, idx, op, value) return rows end,  -- any order
  cost = function(ctx, idx, op, value, nrows) return rows end,  -- optional
  count = function(ctx, idx, eq, range) return n end,  -- optional
  -- ordered only: scan(ctx, idx, eq, range) -> list, first, last; flush(ctx, idx, all)
}
```

`flush(ctx, idx, all)` applies the writes an ordered type deferred: with `all` true every
one (before the core numbers the rows again: `ctx.place` of a removed row is then no
longer its place); else as much as its next `scan` needs.

- **The core keeps the key.** A row's key is its terms' values (columns or expressions);
  a partial index's `WHERE` decides which rows `build` / `insert` / `delete` see. `ctx`
  gives `ctx.value(row, n)` (term `n`), `ctx.compare(a, b, n)` (two values by term `n`'s
  collation), `ctx.key(row)` and `ctx.key_of(values)` (a string equal for equal keys, nil
  with a NULL), `ctx.less()` (a comparator of rows in the key's order, ties in the
  table's), `ctx.place(row)` (a number growing with the row's place in the table),
  `ctx.desc`, `ctx.nterms`, `ctx.unique` and `ctx.map` (a UNIQUE index's key -> row).
- **Lookups.** `op` is `=` with the key's values (none NULL), or one of `operators` with
  the value the `WHERE` compares with: `title LIKE '%flat%'` is `lookup(ctx, idx, "LIKE",
  "%flat%")`, `f(x, v)` is `lookup(ctx, idx, "F", v)` for an index on `x`. The rows it
  gives are put in the table's order and checked against the whole `WHERE`, so a lossy
  type may give more. `cost` returning at least `nrows` makes the query scan instead.
- **Counting.** When indexes serve a `WHERE` alike, the planner reads the one giving the
  fewest rows for the query's values: `count` says about how many `lookup` (`=`, `eq` the
  key's values) or `scan` (`eq` the first values, `range` the next one's) would give,
  without making them. A type without `count` loses to one with it.
- **Declared only.** Like a data type, it is enabled with `CREATE EXTENSION`; a table with
  an index of the type keeps it from being dropped, and when it cannot be enabled the
  table fails when used (`index nt is of the type trigram, which no enabled extension
  provides`). `UNIQUE` needs `unique = true`.

### Table-valued functions

```lua
-- SELECT word FROM words('call the plumber') WHERE pos > 1
return {
  columns = { "word", "pos" },   -- its columns
  params = { "text" },           -- its arguments, hidden columns: words(x), words WHERE text = x
  rows = function(ctx, args)
    local out = {}
    for w in ctx.types.totext(args[1]):gmatch("%w+") do
      out[#out + 1] = { w, #out + 1 }
    end
    return out                   -- a list of rows, or an iterator giving them
  end,
}
```

`args[i]` is the i-th parameter's value, `nil` when it is not given (an argument NULL is
`ctx.types.NULL`). A row lists its columns' values, Lua values read as a function's
result is; a parameter's column it leaves out is its argument. `check(ctx, given)`, when
there is one, runs when the statement is planned, `given[i]` true for each parameter
given: it raises to refuse a call (`first argument missing`). `ctx.constraints` lists
WHERE's comparisons of its columns with a value (`{ column, op, value }`, `op` one of `=`,
`<`, `<=`, `>`, `>=`), to make fewer rows with: WHERE still checks every row. A comparison
with another table function's column is listed only when that function is earlier in FROM
and reads no table, and one with a `LATERAL` subquery's column that reads a table is not
(two joined on their columns would otherwise wait for each other). Its
rows are made again for each row of the tables its arguments read.

### Polymorphic table functions

([In SQL](sql.md#table-functions-with-component-procedures) one is made of procedures.)
A table-valued function becomes
[polymorphic](sql.md#polymorphic-table-functions) when one of its `params` is a table, or its
`columns` a function:

```lua
-- SELECT * FROM TABLE (unpivot(TABLE (orders) PARTITION BY id))
return {
  columns = { { name = "field", type = "text" }, { name = "value", type = "text" } },
  params = { { name = "t", table = true } },
  rows = function(ctx, args)     -- once for each partition
    local t, out = args[1], {}
    for _, row in ipairs(t.rows) do
      for i, c in ipairs(t.columns) do
        if row[i] ~= ctx.types.NULL then
          out[#out + 1] = { c.name, ctx.types.totext(row[i]) }
        end
      end
    end
    return out
  end,
}
```

- **`params`**: a name, or a table with `name` and

  | Field | |
  |---|---|
  | `table = true` | the argument is a table |
  | `semantics` | of a table: `"set"` (the default), its partitions one by one; `"row"`, the rows one by one: no `PARTITION BY` or `ORDER BY`. One table at most |
  | `pass_through = true` | of a table: all its columns are in the result, below |
  | `empty` | of a table: `"keep"` (the default), the function runs for an empty one too; `"prune"`, it does not. A call may say otherwise (`PRUNE \| KEEP WHEN EMPTY`). With row semantics it is always `"prune"` |
  | `descriptor = true` | the argument is a list of columns |
  | `default` | of a value or a descriptor: what it is when left out. Without one it must be given |

- **`columns`**: names, or `{ name =, type = }`, whose values are converted to the type. As a
  function, `columns(ctx, args)` gives that list when a query is planned. There `args[i]` is a
  value only if the argument is a constant (`nil` otherwise), and a table has no `rows` yet. It
  raises to refuse the call; it may run again for the same query, after a `CREATE` or `ALTER`.
- **A table argument** is `{ columns = { { name, type } }, partition = { names }, order = { { name,
  desc, nulls_first } }, rows = { { values } } }`: the values of a row in the order of `columns`, an
  SQL NULL as `ctx.types.NULL`. A column of a query may have no `type`. The rows are copies.
- **A descriptor argument** is a list of `{ name, type }`, the `type` only if one was written, or
  `ctx.types.NULL`. `columns` may give it back as the function's own columns.
- **`rows(ctx, args)`** runs for each partition, or for each combination of the partitions of
  several tables. It gives the function's own columns, as a list or an iterator. The columns of
  `PARTITION BY` are added to each row.
- **Passing rows through**: a row has, under the parameter's name, one of the rows of `rows` it
  got; the engine adds that row's columns, or `NULL`s when there is none. `columns` may then be
  `{}`:

  ```lua
  -- SELECT * FROM TABLE (top_rows(TABLE (orders) PARTITION BY customer ORDER BY total DESC, 3))
  return {
    columns = {},
    params = { { name = "t", table = true, pass_through = true, empty = "prune" }, "n" },
    rows = function(ctx, args)
      local out = {}
      for i = 1, math.min(args[2], #args[1].rows) do
        out[i] = { t = args[1].rows[i] }
      end
      return out
    end,
  }
  ```
- Such a function has no hidden columns: WHERE gives it no arguments, and there is no
  `ctx.constraints`. `check(ctx, given)` is as above.

### Foreign-data wrappers

A [foreign-data wrapper](sql.md#foreign-data-sqlmed) names Lua modules of the kind `fdw`
as its handler and validator, as PostgreSQL names functions: `CREATE FOREIGN DATA WRAPPER
kv VALIDATOR kv_validator` finds `fdw/kv_validator.lua` (built in, or an enabled
extension's; `function kv_validator() does not exist` otherwise). A validator has
`validate`:

```lua
-- CREATE SERVER s FOREIGN DATA WRAPPER kv OPTIONS (dir 'data')
return {
  validate = function(options, context, ctx)
    -- options: { { name, value } } in order; context: "wrapper", "server",
    -- "user mapping", "foreign table" or "column"
    local valid = context == "server" and { "dir" } or {}
    for _, o in ipairs(options) do
      if not (context == "server" and o[1] == "dir") then
        ctx.invalid(o[1], valid) -- PostgreSQL's error, with its hint
      end
    end
  end,
}
```

It raises to refuse the options (`E.raise` or a plain `error`); `ctx.invalid(name, valid)`
raises PostgreSQL's `invalid option "x"` with the closest valid name, `ctx.boolean(name,
value)` reads a Boolean option (`true`, `on`, `yes`, `1`, ...) or raises `name requires a
Boolean value`, `ctx.map` is the options by name and `ctx.realm` the handle's realm. It
runs on every `CREATE` and on `ALTER ... OPTIONS`, with all the object's options after the
change. A module of the kind with neither `validate` nor `scan` is refused when loaded.

A handler (PostgreSQL's `FdwRoutine`, `fdwapi.h`, reduced to what flatql runs) reads and
writes a [foreign table](sql.md#foreign-tables)'s rows. textkit's
`fdw/lines_fdw_handler.lua` is a complete one; in short:

```lua
return {
  scan = function(ctx, quals)      -- required: the rows, at each statement
    return { { 1, "a" }, { id = 2, name = "b" } } -- a list, or an iterator of rows
  end,
  insert = function(ctx, values) end,      -- optional: the row as stored, or nil
  update = function(ctx, old, values) end, -- optional: old is the row scan gave
  delete = function(ctx, old) end,         -- optional
  begin = function(ctx) end,               -- optional, as the others below
  updatable = function(ctx) return true end,
  explain = function(ctx) return "Remote: x" end,
  import = function(ctx, stmt) return { "CREATE FOREIGN TABLE ..." } end,
}
```

- `ctx`: `wrapper`, `server`, `schema` and `table` (names); `columns` (`{ name, type,
  options }` each), `names` (the columns' names, in order); `options.wrapper`, `.server`,
  `.user_mapping` (the one that applies, else nil) and `.table`, each the options by
  name; `types` (flatql.types: `NULL`, `totext`, ...) and `realm`; `dir`, the directory
  of the table's database (`main`'s for `temp`, nil in memory), and `read_file(name)`, a
  file's text and path through the handle's file system (a relative name: `dir`'s;
  PostgreSQL's `could not open file` when it cannot), as the built-in `file_fdw_handler`
  reads.
- `scan(ctx, quals)` gives each row as a table: its values in the columns' order, or by
  column name. Values are Lua values or flatql's (`types`); a missing one is NULL. Each
  is converted to its column's type as a file's is (`cannot store TEXT value in INTEGER
  column t.id` when it does not convert); a generated column's is computed here.
  `quals` are `WHERE`'s comparisons of a column with a value, `{ column = "id", op = "=",
  value = 1 }` (op `=`, `<`, `<=`, `>`, `>=`): the wrapper may give fewer rows with them,
  or ignore them; `WHERE` still checks every row. Each is of the BINARY collation (text
  compared byte by byte), its value converted as the column compares it (`15` for `id =
  '15'` on an `INTEGER` column, `'15'` for `name = 15` on a `TEXT` one): a wrapper
  compares it with the source's value converted to the column's type.
- `insert(ctx, values)` gets the new row's values in the columns' order (defaults and
  generated columns computed); `update(ctx, old, values)` and `delete(ctx, old)` get
  `old`, the very table `scan` gave for the row, by which the wrapper finds it. A table
  `insert` or `update` returns is the row as stored (read as `scan`'s are), which
  `RETURNING` shows. Without one of them, that statement is PostgreSQL's `cannot insert
  into foreign table "t"` (`update`, `delete from`).
- Transaction hooks, each `(ctx)` and optional, for each server the transaction used:
  `begin` (when first used, then `savepoint` for each savepoint open, as postgres_fdw),
  `savepoint`, `release` and `rollback_to` (`(ctx, name)`, the name in lower case), then
  `pre_commit` before flatql writes its files (raising fails the commit and undoes the
  transaction) and `commit` after, or `abort`. An error raised by `commit` or `abort` is a
  warning: it is too late to fail. flatql does not undo what a wrapper did: a statement
  that fails after a write through the wrapper calls `abort` (as an inner
  `db:transaction()` that fails), and the wrapper is used again (`begin`) by the next
  statement.
- `updatable(ctx)` (postgres_fdw's `IsForeignRelUpdatable`), when there is one, says
  whether the table is written at all: false makes `INSERT`, `UPDATE` and `DELETE` the
  errors above, as a missing `insert` does.
- `explain(ctx)` is the text in parentheses after `SCAN t FOREIGN TABLE` in `EXPLAIN QUERY
  PLAN`.
- `import(ctx, stmt)` runs [`IMPORT FOREIGN SCHEMA`](sql.md#import-foreign-schema) (PG's
  `ImportForeignSchema`): `ctx` is the server's (no table), `stmt` is `{ remote_schema,
  list_type ("limit", "except" or nil), tables (names), options (by name) }`. It returns
  `CREATE FOREIGN TABLE` statements (a list of texts), each for the statement's server;
  flatql keeps those `LIMIT TO` and `EXCEPT` select, and creates them in the statement's
  database. It checks its `options` itself (`invalid option "x"`). Without one, the
  statement is `foreign-data wrapper "w" does not support IMPORT FOREIGN SCHEMA`.
- An error a handler raises with `error("...")` is the statement's, named after the
  wrapper (`lines: ...`), as other extension code's.

### Output modes

`header(names, opts)`, `row(values, opts)` and `footer(opts)` return text for the
command line to print; `always_header = true` prints the header without `.headers on`.
`opts` has `names`, `separator`, `nullvalue`, `text(v)` (a value as the command line
shows it) and `state` (a table for the mode's own use during one result).

## File formats

A format makes the files of one extension (`formats/txt/` for `notes.txt`) tables. It
says how its files are read and how changes go back, at one of three levels:

| `level` | A commit | Needs |
|---|---|---|
| `cst` | edits the file in place: only the records that changed, everything else byte for byte | `decode`, `parse`, `serialize`, `encode_value`, `new_record`, `new_field`, `prepare_append`, `new_document` |
| `rewrite` | writes the whole file from the rows | `decode`, `encode` |
| `readonly` | fails with `READONLY`; the table is read | `decode` |

- `decode(text, ctx)` returns `{ columns = { names }, rows = { { [name] = value } } }`,
  a missing key a missing value; `ctx.file`, `ctx.options`. `schema`, when the file has one (as
  `parse`'s document: a tree as in jsonvalue.lua), gives an undeclared table [its
  columns](schema-and-types.md#a-tables-schema-in-its-file).
- `infer`: `"text"` when every value is text and types come from inference or the
  declaration (as CSV), `"typed"` when the file has types of its own (as JSON).
- `options = { comment = { type = "TEXT", default = "#" } }` declares what `WITH (...)`
  may set (TEXT, INTEGER, BOOLEAN); anything else is refused at `CREATE TABLE`.
  `values = { "self", "none" }` lists the ones a TEXT option takes.
- `rewrite`: `encode(columns, rows, ctx)` returns the file's text; `rows` are lists of
  values by column number.

A `cst` format parses into flatql's concrete syntax tree (document → records → fields →
values, ARCHITECTURE.md#storage-and-cst) whose text, concatenated, is the file again
exactly; flatql then edits it:

| Hook | Does |
|---|---|
| `parse(text, ctx)` | the document: `{ head, records, tail, columns, ... }`; a record `{ lead, parts, sep, trail }`, a field `{ key, parts, value }`, a value `{ text, kind, data }` |
| `serialize(doc)` | the text (`serialize(parse(t)) == t`) |
| `classify(value)` | what a value is: `"string"`, `"number"` (its literal), `"null"`, `"true"`, `"false"`, `"json"` (JSON text) or `"tree"` |
| `encode_value(doc, kind, data, old)` | the literal of a new value: `text, kind, data`; kinds `null`, `true`, `false`, `number`, `string`, and `nonfinite` / `json` / `tree` as below |
| `new_record(doc, columns, literals)` | a new record of those literals |
| `prepare_append(doc)` | what the file needs before a record is appended (a separator, a line ending) |
| `new_field(doc, rec, key, text, kind, data)` | a value for a key a record lacks: the parts to insert and the field |
| `new_document(columns, ctx)` | an empty document, for `CREATE TABLE ... USING`; `ctx.itself`: what a `$schema` that names the file is |
| `describe(head, tail, members)` | optional, for a document with a `schema` (as `decode`'s): the text before and after the records, with other `members`: a list of `{ key, tree }`, `{ key, false }` for none; returns both. flatql calls it when the table's structure changes, and only for documents that have a `schema` |
| `vacuum(doc, columns, ctx)` | optional, for `VACUUM`: a new, empty document in the canonical layout (the old one's line ending, BOM, comments before and after its records), and optionally `finish(olds)`, called once the rows are appended to it, `olds[i]` the old record of new record `i` (or `false`): it moves each one's comments; without the hook `VACUUM` leaves the files as they are |
| `alter(doc, op)` | optional, for `ALTER TABLE`: `op` is `{ op = "rename", old, new }`, `{ op = "drop", name }` or `{ op = "add", name, literal }` (the `DEFAULT`'s); change every record (codec/cst.lua's `rename_key` and `drop_key` do most of it); return `false` when the text stays as it is |

`nonfinite = "literal"` gets NaN and infinities as `nonfinite` (`"nan"`, `"inf"`,
`"-inf"`), `"text"` writes them as text; without it they cannot be written. `nested =
"tree"` gets JSON values as decoded trees, else as JSON text. A hook's error fails the
statement as `format txt: message`: `CORRUPT` when reading, `MISMATCH` for a value it
cannot hold. textkit's
[`txt`](../example/extensions/textkit/lua/flatql/formats/txt/init.lua) is a complete `cst`
format in 150 lines.

## Versions and upgrades

The data records the version of each extension it was declared with
(`flatql.extensions.extversion`); the code in the search path has its own (`version` in
the control file). When a database is opened and the two differ:

| When | flatql |
|---|---|
| the data's version is in the code's `compatible` | uses it as it is |
| the extension only provides functions, aggregates and output modes | uses it as it is, with a notice |
| a path of upgrade steps leads from the data's version to the code's | upgrades the data, with a notice |
| ... but the handle is read-only, or opened with `extension_upgrade = "manual"` | waits: its tables fail until `ALTER EXTENSION x UPDATE` |
| the only paths go through a downgrade step | waits, as above |
| no path | the extension is `unavailable` |

An upgrade step is a directory `upgrade/<from>--<to>/` of the package (a version name has
no `--` and neither starts nor ends with `-`) whose `init.lua` returns:

```lua
return {
  downgrade = false,               -- true: taken only by ALTER EXTENSION, with a warning
  row = function(row, ctx)         -- each row, by column name: the new row, or nil to
    row.title = row.title:gsub("^todo:", "TODO:")      -- delete it
    return row
  end,
  decode_old = function(text, ctx) -- when the format's text changed: the old text read
    return ctx.require("old").decode(text, ctx)       -- as decode would (upgrade/<step>/old.lua)
  end,
}
```

The path is the one of fewest steps (PostgreSQL's rule: between two equally short ones, the
one through the version whose name sorts first); a `compatible` version costs no step.
Every step's `row` runs in turn, on every table in a format the extension provides; the
new rows are checked as an INSERT's (types, NOT NULL, CHECK, UNIQUE). The upgrade is one
transaction, holding the database's exclusive lock: changed records are edited in place
(a `cst` format; the file whole when a step has `decode_old`), `extversion` is set, and
all of it commits together with a [backup](#backups) of the files, or, on the first error
(`upgrading extension x from 1.0 to 2.0: table t, row 3: ...`), nothing changes and the
extension waits.

```sql
ALTER EXTENSION textkit UPDATE;        -- [db.]name, [TO '1.1'] (the code's version)
```

A backend that cannot list directories (`stdlib`) finds the steps in the control file:
`upgrades = '1.0--1.1, 1.1--2.0'`. `flatql.extension_update_paths` shows every path
([Metadata](metadata.md#computed)). An attached database's extensions are not upgraded
when it is attached: `ALTER EXTENSION db.x UPDATE`.

## Backups

An upgrade's commit also writes the files it rewrote as they were, each as
`.<name>.flatql-backup-<id>` in the metadata directory's `backup/` (`.flatql/backup/`, a
subdirectory database's files under its name there, `.flatql/backup/sub/`; a single
file's in `.<file>.flatql/backup/`), and records them in `flatql.backups`: the upgrade and
its backup are on disk together or not at all. A backend that cannot make directories
(`stdlib`) without `backup/` there puts each beside its file, hidden, never a table. A
database keeps the latest `backup_keep` backups of each extension (3;
`PRAGMA backup_keep = 5`, 0 for none); older ones go with the next upgrade.

```sql
SELECT id, extname, from_version, to_version, created, restored FROM flatql.backups;
-- 1|textkit|1.0|1.1|2026-12-08 12:00:00|false
```

`db:restore_backup(1)` (the command line's `.restore 1`) puts the files back and sets the
extension's version to the one they are of, in one commit; what was written to those
tables since the upgrade is lost. It is refused once the data is of another version (a
later upgrade: restore that one's backup first). With the old code in the search path the
tables are as they were; with the new one they wait, and opening the database does not
upgrade them again by itself (the same step made the data you undid): run
`ALTER EXTENSION x UPDATE` when its code is fixed.

## Checking a package

```
$ flatql -check-ext example/extensions/textkit
textkit 1.0 (flatql_api 1): 10 objects, 3 samples, 0 problems
```

`-check-ext DIR` (`require("flatql.extension").check(dir)` from Lua) reads the control
file, matches `provides` with the files, loads every object and checks it has what its
kind needs; a format reads each of `samples/*.<ext>` and writes it back (`cst`: the same
bytes; `rewrite`: the same rows); a collation's `key` is compared with its `compare` on
generated strings (a data type's and an index type's are not checked beyond what they
must have). Each
problem is a line; the exit status is 1 when there is one.
