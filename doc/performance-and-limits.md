# Performance and limits

flatql keeps a table in memory while you use it and rewrites its whole file when a commit
changes it. That makes it fast for the data people read and edit by hand, from a few
rows to about a hundred thousand per table, and the wrong tool for large or write-heavy
data, where SQLite is the right one.

## What things cost

`make bench` measures them (`bench/flatql_bench.lua`; `make bench TAGS=large` for 100k
rows). A table of six columns (an INTEGER PRIMARY KEY, text, a REAL, an integer, a
boolean, text sometimes missing), on LuaJIT 2.1, one core of an AMD EPYC (Genoa); Lua 5.4
takes about twice as long:

| | 1k rows | 10k rows | 100k rows |
|---|---|---|---|
| file size (json / csv / yaml) | 93 / 37 / 80 KB | 0.96 / 0.39 / 0.83 MB | 9.9 / 4.2 / 8.5 MB |
| open and first query: json | 5 ms | 40 ms | 0.6 s |
| open and first query: csv | 3 ms | 22 ms | 0.35 s |
| open and first query: yaml | 4 ms | 36 ms | 0.6 s |
| a query over every row, after that | 0.1 ms | 0.6 ms | 5 ms; json 240 ms and yaml 340 ms, [read again](#large-files-stream_size) |
| a lookup by primary key | 20 µs | 20 µs | 20 µs |
| UPDATE of one row and its commit: json | 2 ms | 32 ms | 0.25 s |
| the same: csv | 1.8 ms | 13-22 ms | 0.2 s |
| the same: yaml | 3 ms | 40 ms | 0.4 s |
| memory the open table keeps | 0.4-0.6 MB | 5 MB | csv 29 MB; json and yaml none until a lookup by index or a write |

- **Opening** reads and decodes the file. YAML is fastest with a field a line and its values
  plain or quoted: a record with a nested block, a `|` text or in `{...}` takes ten to
  seventeen times as long as such a one, a CSV record with a doubled quote four times. A table only
  read is decoded to its values;
  the first write to it parses it again with the concrete syntax tree that keeps its
  layout (about twice the time of a read and several times the memory, for as long as
  the handle keeps the table).
- **A workbook** (`.xlsx`) is unpacked and its XML read, in Lua: of 1k / 10k rows it opens in 29 /
  250 ms (Lua 5.4: about 2.5 times as long), an `UPDATE` of one row and its commit take 14 / 125 ms,
  a `DELETE` 25 / 290 ms, as every cell below moves. The first write to a table takes 0.8 s for
  10k rows. A commit packs only the sheets that changed.
- **Queries** after the first use what is in memory; each transaction checks first that
  the file did not change (a `stat`, or rereading it without the `ffi` and `lfs`
  backends).
- **A commit** writes every changed file whole: its cost grows with the size of the
  files a transaction changed, not with the number of rows changed. Put many changes in
  one transaction: 1000 INSERTs take 30 ms in one, and 1 to 2 s as 1000 statements that
  each commit.
- **`nextval`** of a [sequence](sql.md#sequences) commits its value file each time, in a
  transaction or not: about 0.17 ms on a tmpfs (LuaJIT), plus a disk's fsync with the
  `ffi` backend. `CACHE 50` takes 50 values a commit: 0.05 ms a value.
- **A commit to several databases** (`ATTACH`) costs each database's commit plus a
  super-journal: an UPDATE of one row in each of two 1k-row json tables commits in 7 to
  10 ms.
- **Indexes** are made when a table is first read (an ordered index sorts its rows: about
  as long as an `ORDER BY` of them) and kept in memory, a few dozen bytes a row each;
  every write updates them. On 100k rows in `:memory:` (LuaJIT), `CREATE INDEX` on an
  integer column takes 180 ms; through it `WHERE a = ?` takes 0.02 ms (1.4 ms by a scan),
  a `BETWEEN` of 100 rows 0.1 ms (1.2 ms), `ORDER BY a LIMIT 10` 0.015 ms (440 ms: a
  sort of every row), `min(a)` 0.03 ms (6 ms); an `UPDATE` of every row takes about
  twice as long with the index as without. Which queries use them: [SQL](sql.md#indexes).
  An extension's [index type](extensions.md#index-types) costs what its callbacks do,
  each call guarded by a `pcall`.
- **[Regular expressions](sql.md#regular-expressions)** take time linear in the text. Over
  20,000 texts of about 45 characters, on LuaJIT (Lua 5.4): `LIKE_REGEX 'AB-7'`, a plain
  text, 32 ms (34 ms); `'[0-9]+$'` 77 ms (370 ms); with a back-reference, which is matched by
  backtracking, `'(\w)\1'` 450 ms (1.1 s). `LIKE '%AB-7%'` takes 5 ms (120 ms).
- **Parsing**: `db:exec` and `db:rows` keep the last 32 SQL texts parsed and planned, and
  `db:prepare` keeps one: 1000 lookups by primary key take 5.3 ms either way, 45 ms with a
  new SQL text each time. A new text costs its parse, some 4 µs for `SELECT 1` and 35 µs for
  a join of two tables on LuaJIT (9 and 125 µs on Lua 5.4), and as much again or more for
  its plan. A `DROP` or a `CREATE FUNCTION` reads the texts of the views and routines of the
  database, to see what depends on it: with 50 views 5 to 8 ms.

### Joins and subqueries

Three tables of 10k rows in `:memory:` (the `#join` benchmarks), on LuaJIT:

| | |
|---|---|
| a 3-table join on plain columns (a hash join each) | 26 ms |
| the same on INTEGER PRIMARY KEYs (probing their index) | 20 ms |
| a LEFT JOIN, 10k rows by 10k | 6 ms |
| two 10k tables and one of 100 rows written last in FROM | 1 ms |
| 300 × 300 rows on `<` (a nested loop: 90,000 pairs) | 16 ms |
| a correlated scalar subquery or EXISTS per row, through a PRIMARY KEY | 20 ms |
| `IN (SELECT ...)` (a hash set), `UNION` of two tables | 20 ms |

- A join of tables is a hash join on each `=` between them (an index probe instead when
  the column leads an index), filtering each table by its own terms first; other
  conditions are checked on each pair. One `=` costs least: its value is the hash's key as
  it is, where two or more are made into a text for each row.
- Inner joins are ordered by the tables' numbers of rows when the query runs: the
  smallest first, then each next the smallest that an `=` ties to those joined. A FROM
  with an outer join keeps its order. The joined rows are made one at a time: memory holds
  the tables, their hashes and what the query keeps (its groups, its sorted or returned
  rows), not what is between two joins, and a `LIMIT` without an `ORDER BY` stops the join.
  When rows of a query would raise different errors, it is the first row's.
- An uncorrelated subquery runs once; a correlated one runs per row, through an index
  when its `WHERE` allows. A join run again in the same statement (in a correlated
  subquery, or each step of a recursive CTE) hashes a table once, while nothing writes
  it: a recursive walk of a 10k-row tree, a join per level, takes 50 ms. The hash is
  dropped when the statement ends.
- `UPDATE ... FROM` is such a join, and so is the choice of the rows an `UPDATE` or
  `DELETE` with `ORDER BY` / `LIMIT` changes: both copy the target's rows for it (and use
  none of its indexes), so they cost a scan of the target even when `WHERE` names a
  primary key.

### Windows, recursive CTEs, UPSERT, RETURNING

The `#sql3` benchmarks, 10k rows in `:memory:`, on LuaJIT (Lua 5.4):

| | |
|---|---|
| `row_number() OVER (ORDER BY v)` | 34 ms (85 ms) |
| a running sum, `PARTITION BY g ORDER BY id` (100 partitions) | 37 ms (100 ms) |
| an 11-row sliding `avg()` (`ROWS BETWEEN 5 PRECEDING AND 5 FOLLOWING`) | 37 ms (92 ms) |
| `sum()` over `RANGE BETWEEN 10 PRECEDING AND CURRENT ROW` on a value | 86 ms (210 ms) |
| `WITH RECURSIVE` counting to 10k / walking a 10k-row tree (a join per level) | 6.5 ms / 53 ms (27 ms / 140 ms) |
| 1000 `INSERT ... ON CONFLICT DO UPDATE`, prepared, half of them updates | 30 ms (81 ms) |
| `UPDATE` of every row / the same with `RETURNING` two columns | 55 ms / 50 ms (105 ms / 110 ms) |

- Each distinct window sorts the rows once, by its PARTITION BY and ORDER BY. Over a
  frame whose start moves (a sliding `ROWS` or a `RANGE` offset), an aggregate with an
  `inverse` steps each row in and out once; `min`, `max` and an extension's aggregate
  without one are computed again for each row from its frame, a cost that grows with the
  frame's width. So does a `sum` or `avg` once a REAL is among the frame's values (its
  rounding would depend on the rows that left: the frame is summed again).
- `first_value`, `last_value` and `nth_value` read one row of a frame, however long; with
  `IGNORE NULLS` or `FROM LAST` all of its rows, for each row.
- `median` and the `percentile` aggregates keep their values: a group's values sorted
  once at its end (N log N), a sliding frame's kept in order, each row entering or
  leaving moving the ones after it (N × the frame's width).
- A recursive CTE reads its queue one row at a time; each step runs the recursive
  `SELECT` again (its joins hashed once, above).
- `RETURNING` costs about the values it returns: the rows are built anyway.
- What a query makes while it runs (a join's hash, the rows of a subquery, a view, a CTE or
  `generate_series`, the set of an `IN`) is let go when the statement ends, though its plan is
  kept for the next run: over 20,000 rows less than 0.1 MB stays (before 0.14.0, 2 to 6.5 MB).

### Indexes, ALTER TABLE, VACUUM

The `#index` and `#sql3b` benchmarks, in `:memory:` unless a file is named, on LuaJIT (Lua
5.4); a query on a plain integer column through an ordered index, and with `NOT INDEXED`:

| | 10k rows | 100k rows |
|---|---|---|
| `WHERE g = 7` (10 rows): index / scan | 0.008 / 0.05 ms (0.03 / 4.2 ms) | 0.012 / 1.0 ms (0.04 / 51 ms) |
| `WHERE v BETWEEN` 1% of the rows: index / scan | 0.03 / 0.07 ms (0.2 / 10 ms) | 0.7 / 1.6 ms (2.3 / 114 ms) |
| `ORDER BY v LIMIT 10`: index / scan (a sort) | 0.012 / 15 ms (0.023 / 48 ms) | 0.014 / 590 ms (0.029 / 990 ms) |
| `WHERE k = 1 AND g = 7`, both indexed (half the rows / 10): index / scan | 0.015 / 0.4 ms (0.06 / 6.9 ms) | 0.016 / 8.5 ms (0.07 / 82 ms) |

| 10k rows | |
|---|---|
| `CREATE INDEX` on two integer columns: ordered / hash | 10 / 16 ms (38 / 22 ms) |
| 1000 INSERTs in a transaction: no index / three (one UNIQUE) | 10.5 / 12.7 ms (18 / 19 ms) |
| `UPDATE` of an indexed column of every row | 100 ms (200 ms) |
| `ALTER TABLE RENAME COLUMN` of a json file, and its commit | 190 ms (480 ms) |
| `VACUUM` of a json / yaml file, and its commit | 160 / 340 ms (560 / 850 ms) |

- An index costs little to keep: a few percent on INSERT, about twice the time of an
  `UPDATE` of the column it is on (the row moves in the ordered list).
- Of two indexes that fit alike, the one with fewer rows for the query's values is read
  (each counts them, a hash index in one step, an ordered one by a binary search):
  above, `g`'s 10 rows, not `k`'s half of the table, whichever index was made first.
  No statistics are kept, so `ANALYZE` has nothing to do.
- `EXPLAIN QUERY PLAN` (or `.eqp on` in the command line) shows whether a query reads
  an index (`SEARCH t USING INDEX i (a=?)`) or every row (`SCAN t`), and what it sorts
  (`USE TEMP B-TREE`): a `SCAN` of a large table where a `WHERE` term is selective is the
  place for an index ([what each line means](sql.md#explain-query-plan)).
- `ALTER TABLE` and `VACUUM` write every line of the file: the cost of a file's first
  write (its concrete syntax tree), the lines edited or made anew, and the commit.

### Triggers, foreign keys, generated columns, table-valued functions

The `#sql6` benchmarks, in `:memory:`, on LuaJIT (Lua 5.4):

| | |
|---|---|
| 1000 one-row INSERTs, prepared, in a transaction: a plain table / with an AFTER INSERT trigger writing a row | 7.2 / 19 ms (16 / 34 ms) |
| the same into a child table (its parent of 10k rows): foreign keys checked / off | 11 / 7.8 ms (23 / 17 ms) |
| `DELETE` of 1000 parents of 10k, each with a child deleted by `ON DELETE CASCADE` | 15 ms (56 ms) |
| `sum()` of a generated column over 10k rows: VIRTUAL / STORED | 1.7 / 1.7 ms (4.5 / 4.6 ms) |
| `json_each` over 1000 JSON arrays of 10 (a lateral join) / `generate_series(1, 100000)` | 12 / 11 ms (39 / 61 ms) |

- A trigger runs its statements as the statement firing it would: an `INSERT` in it costs
  about what one prepared `INSERT` does, for each row.
- A [foreign key](sql.md#foreign-keys) costs a lookup in the parent's index for each
  child row written (a few microseconds on a one-row statement). A parent row deleted,
  or its key changed, reads its child rows through an index whose first columns are the
  key's, else every row of the child table: index the key of a large child table. A table
  no key names pays nothing.
- A `DELETE` from a table with a foreign key (as child or parent) deletes its rows one at
  a time, each row's actions run before the next, but takes them out of the table in one
  pass at its end; with a `DELETE` trigger on the table each row leaves at once, moving
  the rows after it: k rows of a table of n then cost about k × n.
- A VIRTUAL column is computed when read, a STORED one when written (and when its file
  is read); in memory they cost the same to read.
- A table-valued function whose arguments read another table is called once for each of
  that table's rows, and its rows are joined without a hash. `generate_series` without a
  stop counts to 4294967295 unless a LIMIT, or a comparison of `value` with a number in
  `WHERE`, ends it.

### Extensions

The `#ext` benchmarks, on LuaJIT (Lua 5.4):

| | |
|---|---|
| `sum(abs(v))` over 10k rows: `abs` built-in / from an extension | 1.7 ms / 3.0 ms (6.2 ms / 7.3 ms) |
| textkit's `txt` (a `cst` format), 1k lines: open and count / UPDATE one line and commit | 1.5 ms / 1.4 ms (2.3 ms / 3.3 ms) |
| the same, 10k lines | 9.7 ms / 8.9 ms (18 ms / 30 ms) |
| opening a 10k-line `txt` table with a newer textkit: the upgrade of every line, its backup, the commit | 65 ms (90 ms) |
| `ORDER BY` of 10k values: textkit's `semver` (its `compare`) / `TEXT` | 88 ms / 38 ms (154 ms / 79 ms) |
| `WHERE v = 'v3.4.5'` over 10k `semver` values (each compared by the type) | 5.6 ms (11 ms) |
| `LIKE '%item 4242 %'` over 10k lines: textkit's `trigram` index / `NOT INDEXED` | 0.012 ms / 2 ms (0.03 ms / 54 ms) |

- A call into an extension goes through `pcall` and converts its result
  ([Extensions](extensions.md#how-its-code-runs)): about 0.1 µs more per call than a
  built-in on LuaJIT, a few percent of a query's time.
- A data type's `compare` is a Lua call per comparison: a sort of its values takes about
  twice a sort of text. An index type's lookup costs what it does, plus putting its rows
  in the table's order.
- An upgrade costs about a write of every row of the tables it rewrites: each row
  through the steps' hooks, checked, the file edited, plus the backup files in the same
  commit.

### Foreign tables

A [foreign table](sql.md#foreign-tables) keeps no rows: each statement reads them again
through its wrapper (a subquery that reads it for each row of a query, each time). For
[file_fdw](sql.md#file_fdw), on LuaJIT (Lua 5.4), a CSV file of 10k rows of 3 columns:

| | |
|---|---|
| `SELECT count(*)` through file_fdw, each time | 15 ms (50 ms) |
| the same file as a table of the database: opened and counted / counted again | 7 ms (28 ms) / 0.1 ms (3 ms) |

- A file_fdw scan costs about twice what opening the file as a table does, at every statement: the
  file decoded, every value converted. `WHERE` narrows nothing it reads (file_fdw takes
  no quals). Copy a file read often into a table (`CREATE TABLE t AS SELECT * FROM ft`),
  or make it a table of the database.
- An extension's wrapper costs what its `scan` does, plus converting each value; quals it
  uses can spare it rows.

For [flatql_fdw](sql.md#flatql_fdw), a table of 10k rows of 2 INTEGER columns, through a
foreign table and directly, on LuaJIT (Lua 5.4):

| | through flatql_fdw | the table |
|---|---|---|
| `SELECT count(*)` | 5.5 ms (19 ms) | 0.13 ms (2.5 ms) |
| `SELECT * ... WHERE id = 5000` (its key) | 7.0 ms (20 ms) | 0.08 ms (0.03 ms) |
| `UPDATE ... WHERE id = 7`, one row | 12 ms (30 ms) | |
| `UPDATE` of every row | 870 ms (1.06 s) | 59 ms (70 ms) |
| `DELETE` of every row | 710 ms (2.0 s) | 6.1 ms (17 ms) |

- A scan copies every remote row, whatever `WHERE` says: the remote table's indexes are
  not used. A statement that wants a few rows of a large remote table pays for all of
  them; a query of the remote database itself (`ATTACH` it) uses its indexes.
- A write is a statement on the remote table for each row written, parsed and planned
  each time: some 80 µs a row on LuaJIT over the direct one, plus the scan that found
  the rows.

## Memory and `cache_size`

A handle keeps each table it used: by default all of them, for as long as it is open.
`cache_size` bounds that, in KiB (`flatql.open(path, { cache_size = 65536 })`, or `PRAGMA
[db.]cache_size = 65536` for the session; a negative number is taken as its absolute
value, as SQLite's KiB form, and 0 is no limit). Each database directory (`main`, each
attached one) has its own.

- **What a table weighs** is estimated from its file, not measured (`collectgarbage` is
  never called): the text, plus the values at a multiple of it, plus the concrete syntax
  tree once a write made it. The multiples, measured on 10k-row files (the largest of Lua
  5.1, 5.4 and LuaJIT): json 5 and 55, csv 12 and 135, yaml 7 and 75; another format 12
  and 100. A sheet of a workbook is weighed by its own XML, about seven times what it takes in the
  file: 4 and 24. `db:cache_stats()` gives the estimate (`bytes`), the tables held and how
  many were let go.
- **What goes** when the estimate is over: the least recently used tables first lose
  their syntax tree (parsed again from the text at their next write), then their rows
  (read again from the file at their next use). Never a table the open transaction read
  or wrote (its snapshot, its changes), a new table not written yet, `temp` or
  `:memory:`'s tables, or the metadata. So a transaction that reads more than the cache
  holds keeps it all until it ends; the cache is brought back under its size then.
- A table [read as a stream](#large-files-stream_size) is not kept and weighs nothing.
- **What it costs**: a table read again costs its open (above). Ten 1k-row json tables
  counted in turn take 1 ms with every table held and 37 ms with a `cache_size` of three
  of them (`make bench TAGS=cache`; Lua 5.4: 4 ms and 134 ms).

## Large files: `stream_size`

A query of a table whose file has 8 MB or more reads the file as a stream: record by record,
keeping what the query needs of each (its groups, its sorted or returned rows) and not the table.
`stream_size` is that size in bytes (`flatql.open(path, { stream_size = 1048576 })`, or `PRAGMA
[db.]stream_size = 1048576` for the session); 0 streams no file. Results, types, messages and the
order of the rows are those of the table held in memory.

Three tables of a million rows (`l` and `o` of 3 columns, `c` of 2: 44, 118 and 96 MB of csv, json
and yaml), on LuaJIT: the most memory the process had, and the time, the first and the second time
the query runs on a handle.

| | streamed | `stream_size = 0` |
|---|---|---|
| csv: the three joined, a `sum` for each of 1000 groups | 54 MB, 8.5 s / 6.6 s | 1100 MB, 5.5 s / 0.9 s |
| json | 43 MB, 11.5 s / 8.5 s | 1174 MB, 6.6 s / 2.2 s |
| yaml | 43 MB, 8.4 s / 7.0 s | 1103 MB, 3.5 s / 0.8 s |
| csv, json, yaml: `count(*)` of one table | 44, 22, 22 MB; 1.2, 2.1, 1.1 s / 0.2, 0.8, 0.3 s | |

The joins' tables are in [temporary files](#temporary-files-work_mem) here. With a `work_mem` of
0, that is with their hashes in memory, the csv join takes 134 MB and 4.6 s (201 MB when the keys
are far apart, up to 2^50, where these are 1 to a million). On Lua 5.4 the three take 60 MB and
30, 47 and 36 s, then 23, 32 and 27 s; with a `work_mem` of 0 228 to 267 MB and 16, 31 and 22 s,
then 10, 17 and 13 s. SQLite joins the same rows, from a database of its own of 50 MB, in 22 MB
and 1.2 s.

- **The first time** a handle reads the file it is read twice: once to find the types of an
  undeclared table's columns and to check every value and key, as opening a small table does. While
  the file stays as it is that is not done again.
- **Each query reads the file again.** For many queries of one large table on a machine that has
  the memory (the multiples above), set `stream_size` to 0, or let an index answer.
- **An index** (a `PRIMARY KEY`, `UNIQUE`, `CREATE INDEX`) that answers the `WHERE`, the `ORDER BY`
  or a `min`/`max` has the table read into memory, where it stays, as a small one: the next lookups
  take microseconds. So does a join that looks up few rows in it (the table joined first has under a
  hundredth of its rows); a join of many makes a hash of the columns it uses instead (`EXPLAIN
  QUERY PLAN` calls it an `AUTOMATIC INDEX`, as SQLite does its own).
- **Also read into memory**: a table that is written, one that a statement reads for each row of
  another (a correlated subquery), a [cursor](sql.md#cursors)'s, one with generated columns, a
  `WITHOUT OVERLAPS` key or a system-time period; and a file that has something else than one
  record after another: a json file without line breaks between its records, members after `rows` in
  an object with `$schema`, a csv file with quotes in its header, a format of an extension.
- Files are not streamed on Windows, where an open file could not be replaced by a commit, nor with
  the `stdlib` backend, which cannot tell that a file changed.

## The memory of queries

A query keeps the rows it cannot pass on. Peak of the process on LuaJIT, one csv table of a million
rows of three integers (`l` above; the rows of `o` too where it is named), read as a stream, before
and since 0.14.0:

| | 0.13.0 | since |
|---|---|---|
| `SELECT max(id) FROM l` | 477 MB | 42 MB |
| `SELECT * FROM l ORDER BY qty LIMIT 10` | 727 MB | 41 MB |
| `SELECT count(*) FROM (SELECT DISTINCT id FROM l)` | 858 MB | 73 MB |
| `SELECT count(*) FROM l WHERE id IN (SELECT id FROM o)` | 1096 MB | 44 MB |
| `SELECT * FROM l` | 1086 MB | 62 MB |
| `SELECT * FROM l ORDER BY qty` | 1080 MB | 57 MB |
| `SELECT id, count(*) FROM l GROUP BY id` (a million groups) | 1346 MB | 94 MB |

- **Passed on, not kept**: the rows of the only subquery, view, CTE or table function in a `FROM`;
  those of a `UNION ALL` in one; those an `ORDER BY` with a `LIMIT` leaves out.
- **In a [temporary file](#temporary-files-work_mem) when they are many**: the rows an `ORDER BY`
  sorts, those of the groups, `DISTINCT` values, also an aggregate's, and `UNION`, `INTERSECT` and
  `EXCEPT` rows that have no room, those of window functions, the values of an `IN (SELECT ...)`,
  the rows of a large file that is joined on an `=`, and the result that `db:rows`, `stmt:rows`
  and the command line give row by row.
- **Kept in memory until the statement ends**: the values of an `IN (SELECT ...)` but for
  [some](#temporary-files-work_mem), the rows of a subquery that is joined, of a CTE named twice,
  and those a write or a cursor works on.

## Temporary files: `work_mem`

`work_mem` is how much a statement may keep in memory of the rows named above, in KiB: 16384 (16
MB) unless `flatql.open(path, { work_mem = 65536 })` or `PRAGMA work_mem = 65536`, for the
session, says otherwise. It is one limit for the whole statement (PostgreSQL's is for each sort),
of an estimate of the rows' bytes: Lua lets go of memory late, so the process takes two to four
times as much. Beyond it the rows go to a temporary file, a sort's in sorted parts that are merged
at the end, as in SQLite and PostgreSQL. 0 is no limit: nothing is written. Results, their order
and messages are the same with any value. A million rows of csv as above, on LuaJIT:

| `work_mem` | 0 | 65536 | 16384 |
|---|---|---|---|
| `SELECT * FROM l` | 312 MB, 2.4 s | 172 MB, 2.7 s | 62 MB, 2.6 s |
| `SELECT * FROM l ORDER BY qty` | 330 MB, 3.2 s | 178 MB, 4.2 s | 57 MB, 3.3 s |
| `SELECT id, count(*) FROM l GROUP BY id` | 1397 MB, 5.7 s | 292 MB, 7.7 s | 94 MB, 7.6 s |
| `SELECT count(*) FROM (SELECT DISTINCT id FROM l)` | 157 MB, 3.4 s | 163 MB, 3.2 s | 73 MB, 5.4 s |
| `SELECT id FROM l UNION SELECT id + 1000000 FROM l` | 924 MB, 7.6 s | 317 MB, 9.3 s | 74 MB, 6.5 s |
| `SELECT count(DISTINCT id) FROM l` | 157 MB, 2.7 s | 158 MB, 2.8 s | 70 MB, 6.1 s |
| `row_number() OVER (ORDER BY id)`, each row | 610 MB, 4.4 s | 184 MB, 3.1 s | 65 MB, 3.2 s |
| `sum(qty) OVER (PARTITION BY oid % 1000 ORDER BY id)` | 1053 MB, 8.2 s | 146 MB, 4.6 s | 66 MB, 4.0 s |
| `avg(qty) OVER (ORDER BY id ROWS 5 PRECEDING)` | 1705 MB, 10.0 s | 311 MB, 6.8 s | 97 MB, 5.9 s |
| `SELECT count(*) FROM l WHERE id IN (SELECT id FROM o)` | 209 MB, 5.2 s | 45 MB, 4.5 s | 44 MB, 4.4 s |
| the join of three such tables [above](#large-files-stream_size) | 134 MB, 4.6 s | 97 MB, 8.7 s | 54 MB, 8.5 s |

In json and yaml these take 43 to 91 MB with 16384, on Lua 5.4 55 to 92 MB (and 7 to 47 s). The
join pays most for its file, up to twice the time, and `DISTINCT` next; with 300,000 rows in the
table that is joined, or as many groups, the time is within a quarter of that without a limit. On
a machine with the memory, a larger `work_mem` is for such queries, or 0.

- **`GROUP BY`** makes groups in memory while there is room. Then these go on, and the rows of
  other groups are sorted by the `GROUP BY` terms, in the file, so that one more group at a time
  is made of them. A query of a few thousand groups writes nothing. What one group collects
  (`string_agg`, `array_agg`, `median`) stays in memory.
- **`count(DISTINCT x)`** and the other aggregates with `DISTINCT` keep the values seen while
  there is room; then new ones are sorted by group and value, in the file, and each is counted
  once, as in PostgreSQL. The aggregate still gets the values as they first came, for which all
  but `count` are sorted once more. Those of `min` and `max` stay in memory; they need no
  `DISTINCT`.
- **`DISTINCT`** does the same with its values, and `UNION`, `INTERSECT` and `EXCEPT` sort the
  rows of both sides. A `UNION ALL` keeps nothing.
- **Window functions** have the rows sorted by the window's `PARTITION BY` and `ORDER BY`, in the
  file, and one partition at a time in memory. One that has no room itself is computed as its rows
  are read, for `row_number`, `rank`, `dense_rank`, `percent_rank`, `cume_dist`, `ntile`;
  `first_value`, `last_value` and the built-in aggregates over a frame that begins with the
  partition (the default) and ends with it or the current row; any function over a `ROWS` frame of
  at most 1000 rows to each side; `lag` and `lead` by a constant of at most 1000. A partition is
  in memory whole, however large, for the others: a frame with a `RANGE` or `GROUPS` offset or
  `EXCLUDE GROUP` or `TIES`, `nth_value` or `IGNORE NULLS` over a long frame, a row pattern, and
  so is a query with `GROUPING SETS`.
- **A join** on an `=` keeps the rows of a large file in memory with a hash. When they have no
  room, the rows of both sides go to a file in parts, by a hash of the key; then one part at a
  time is joined, as in PostgreSQL, and the joined rows are put back in the order they have in
  memory. A `LIMIT` does not stop such a join early: it is made whole before its first row.
- **`x IN (SELECT ...)`** keeps the values in memory while there is room. Then they, and the rows
  for which the rest of the `WHERE` holds, go to a file in parts, as a join's, and the rows found
  keep their order; a `LIMIT` does not stop it early. This is for a term that `AND` joins to the
  others of a `WHERE`, with a bare column for `x`, in a query of one table, view or subquery that
  is not correlated. The values stay in memory for `NOT IN`, an `IN` under `OR` or among the
  columns, one in a query that joins, and those of `UPDATE` and `DELETE`. PostgreSQL makes a
  semi-join of such an `IN` too, and keeps the others' values in memory.
- **Where**: the first directory that can be written of `FLATQL_TMPDIR`, the system's own variable
  (`TMPDIR`; on Windows `TMP`, then `TEMP`) and the system's temporary directory (`/tmp`; on
  Windows what `GetTempPath` gives). The `lfs` and `stdlib` backends leave the choice to the C
  library, which reads none of the variables.
- **`/tmp` may be memory** (a tmpfs, as in many Linux distributions: `df /tmp`). The files then
  take the system's memory, not the process's; `FLATQL_TMPDIR=/var/tmp`, say, puts them on a disk.
- The files hold rows of the database, outside its directory. Only the user can read them, and they
  are removed while open (Windows: when closed), so nothing is left, also after a crash.
- If none can be made the rows stay in memory. If one cannot be written, a full disk say, the
  statement fails with `IOERR`.
- An array, a row, XML or a structured value is not written: from the first on, a sort or a result
  with such values keeps its rows in memory.

## Limits

| | |
|---|---|
| integers | exact up to ±(2⁵³−1) on every Lua (Lua 5.1 and LuaJIT have only doubles); arithmetic beyond gives a decimal, which an INTEGER column does not take |
| decimals | exact; a `DECIMAL(p, s)` has p up to 1000 digits, a `DECIMAL` up to 131072 before the point and 16383 after it (PostgreSQL's limits). One of up to 15 digits costs about as much as a REAL, a longer one twice to four times, a division more |
| text | UTF-8; convert other encodings (GBK, Latin-1) first |
| memory | the tables a handle has used, about 4 to 16 times their files' size read only (csv on Lua 5.1 the most), 40 to 155 times once written to, unless [`cache_size`](#memory-and-cache_size) bounds it; not those of large files that are only [read as a stream](#large-files-stream_size); LuaJIT's GC64 builds (the default since 2.1 on x86-64) have no 2 GB limit |
| durability | with the `ffi` backend a commit survives a power loss (fsync); with `lfs` and `stdlib` a process crash only |
| concurrency | optimistic: a commit fails with `BUSY_SNAPSHOT` if a file it read changed ([Transactions](transactions-and-concurrency.md)) |
| attached databases | 10 per handle |
| regular expressions | 100,000 states when compiled (about the pattern's length, its `{n}` written out), 250 parentheses in each other, and with a back-reference 5 million steps a search; beyond is an error |

## Checked against SQLite

`make slt` runs SQLite's sqllogictest suite (622 files) on flatql, comparing with the
results SQLite gives; a record flatql cannot run (a virtual table, say)
is skipped, and a record that fails after a skipped statement of its file (its tables are
then not SQLite's) is tainted, not failed. In 0.1.0 and 0.2.0:
5,919,293 records pass, 0 fail, 20,578 are skipped and 8 tainted; in 0.3.0 5,919,301
pass, 0 fail, 20,574 are skipped and 4 tainted (`REPLACE INTO` and `INSERT OR` now run);
in 0.4.0 and 0.5.0 5,936,618 pass, 0 fail, 3,257 are skipped and 4 tainted (the files of `index/`
now run); in 0.5.1 5,939,850 pass, 0 fail, 25 are skipped and 4 tainted (joins in parentheses and
bitwise operators run); in 0.6.0 to 0.12.0 5,939,873 pass, 0 fail, 2 are skipped and 4 tainted
(triggers run). The skipped records are two `INSERT`s of `1 << 63`, beyond flatql's integers (its
file then tests `sum()` overflowing at 2⁶³), counted as skipped on purpose (`scripts/slt.lua`). In
0.13.0 and 0.14.0 5,934,883 pass, 0 fail, 4,988 are skipped and 8 tainted: flatql does as the
standard says where SQLite does not. 119 queries divide by zero, 4,860 `DROP VIEW`s are of a view
another one reads; the other nine are the two `INSERT`s, four changes of a view, two texts too
long for their `VARCHAR(16)` and an `UPDATE` that sets a column twice.
