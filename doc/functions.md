# Functions

The built-in functions are SQLite's, ported from its source and checked against its
results. A string function reads a number as its text and a blob as its bytes; a boolean
as `'true'` / `'false'` (but as 1 / 0 in arithmetic and aggregates).

## Scalar functions

| Function | Result |
|---|---|
| `abs(X)` | the absolute value; INTEGER for an integer, else REAL (`abs('-5')` is `5.0`) |
| `char(X, ...)` | the text of these Unicode code points |
| `coalesce(X, Y, ...)`, `ifnull(X, Y)` | the first argument that is not NULL |
| `concat(X, ...)` | the text of the arguments that are not NULL, joined |
| `concat_ws(SEP, X, ...)` | the same, joined by SEP; NULL when SEP is NULL |
| `format(F, ...)`, `printf(F, ...)` | the arguments formatted by F (below) |
| `glob(P, X)`, `like(P, X [, E])` | `X GLOB P`, `X LIKE P [ESCAPE E]` |
| `hex(X)` | the bytes of X (a blob, or the text of anything else) in upper-case hex |
| `iif(C, X [, C2, X2 ...] [, Y])`, `if(...)` | X for the first true C, else Y (NULL without Y); only the chosen argument is computed |
| `instr(X, Y)` | the position of the first Y in X, from 1 (in bytes for two blobs); 0 if none |
| `length(X)` | characters of text, bytes of a blob, the length of a number's text |
| `likely(X)`, `unlikely(X)`, `likelihood(X, P)` | X (hints to SQLite's planner; P a REAL from 0.0 to 1.0) |
| `lower(X)`, `upper(X)` | ASCII letters to lower / upper case, other characters as they are |
| `ltrim(X [, Y])`, `rtrim(X [, Y])`, `trim(X [, Y])` | X without the characters of Y (spaces without Y) at the left, the right, both ends |
| `max(X, Y, ...)`, `min(X, Y, ...)` | the largest / smallest argument, NULL if any is NULL |
| `nullif(X, Y)` | X, or NULL when X equals Y |
| `octet_length(X)` | the bytes of X's text or blob |
| `quote(X)` | X as an SQL literal: `'it''s'`, `X'00FF'`, `1.5`, `NULL`, `TRUE` |
| `random()` | a random INTEGER between ±(2⁵³−1) |
| `randomblob(N)` | N random bytes (at least one) |
| `replace(X, Y, Z)` | X with each Y replaced by Z |
| `round(X [, N])` | X rounded to N decimal places (0 to 30), a REAL; halfway away from zero |
| `sign(X)` | -1, 0 or 1 for a number or text that is one; NULL otherwise |
| `substr(X, Y [, Z])`, `substring(...)` | Z characters of X from the Y-th (negative Y counts from the end) |
| `typeof(X)` | `'null'`, `'integer'`, `'real'`, `'text'`, `'blob'`, `'boolean'` or `'json'` |
| `unhex(X [, Y])` | the blob X spells in hex, pairs of digits separated by characters of Y; NULL if X has others |
| `unicode(X)` | the code point of X's first character |
| `unistr(X)` | X with `\XXXX`, `\uXXXX`, `\+XXXXXX`, `\UXXXXXXXX` escapes made characters, `\\` a backslash |
| `unistr_quote(X)` | `quote(X)`, text with control characters written as `unistr('...')` |
| `zeroblob(N)` | N zero bytes |

`round` rounds the number as stored: `round(1.005, 2)` is `1.0`, because 1.005 is stored
as 1.00499999999999989... (SQLite does the same).

`random()` and `randomblob()` use Lua's `math.random`: they are not for secrets.

### printf

`printf(F, ...)` (and `format`) is SQLite's printf: `%d %i %u`, `%x %X %o`, `%f %e %E %g
%G`, `%s %z`, `%c`, `%q %Q %w` (text quoted for SQL), `%j %J` (for JSON), `%r` (`1st`,
`2nd`), `%%`, with the flags `-+ #0`, `,` (thousands) and `!` (widths in characters, and
up to 20 digits), widths and precisions (`*` takes them from the arguments). A missing
argument is 0, NULL or `''`; an unknown conversion ends the text.

```sql
SELECT printf('%-8s|%5.2f|%,d|%05d|%x', 'apple', 3.14159, 1234567, 42, 255);
-- 'apple   | 3.14|1,234,567|00042|ff'
```

Numbers are rounded from the double's exact value, halfway away from zero, to at most 16
significant digits (20 with `!`): `printf('%.20f', 0.1)` is `0.10000000000000000000`.
SQLite rounds its own approximation of the double and can differ in the last digits
(`printf('%!.20f', 0.1)`: flatql `0.10000000000000000555`, SQLite
`0.1000000000000000056`).

## Dates and times

SQLite's date and time functions, ported from its `date.c` (3.55). A time value is text
(`'2024-01-15'`, `'2024-01-15 13:45:30.123'`, `'2024-01-15T13:45Z'`, `'13:45'`, with an
optional `+HH:MM` / `-HH:MM` / `Z` zone), a number (a julian day; seconds since 1970 with
`'unixepoch'` or `'auto'`) or `'now'`; modifiers change it in order. The result is NULL
when the value or a modifier is not one.

| Function | Result |
|---|---|
| `date(T, MOD, ...)` | `YYYY-MM-DD` |
| `time(T, MOD, ...)` | `HH:MM:SS` (`HH:MM:SS.SSS` with `'subsec'`) |
| `datetime(T, MOD, ...)` | `YYYY-MM-DD HH:MM:SS` |
| `julianday(T, MOD, ...)` | the julian day, a REAL |
| `unixepoch(T, MOD, ...)` | seconds since 1970, an INTEGER (a REAL with `'subsec'`) |
| `strftime(F, T, MOD, ...)` | T as F says: `%Y %m %d %H %M %S %f %s %j %J %w %u %U %V %W %G %g %F %T %R %e %k %I %l %p %P %%` |
| `timediff(A, B)` | what to add to B to make A: `+YYYY-MM-DD HH:MM:SS.SSS` |

Without T, a function takes `'now'`. The modifiers: `'NNN days'` (`seconds`, `minutes`,
`hours`, `months`, `years`), `'+HH:MM[:SS.SSS]'`, `'+YYYY-MM-DD [HH:MM]'`, `'start of
day'` / `month` / `year`, `'end of day'` / `month` / `year`, `'weekday N'` (the next day
N, 0 is Sunday), `'floor'` / `'ceiling'` (a month or year added past the month's end),
`'unixepoch'`, `'julianday'`, `'auto'`, `'localtime'`, `'utc'`, `'subsec'`.

```sql
SELECT date('2024-01-31', '+1 month'), date('2024-01-31', '+1 month', 'floor'),
  datetime(1700000000, 'unixepoch'), strftime('%Y week %V', '2024-01-01'),
  timediff('2024-03-15', '2023-01-31');
-- '2024-03-02', '2024-02-29', '2023-11-14 22:13:20', '2024 week 01',
-- '+0001-01-13 00:00:00.000'
```

- `'now'`, `CURRENT_DATE`, `CURRENT_TIME` and `CURRENT_TIMESTAMP` are the statement's
  time: the same for every row and every call of one statement (SQLite reads its clock
  again at each step). The clock has milliseconds with LuaJIT, seconds otherwise; tests
  can set it (`clock` in [`flatql.open`](lua-api.md)).
- Times are UTC; `'localtime'` and `'utc'` convert with the system's time zone (Lua's
  `os.date`).
- SQLite 3.54 adds nothing for `'+24:00'` and writes the year -44 as `-044` in
  `strftime`; flatql does as SQLite 3.55 does (a day; `-0044`).

## Aggregates

| Aggregate | Result |
|---|---|
| `count(*)`, `count(X)` | the rows; the rows where X is not NULL |
| `sum(X)` | the sum; INTEGER while the values are and the sum fits, else REAL; NULL with no values |
| `total(X)` | the sum as a REAL; `0.0` with no values |
| `avg(X)` | the average, a REAL; NULL with no values |
| `min(X)`, `max(X)` | the smallest / largest non-NULL value, as it is |
| `group_concat(X [, Y])`, `string_agg(X, Y)` | the non-NULL values joined by Y (`,` without Y) |

`DISTINCT` (`count(DISTINCT x)`) counts each value once. `ORDER BY` in the arguments
(`group_concat(name, ', ' ORDER BY name DESC)`) feeds the aggregate its values in that
order, as in SQLite 3.44 and later; without it they come in the order of the rows.
NULLs are skipped by every aggregate but `count(*)`. `sum` adds integers exactly and goes
on as a REAL past ±(2⁵³−1), where SQLite raises `integer overflow`.

## Collations

`BINARY` (the default: bytes), `NOCASE` (ASCII letters without case) and `RTRIM`
(trailing spaces ignored), in `COLLATE` and in column declarations.
