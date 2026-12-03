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
| open and first query: json | 7 ms | 70 ms | 1.4 s |
| open and first query: csv | 4 ms | 44 ms | 0.9 s |
| open and first query: yaml | 14 ms | 190 ms | 2.9 s |
| a query over every row, after that | 0.08 ms | 0.9 ms | 20-30 ms |
| a lookup by primary key | 40 µs | 50 µs | 50 µs |
| UPDATE of one row and its commit: json | 2.3 ms | 36 ms | 0.4 s |
| the same: csv | 1.5 ms | 26 ms | 0.27 s |
| the same: yaml | 2.3 ms | 42 ms | 0.5 s |
| memory the open table keeps | 0.4 MB | 5 MB | 30 MB |

- **Opening** reads and decodes the file. A table only read is decoded to its values;
  the first write to it parses it again with the concrete syntax tree that keeps its
  layout (about twice the time of a read and several times the memory, for as long as
  the handle keeps the table).
- **Queries** after the first use what is in memory; each transaction checks first that
  the file did not change (a `stat`, or rereading it without the `ffi` and `lfs`
  backends).
- **A commit** writes every changed file whole: its cost grows with the size of the
  files a transaction changed, not with the number of rows changed. Put many changes in
  one transaction: 1000 INSERTs take 50 ms in one, and 1.2 to 2 s as 1000 statements that
  each commit.
- The SQL of each statement is parsed every time it runs: a loop of small statements
  spends most of its time there.

## Limits

| | |
|---|---|
| integers | exact up to ±(2⁵³−1) on every Lua (Lua 5.1 and LuaJIT have only doubles); arithmetic beyond gives REAL, and such literals in files are errors |
| text | UTF-8; convert other encodings (GBK, Latin-1) first |
| memory | the tables a handle has used, about 3 to 7 times their files' size (read only; more once written to); LuaJIT's GC64 builds (the default since 2.1 on x86-64) have no 2 GB limit |
| durability | with the `ffi` backend a commit survives a power loss (fsync); with `lfs` and `stdlib` a process crash only |
| concurrency | optimistic: a commit fails with `BUSY_SNAPSHOT` if a file it read changed ([Transactions](transactions-and-concurrency.md)) |
| SQL | phase 1: one table per query, no JOIN, subqueries, `CASE` or `BEGIN` ([SQL](sql.md)) |
