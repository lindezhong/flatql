# Transactions and concurrency

A flatql database is a set of files that other programs may read and write too: another
flatql process, a Neovim plugin, your editor. This chapter says what a commit does to
the files, what happens when a process dies in the middle of one, and what a transaction
sees when someone else writes.

## Transactions

Outside a transaction every statement is one: its changes reach the files when it ends.
In SQL, `BEGIN` (or the standard's `START TRANSACTION`) starts a transaction and `COMMIT`
(`COMMIT WORK`, `END`) or `ROLLBACK` (`ROLLBACK WORK`) ends it, as in SQLite:

```sql
BEGIN;
UPDATE accounts SET balance = balance - 10 WHERE id = 1;
UPDATE accounts SET balance = balance + 10 WHERE id = 2;
COMMIT;
```

From Lua, `db:transaction(fn)` makes one of everything `fn` does (see
[Lua API](lua-api.md#transactions)):

```lua
db:transaction(function(db)
  assert(db:exec("UPDATE accounts SET balance = balance - 10 WHERE id = 1"))
  assert(db:exec("UPDATE accounts SET balance = balance + 10 WHERE id = 2"))
end, { retry = 3 })
```

Until it ends nothing is written: every change, `CREATE TABLE` and `DROP TABLE` included,
is kept in memory, and a transaction that fails or is rolled back leaves the files as they
were. A statement that fails inside a transaction undoes only itself: the transaction goes
on. `db:close()` rolls back a transaction still open.

`BEGIN DEFERRED` (the default), `BEGIN IMMEDIATE` and `BEGIN EXCLUSIVE` take the
`serializable` locks below when the transaction starts instead of when it first reads or
writes; under the other levels they change nothing. `BEGIN ISOLATION LEVEL ...` sets the
transaction's isolation level.

A transaction is `READ WRITE` unless it is said `READ ONLY` (the standard's, PostgreSQL's)
in `BEGIN READ ONLY`, `START TRANSACTION READ ONLY`, `SET TRANSACTION READ ONLY` (before
it: the next transaction, or the next statement outside one) or `SET SESSION
CHARACTERISTICS AS TRANSACTION READ ONLY` (every one from then on). A read-only
transaction refuses a statement that writes (`cannot execute INSERT in a read-only
transaction`), but for `INSERT`, `UPDATE`, `DELETE`, `MERGE` and `TRUNCATE` of `TEMP`
tables. Modes are separated by commas: `START TRANSACTION ISOLATION LEVEL SERIALIZABLE,
READ ONLY`.

`DIAGNOSTICS SIZE n` (the standard's) is a mode too, in the same places: how many conditions
of a statement [`GET DIAGNOSTICS`](sql.md#get-diagnostics) has at most, 100 without it. An n
below 1 fails with `invalid condition number`. PostgreSQL does not have it.

### Deferred foreign keys

A [foreign key](sql.md#foreign-keys) declared `DEFERRABLE INITIALLY DEFERRED` (or every
one, after `PRAGMA defer_foreign_keys = on`, until the transaction ends; a `DEFERRABLE` one
after `SET CONSTRAINTS ... DEFERRED`) is checked when
the transaction commits, not when a statement ends: the transaction may write a child row
before its parent. While a child row has no parent, `COMMIT` (and the `RELEASE` that would
commit) fails with `FOREIGN KEY constraint failed`, undoes the transaction and ends it, as
the standard and PostgreSQL have it, `AND CHAIN` beginning no other (SQLite's stays open);
`db:transaction(fn)` fails and undoes `fn`'s changes. `SET CONSTRAINTS ALL IMMEDIATE` before
the `COMMIT` checks the same and leaves the transaction open when it fails, to be mended
(but for the keys `PRAGMA defer_foreign_keys` defers).
`ROLLBACK TO` forgets the violations made after its savepoint. Outside a transaction a
statement is checked when it ends.

```sql
BEGIN;
INSERT INTO order_lines VALUES (1, 'pen');  -- its order comes next
INSERT INTO orders VALUES (1, 'ana');
COMMIT;
```

### Savepoints

`SAVEPOINT name` marks a point in a transaction, `ROLLBACK TO name` undoes what was done
since (the savepoint stays), and `RELEASE name` forgets it and the savepoints after it.
Outside a transaction `SAVEPOINT` starts one, which the `RELEASE` of that savepoint
commits. Names are case-insensitive; the latest savepoint of a name is the one found.
`COMMIT` and `ROLLBACK` end every savepoint. All as in SQLite. Procedures may use them too
([savepoint levels](sql.md#savepoints-in-procedures)).

`db:transaction(fn)` inside a transaction (`BEGIN`'s, or another `db:transaction`) is a
savepoint: when `fn` raises, what it did is undone and the transaction goes on. `fn` cannot
end the transaction it is part of: `COMMIT` and `ROLLBACK` in it fail, and `ROLLBACK TO`
and `RELEASE` cannot reach a savepoint made before it.

### Sequences

A [sequence](sql.md#sequences)'s values are outside transactions, as PostgreSQL's:
`nextval` and `setval` commit the database's `.flatql/sequence_values.json` on their own,
at once, as a commit of that one file (below). The transaction around them goes on with
the lock it held; its `ROLLBACK` does not take a value back, so values are never handed out
twice, by one process or several. A commit's check of the file it read is what keeps two
processes from taking one value: one of them reads the file again and takes the next. That
commit needs the exclusive lock for a moment, so it waits (`busy_timeout`) while a
`serializable` transaction of another process holds the database, and fails with `BUSY`
after that.

The definitions are in the transaction: `CREATE`, `ALTER` and `DROP SEQUENCE` are undone
by `ROLLBACK`. `ALTER SEQUENCE ... RESTART`, and its options other than `OWNED BY`, give the
sequence a new entry in the file, so `ROLLBACK` goes back to the old one, with the values
`nextval` gave from the new one in between undone too: they may be handed out again.

## What a commit does

All the files of one commit change together, or none does:

1. every file the transaction changed is written next to its target as a hidden
   `.<name>.flatql-tmp` (and synced to disk with the `ffi` backend);
2. a journal, `.flatql-journal` (beside a single-file database:
   `.<file>.flatql-journal`), lists them with each tmp's size;
3. the tmps are renamed over their targets, dropped tables' files removed;
4. the journal is removed.

A file is only ever replaced whole, by a rename: a reader sees the old file or the new
one, never half of either. Only what SQL changed differs in the new file (see
[Tables and files](tables-and-files.md)), so `git diff` shows just that.

On Windows a rename cannot replace a file another program has open, so step 3 has three
parts: every file to replace or remove is first moved aside as `.<name>.flatql-old`
(if one cannot be, because Excel holds `users.csv` open say, all of them move back and
the commit fails with `BUSY`, the files untouched), then the tmps move in, then the old
files go.

`CREATE DATABASE` makes its directory before step 1; `DROP DATABASE` removes its directory
in step 3, after the tables' files, and fails the commit, changing nothing, if a file it
does not know appeared in it meanwhile. A workbook (`USING xlsx`) is a file as any other.

An extension's upgrade ([Extensions](extensions.md#versions-and-upgrades)) is one such
commit, under the exclusive lock: the rewritten tables, the new `extversion` and the
backups of the old files (in `.flatql/backup/`) are its files, so after a crash
the database is all before the upgrade or all after it, backups included.

### Several databases

A transaction may write to `main`, its subdirectories and attached databases (`ATTACH`,
see [Databases](databases.md#attaching-another-database)), and the databases of
[flatql_fdw](sql.md#flatql_fdw) servers. A directory and its subdirectories are one unit,
with one journal; each attached database, and each server's, is a unit of its own. A
commit to several units is still all or nothing, as SQLite's with its super-journal:

1. each unit does steps 1 and 2, its journal naming the super-journal by its absolute
   path (on Windows, each also moves its files aside);
2. the super-journal, `.flatql-super-<random>` in the first unit's directory, lists every
   unit's journal: once it is written, the commit has happened;
3. each unit does step 3 and removes its journal; the super-journal goes last.

Recovery reads a unit's journal alone: when the super-journal it names exists, the commit
had happened and is finished; when it does not, the unit is put back as it was. So each
unit can be opened, and recovered, without the others. A super-journal no journal names
any more is removed. Units are locked in the order of their absolute paths, so two
processes writing to the same two units cannot each wait for the other.

A commit to several units needs their absolute paths: the `ffi` and `lfs` backends have
them; `stdlib` takes the working directory from `PWD` and, without it, fails such a
commit with `ERROR` (a commit to one unit works everywhere).

## Crashes

When a process dies in the middle of a commit, the journal stays. The next time the
database is opened, or read by a process that has it open, flatql finishes that commit
(or, when it died while undoing a failed Windows commit, undoes it), looking only at
which files exist. A crash during that recovery is safe: it runs again.

- A journal of a commit to several databases is finished or undone as its super-journal
  says (above).
- A tmp of another size than the journal records was cut short by a power loss: flatql
  stops with `CORRUPT` and names the files to check by hand.
- A read-only handle cannot finish a commit: `READONLY_RECOVERY` asks to open the database
  once without `readonly`.
- Only the `ffi` backend syncs files to disk: with it a commit survives a power loss.
  With `lfs` and `stdlib` a crash of the process is safe, a power loss is best effort.

## Other processes and editors

Two processes can open one database and write to it. flatql does not lock files while you
read: a transaction remembers the text of each file it read, and its commit checks that
the files are still that text. If another process (or an editor) changed one meanwhile,
the commit fails with `BUSY_SNAPSHOT` and changes nothing: run the transaction again
(`{ retry = n }` does that for you). Writing a whole file, flatql can never merge two
changes to one file, even to different rows; nor to different sheets of a workbook, which is one
file. Excel does not check: a workbook it has open is written over when it is saved there, with
what flatql changed meanwhile.

| Isolation level | A transaction reads | Its commit checks |
|---|---|---|
| `read_committed` | what is committed when each statement starts | the files it writes |
| `repeatable_read` (the default) | each file as it was when the transaction first read it | the files it read or writes |
| `serializable` | as `repeatable_read`, under a lock no commit gets past | the files it writes |

Under `repeatable_read` a transaction that read `prices.csv` to compute what it writes to
`orders.json` fails when `prices.csv` changed. `read_uncommitted` is `read_committed`: a
transaction's changes are never on disk before it commits.

A [large file](performance-and-limits.md#large-files-stream_size) is not held in memory: flatql
keeps it open instead until the transaction ends, so every statement reads the same one, also after
another process's commit has put a new file in its place. A program that writes into the file itself
(some editors, `>>` in a shell) changes what is being read: the statement then fails with
`BUSY_SNAPSHOT`.

### `serializable`

A `serializable` transaction locks instead of checking: it waits, rather than failing at
its commit. It takes the lock file's levels as SQLite takes its database's:

- `SHARED` before it first reads: commits of other processes (at any level) wait until it
  ends, so what it read cannot change;
- `RESERVED` before it first writes: one writer at a time; a second one fails with `BUSY`
  at once (waiting could never end: each would wait for the other's `SHARED`);
- `EXCLUSIVE` at its commit, once every reader is done.

Waits last up to `busy_timeout`. The `stdlib` backend cannot lock: a `serializable`
transaction there reads (without a lock) and fails when it writes.

### Choosing the level

From the weakest to the strongest say:

1. `.flatql/settings.json`, the database's own (`PRAGMA isolation_level = serializable`
   writes it; see [Metadata](metadata.md#flatqlsettings));
2. `flatql.open(path, { isolation_level = "read_committed" })`, for that handle;
3. `SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL ...`, for the handle's
   transactions from then on;
4. `SET TRANSACTION ISOLATION LEVEL ...` (before `BEGIN`) or `BEGIN ISOLATION LEVEL ...`,
   for the next transaction (outside `BEGIN`: the next statement). A statement that starts none
   leaves it for the one after: `SET ...`, `USE`, `ATTACH`, `DETACH`, a `PRAGMA`, a `DECLARE` of a
   prepared statement's cursor, a `PREPARE` of one of these or of `BEGIN`.

`PRAGMA isolation_level` gives the level of the transaction running (or the last one).
Levels are written as in SQL (`READ COMMITTED`) or with an underscore (`read_committed`).

Between transactions flatql keeps the tables it read in memory and checks, when a
transaction starts, that their files did not change: with `ffi` and `lfs` by size,
modification time and inode, with `stdlib` by reading them. A file changed on a file
system with coarse times (FAT: 2 seconds) to the same size may be missed by a read, but
never by a commit, which compares the text.

## Waiting: `busy_timeout`

A commit holds the lock file `.flatql-lock` (`ffi` and `lfs` backends) from its first
step to its last, and a `serializable` transaction from its first read to its end. A
process that finds the lock taken, or a journal of a commit still in progress, waits up
to `busy_timeout` milliseconds (`flatql.open(path, { busy_timeout = 1000 })`, or `PRAGMA
busy_timeout = 1000`; the default is 0, as in SQLite), then fails with `BUSY` (`database
is locked`).

A journal left by a process that died is told from one being written by the lock: its
process held it, and the system released it when the process ended. The `stdlib` backend
cannot lock: it takes a journal younger than 30 seconds for a commit in progress.

## Errors

| code | when | what to do |
|---|---|---|
| `BUSY` | the lock is taken (a commit, a `serializable` reader or writer), a commit is in progress, or a file is held open by another program (Windows) | wait and try again, or set `busy_timeout` |
| `BUSY_SNAPSHOT` | a file the transaction read or writes changed since; a large file was changed in place while a statement read it | run the transaction again (`retry`) |
| `READONLY` | a write on a read-only handle | open without `readonly` |
| `READONLY_RECOVERY` | a read-only handle found a crashed commit | open once without `readonly` |
| `CORRUPT` | a tmp cut short by a power loss; a file that does not parse | check the files named |
| `IOERR` | a file operation failed; mid-commit, the commit is finished at the next read | see the message |
