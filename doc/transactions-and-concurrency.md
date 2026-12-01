# Transactions and concurrency

A flatql database is a set of files that other programs may read and write too: another
flatql process, a Neovim plugin, your editor. This chapter says what a commit does to
the files, what happens when a process dies in the middle of one, and what a transaction
sees when someone else writes.

## Transactions

Outside a transaction every statement is one: its changes reach the files when it ends.
`db:transaction(fn)` makes one of everything `fn` does (see [Lua API](lua-api.md#transactions)):

```lua
db:transaction(function(db)
  assert(db:exec("UPDATE accounts SET balance = balance - 10 WHERE id = 1"))
  assert(db:exec("UPDATE accounts SET balance = balance + 10 WHERE id = 2"))
end, { retry = 3 })
```

Until it ends nothing is written: every change, `CREATE TABLE` and `DROP TABLE` included,
is kept in memory, and a transaction that fails leaves the files as they were. `BEGIN`,
`COMMIT` and `ROLLBACK` in SQL come with phase 2.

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

## Crashes

When a process dies in the middle of a commit, the journal stays. The next time the
database is opened, or read by a process that has it open, flatql finishes that commit
(or, when it died while undoing a failed Windows commit, undoes it), looking only at
which files exist. A crash during that recovery is safe: it runs again.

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
changes to one file, even to different rows.

| Isolation level | A transaction reads | Its commit checks |
|---|---|---|
| `read_committed` | what is committed when each statement starts | the files it writes |
| `repeatable_read` (the default) | each file as it was when the transaction first read it | the files it read or writes |

Choose with `flatql.open(path, { isolation_level = "read_committed" })`. Under
`repeatable_read` a transaction that read `prices.csv` to compute what it writes to
`orders.json` fails when `prices.csv` changed. `read_uncommitted` is `read_committed`: a
transaction's changes are never on disk before it commits. `serializable`, which locks
the files a transaction reads, comes with phase 2, as do `SET TRANSACTION` and
`.flatql/settings.json`.

Between transactions flatql keeps the tables it read in memory and checks, when a
transaction starts, that their files did not change: with `ffi` and `lfs` by size,
modification time and inode, with `stdlib` by reading them. A file changed on a file
system with coarse times (FAT: 2 seconds) to the same size may be missed by a read, but
never by a commit, which compares the text.

## Waiting: `busy_timeout`

A commit holds the lock file `.flatql-lock` (`ffi` and `lfs` backends) from its first
step to its last. A process that finds the lock taken, or a journal of a commit still in
progress, waits up to `busy_timeout` milliseconds (`flatql.open(path, { busy_timeout =
1000 })`; the default is 0, as in SQLite), then fails with `BUSY` (`database is locked`).

A journal left by a process that died is told from one being written by the lock: its
process held it, and the system released it when the process ended. The `stdlib` backend
cannot lock: it takes a journal younger than 30 seconds for a commit in progress.

## Errors

| code | when | what to do |
|---|---|---|
| `BUSY` | the lock is taken, a commit is in progress, or a file is held open by another program (Windows) | wait and try again, or set `busy_timeout` |
| `BUSY_SNAPSHOT` | a file the transaction read or writes changed since | run the transaction again (`retry`) |
| `READONLY` | a write on a read-only handle | open without `readonly` |
| `READONLY_RECOVERY` | a read-only handle found a crashed commit | open once without `readonly` |
| `CORRUPT` | a tmp cut short by a power loss; a file that does not parse | check the files named |
| `IOERR` | a file operation failed; mid-commit, the commit is finished at the next read | see the message |
