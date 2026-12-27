# Functions

The built-in functions are SQLite's, ported from its source and checked against its
results. Functions of SQL's own are made with [`CREATE FUNCTION`](sql.md#functions);
those in Lua come with [extensions](extensions.md). A string function reads a number as
its text and a blob as its bytes; a boolean as `'true'` / `'false'` (but as 1 / 0 in
arithmetic and aggregates).

## Scalar functions

| Function | Result |
|---|---|
| `abs(X)` | the absolute value; INTEGER for an integer, a decimal for a decimal, a DECFLOAT for one, else REAL (`abs('-5')` is `5.0`) |
| `array_max_cardinality(A)` | the most elements the declared type of an [array](sql.md#arrays) allows |
| `cardinality(A)` | how many elements an array or a [multiset](sql.md#multisets) has |
| `char(X, ...)` | the text of these Unicode code points |
| `char_length(X)`, `character_length(X)` | the characters of X's text, all of them (the standard's; `length` stops at a NUL) |
| `coalesce(X, Y, ...)`, `ifnull(X, Y)` | the first argument that is not NULL; those after it are not computed |
| `concat(X, ...)` | the text of the arguments that are not NULL, joined |
| `concat_ws(SEP, X, ...)` | the same, joined by SEP; NULL when SEP is NULL |
| `format(F, ...)`, `printf(F, ...)` | the arguments formatted by F (below) |
| `glob(P, X)`, `like(P, X [, E])` | `X GLOB P`, `X LIKE P [ESCAPE E]` (case-sensitive both) |
| `hex(X)` | the bytes of X (a blob, or the text of anything else) in upper-case hex |
| `iif(C, X [, C2, X2 ...] [, Y])`, `if(...)` | X for the first true C, else Y (NULL without Y); only the chosen argument is computed |
| `instr(X, Y)`, `POSITION(Y IN X)` | the position of the first Y in X, from 1 (in bytes for two blobs); 0 if none |
| `length(X)` | characters of text, bytes of a blob, the length of a number's text |
| `likely(X)`, `unlikely(X)`, `likelihood(X, P)` | X (hints to SQLite's planner; P a number from 0.0 to 1.0) |
| `lower(X)`, `upper(X)` | X in lower / upper case by Unicode's full mappings, of no language: `upper('straße')` is `STRASSE`, `lower('ΣΑΣ')` `σας` (SQLite maps ASCII letters only) |
| `ltrim(X [, Y])`, `rtrim(X [, Y])`, `trim(X [, Y])`, `btrim(X [, Y])`; `TRIM([LEADING \| TRAILING \| BOTH] [Y] FROM X)` | X without the characters of Y (spaces without Y) at the left, the right, both ends (`trim`, `btrim`); a blob without the bytes of Y (`x'00'` without Y), a blob |
| `lpad(X, N [, F])`, `rpad(X, N [, F])` | X filled to N characters with F (a space without it) repeated at the left / right, or its first N characters; `''` for N ≤ 0 (PostgreSQL's) |
| `max(X, Y, ...)`, `min(X, Y, ...)` | the largest / smallest argument, NULL if any is NULL |
| `greatest(X, ...)`, `least(X, ...)` | the largest / smallest argument that is not NULL; NULL when all are (the standard's and PostgreSQL's) |
| `nullif(X, Y)` | X, or NULL when X equals Y |
| `normalize(X)`, `NORMALIZE(X, F [, N])` | a text in a normal form of Unicode: F is `NFC` (composed; also without F), `NFD` (decomposed), `NFKC` or `NFKD` (compatibility characters replaced too: `NORMALIZE('ﬁ', NFKC)` is `fi`); a result of more than N characters fails, and so does an X that is no text. `X IS [NOT] [F] NORMALIZED` tests for it |
| `TRANSLATE(X USING T)`, `CONVERT(X USING C)` | X by a [transliteration](sql.md#transliterations); X as a text of a character set |
| `octet_length(X)`, `CHAR_LENGTH(X USING OCTETS)` | the bytes of X's text or blob; of a text of a [character set](sql.md#character-sets), its octets there |
| `overlay(X, Y, N [, L])`, `OVERLAY(X PLACING Y FROM N [FOR L])` | X with L characters from the N-th (bytes of a blob) replaced by Y; L is Y's length unless given; N below 1 fails (PostgreSQL's) |
| `quote(X)` | X as an SQL literal: `'it''s'`, `X'00FF'`, `1.5`, `NULL`, `TRUE`, `ARRAY[1, 2]`, `MULTISET[1, 2]` |
| `random()` | a random INTEGER between ±(2⁵³−1) |
| `randomblob(N)` | N random bytes (at least one) |
| `replace(X, Y, Z)` | X with each Y replaced by Z |
| `round(X [, N])` | X rounded to N decimal places, halfway away from zero: a decimal of a decimal (N below 0 rounds before the point), a DECFLOAT of one, else a REAL (N from 0 to 30) |
| `sign(X)` | -1, 0 or 1 for a number or text that is one; NULL otherwise |
| `soundex(X)` | X's soundex code, SQLite's: its first ASCII letter, upper case, and three digits (`soundex('Robert')` is `'R163'`); `'?000'` without a letter |
| `substr(X, Y [, Z])`, `substring(...)` | Z characters of X from the Y-th (negative Y counts from the end) |
| `SUBSTRING(X FROM Y [FOR Z])`, `SUBSTRING(X FOR Z)` | PostgreSQL's: the characters from the Y-th to the (Y+Z−1)-th that exist (a Y below 1 is not counted from the end); a negative Z fails |
| `trim_array(A, N)` | an array without its last N elements |
| `typeof(X)` | `'null'`, `'integer'`, `'decimal'`, `'real'`, `'decfloat'`, `'text'`, `'blob'`, `'boolean'`, `'json'`, `'array'`, `'multiset'`, `'xml'`, `'row'`, or a [date/time](sql.md#dates-and-times)'s: `'date'`, `'time'`, `'timetz'`, `'timestamp'`, `'timestamptz'`, `'interval'` |
| `unhex(X [, Y])` | the blob X spells in hex, pairs of digits separated by characters of Y; NULL if X has others |
| `unicode(X)` | the code point of X's first character |
| `unistr(X)` | X with `\XXXX`, `\uXXXX`, `\+XXXXXX`, `\UXXXXXXXX` escapes made characters, `\\` a backslash |
| `unistr_quote(X)` | `quote(X)`, text with control characters written as `unistr('...')` |
| `zeroblob(N)` | N zero bytes |

`round` rounds the number as stored: `round(1.005, 2)` is `1.01`, of a [decimal
number](sql.md#exact-decimals), but `round(1.005e0, 2)` is `1.0`, because the REAL is stored
as 1.00499999999999989... (SQLite, whose 1.005 is a REAL, gives `1.0` for both).

`random()` and `randomblob()` use Lua's `math.random`: they are not for secrets.

### Places in characters or bytes

`CHAR_LENGTH(X USING units)`, `POSITION(Y IN X USING units)`, `SUBSTRING(X FROM Y [FOR Z] USING
units)` and `OVERLAY(X PLACING Y FROM N [FOR L] USING units)` are the standard's; the units are
`CHARACTERS` (as without `USING`) or `OCTETS`, bytes of UTF-8, or of the [character
set](sql.md#character-sets) X is of (`CHAR_LENGTH(_latin1'né' USING OCTETS)` is 2):

```sql
SELECT CHAR_LENGTH('né' USING OCTETS),               -- 3
  POSITION('e' IN 'née' USING OCTETS),               -- 4
  SUBSTRING('née' FROM 2 FOR 2 USING OCTETS);        -- é
```

A character is never split: one of which the bytes asked for hold only a part is left out
(`SUBSTRING('née' FROM 1 FOR 2 USING OCTETS)` is `n`), and `OVERLAY` replaces it whole. A blob
counts bytes with both.

### Functions of regular expressions

```sql
OCCURRENCES_REGEX(pattern [FLAG f] IN s [FROM n] [USING units])
POSITION_REGEX([START | AFTER] pattern [FLAG f] IN s [FROM n] [USING units]
               [OCCURRENCE n] [GROUP n])
SUBSTRING_REGEX(pattern [FLAG f] IN s [FROM n] [USING units] [OCCURRENCE n] [GROUP n])
TRANSLATE_REGEX(pattern [FLAG f] IN s [WITH replacement] [FROM n] [USING units]
                [OCCURRENCE n | ALL])
-- units: CHARACTERS | OCTETS
```

The standard's, with its [regular expressions and flags](sql.md#regular-expressions):

```sql
SELECT OCCURRENCES_REGEX('a' IN 'banana'),                      -- 3
  POSITION_REGEX(AFTER 'an' IN 'banana'),                       -- 4
  SUBSTRING_REGEX('(\w)(\d+)' IN 'a12b345' OCCURRENCE 2 GROUP 2), -- 345
  TRANSLATE_REGEX('(\w+) (\w+)' IN 'Ann Lee' WITH '$2, $1');    -- Lee, Ann
```

- How many matches there are; where one begins, or with `AFTER` the place after it (0: there is
  none); its text (`NULL`: none); `s` with the replacement in place of the matches, all of them
  without `OCCURRENCE`, nothing in their place without `WITH`.
- `GROUP n` is a group in parentheses, 0 the match. A group that matched nothing is not there.
- `FROM n` begins at the n-th character; places are still counted from the beginning of `s`,
  and `^` is there. With `USING OCTETS` both are bytes of UTF-8, or of the character set
  `s` is of (a byte inside a character: the next character).
- In the replacement `$1` is a group's text, `$0` the match's, `\$` and `\\` a dollar and a
  backslash; other uses of the two are errors. With the flag `q` it is plain text.
- A match of the empty text counts (`OCCURRENCES_REGEX('x*' IN 'abc')` is 4, as PostgreSQL's
  `regexp_count`); replacing one is an error.
- A `NULL` argument gives `NULL`. `n` below 1 (of `GROUP` below 0) is an error.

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

Decimals are formatted from their own digits, however many. A REAL is rounded from the
double's exact value, halfway away from zero, to at most 16 significant digits (20 with `!`):
`printf('%.20f', 1e-1)` is `0.10000000000000000000`. SQLite rounds its own approximation of
the double and can differ in the last digits (`printf('%!.20f', 1e-1)`: flatql
`0.10000000000000000555`, SQLite `0.1000000000000000056`). `%d` and `%x` take integers up to
64 bits: `printf('%d', 9007199254740993)`.

## Math functions

SQLite's math functions, which its own command line has (`SQLITE_ENABLE_MATH_FUNCTIONS`). An
argument is a number when it is an INTEGER, a decimal, a REAL, a DECFLOAT, a boolean (1 / 0) or
text that is a number all of it (`' 4 '`, `'1e3'`); any other argument (NULL, `'abc'`,
`'12abc'`, a blob) makes the result NULL. A number the function is not defined for is an error,
as in the standard and PostgreSQL (SQLite: NULL); `CASE WHEN x > 0 THEN ln(x) END` gives NULL
instead.

| Function | Result |
|---|---|
| `ceil(X)`, `ceiling(X)` | the smallest integer not below X: an INTEGER stays as it is, a decimal or a DECFLOAT gives one without a fraction (`ceil(1.2)` is `2`), a REAL a REAL (`ceil(1.2e0)` is `2.0`) |
| `floor(X)` | the largest integer not above X, the same way |
| `trunc(X)` | X without its fraction, toward zero, the same way |
| `exp(X)` | e to the power X |
| `ln(X)` | the natural logarithm; fails for X ≤ 0 (`cannot take logarithm of zero`) |
| `log(X)`, `log10(X)` | the logarithm base 10; fails for X ≤ 0 |
| `log2(X)` | the logarithm base 2; fails for X ≤ 0 |
| `log(B, X)` | the logarithm of X base B; fails for B ≤ 0, B = 1 or X ≤ 0 |
| `pow(X, Y)`, `power(X, Y)` | X to the power Y; fails for `pow(0, -1)` and `pow(-8, 0.5)` (0 to a negative power, a negative number to a fraction) |
| `mod(X, Y)` | the remainder of X / Y with the sign of X (C's `fmod`; `mod(7.5, 2)` is `1.5`), exact with a decimal beside a decimal or an INTEGER, or with a DECFLOAT; fails for Y = 0 (`division by zero`) |
| `sqrt(X)` | the square root; fails for X < 0 |
| `sin(X)`, `cos(X)`, `tan(X)` | of X radians |
| `asin(X)`, `acos(X)`, `atan(X)` | in radians; fails for X outside -1 to 1 (`asin`, `acos`: `input is out of range`) |
| `atan2(Y, X)` | the angle of the point (X, Y) in radians, from -π to π |
| `sinh(X)`, `cosh(X)`, `tanh(X)` | the hyperbolic functions |
| `asinh(X)`, `acosh(X)`, `atanh(X)` | their inverses; fails for X < 1 (`acosh`), \|X\| > 1 (`atanh`) |
| `radians(X)`, `degrees(X)` | X degrees in radians, X radians in degrees |
| `pi()` | the REAL nearest π (`3.1415926535897931`) |
| `width_bucket(X, LOW, HIGH, N)` | which of N equal buckets from LOW to HIGH holds X: 1 to N, 0 below LOW, N + 1 from HIGH on (LOW > HIGH counts down); N ≤ 0 or LOW = HIGH fails (PostgreSQL's); exact without a REAL among them |

`ceil`, `floor`, `trunc` and `mod` keep a decimal a decimal and a DECFLOAT one, `width_bucket`
gives an INTEGER; the others give a REAL, of a decimal or a DECFLOAT too (one beyond the REALs
fails). One too large is infinite
(`exp(1000)` is `Inf`, shown as `9.0e+999` by `quote`).

```sql
SELECT ceil(2.1), floor(-2.1), trunc(-2.7), ceil(5), log(2, 1024), sqrt(16);
-- 3 | -3 | -2 | 5 | 10.0 | 4.0
```

The results are the C library's where Lua has the function. `acosh`, `asinh` and `atanh`,
which no Lua has, are computed (as are `sinh`, `cosh`, `tanh` on a Lua 5.3 or 5.4 built
without its 5.2 compatibility), and so is `log2` on Lua 5.1 and LuaJIT: these may differ
from SQLite's in the last digit or two. `log(B, X)` takes a base between 0 and 1
(`log(0.5, 16)` is `-4.0`) and reads X as the other functions do, as SQLite does since
after 3.54.1. flatql has no negative zero, so `ceil(-0.5e0)` is `0.0` everywhere (SQLite
shows its `-0.0` as `0.0`; only `atan2` and division tell them apart).

## Connection functions

| Function | Result |
|---|---|
| `changes()` | the rows the last `INSERT`, `UPDATE`, `DELETE` or `MERGE` that ended changed: not those its triggers, its foreign keys' actions or `REPLACE`'s deletes changed; 0 after one that failed |
| `total_changes()` | the rows every `INSERT`, `UPDATE`, `DELETE` and `MERGE` changed since the handle opened, triggers' statements and foreign keys' actions included |
| `last_insert_rowid()` | the `INTEGER PRIMARY KEY` of the last row an `INSERT` added (0 before any) |
| `sqlite_version()` | flatql's version (`flatql._VERSION`, such as `'0.12.0'`), not SQLite's |
| `sqlite_source_id()` | `'flatql '` and its version, where SQLite gives its check-in |
| `sqlite_compileoption_used(X)` | 1 when X (with or without `SQLITE_`, case ignored) names an option of SQLite's build that flatql behaves as, else 0 |
| `sqlite_compileoption_get(N)` | the Nth such option, from 0; NULL past the last |
| `CURRENT_USER`, `SESSION_USER`, `SYSTEM_USER` | `'flatql'`: a handle has one user, with [every privilege](sql.md#privileges-and-roles) (the standard's; names without parentheses) |
| `CURRENT_CATALOG` | `'flatql'`: the catalog is every database of the handle |
| `CURRENT_SCHEMA` | the current database (`'main'`, or the one `USE` / `SET SCHEMA` chose) |
| `CURRENT_PATH` | the databases functions are looked for in, as [`SET PATH`](sql.md#sql-paths) takes them: `'"flatql"."main","flatql"."temp"'` |
| `CURRENT_DEFAULT_TRANSFORM_GROUP`, `CURRENT_TRANSFORM_GROUP_FOR_TYPE t` | the [transform groups](sql.md#transforms) of the session: `'flatql'` until `SET` names others |

The options are `ENABLE_MATH_FUNCTIONS`, `ENABLE_ORDERED_SET_AGGREGATES`,
`ENABLE_PERCENTILE`, `ENABLE_UPDATE_DELETE_LIMIT`, `OMIT_LOAD_EXTENSION` (flatql's own
extensions are [`LOAD`ed](extensions.md), not SQLite's) and `SOUNDEX`: a program that asks
whether `median()` or `DELETE ... LIMIT` is there gets flatql's answer.

The standard's session values are names first, as `TRUE` is: a column named
`current_user` is that column.

The counts are the handle's, as SQLite's are the connection's; the Lua API has them as
`db:changes()`, `db:total_changes()` and `db:last_insert_rowid()` ([Lua API](lua-api.md)).
Other statements (`SELECT`, `CREATE TABLE`, ...) leave them as they are. In a trigger,
`changes()` and `last_insert_rowid()` see the trigger's own statements, and go back to
what they were when it ends. A statement that fails keeps the rowid of a row it added
before failing (SQLite does the same), and `OR FAIL` counts the rows it kept; a
`ROLLBACK` takes nothing back from the counts. In a table without an `INTEGER PRIMARY KEY`
`last_insert_rowid()` is the row's place in the table, where SQLite gives its hidden rowid:
the same until rows are deleted. A table `WITHOUT ROWID` leaves it as it was, as in SQLite.

```sql
CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT);
INSERT INTO notes (title) VALUES ('a'), ('b');
SELECT changes(), total_changes(), last_insert_rowid();
-- 2 | 2 | 2
```

## Catalog functions

| Function | Result |
|---|---|
| `obj_description(name [, catalog])` | the comment [`COMMENT ON`](sql.md#comment-on) gave the object of that name: a table, a view, a [materialized view](sql.md#materialized-views), a foreign table, an index or a [sequence](sql.md#sequences) (`catalog` `'pg_class'`, the default), a trigger (`'pg_trigger'`), a [domain](sql.md#domains) (`'pg_type'`), a server (`'pg_foreign_server'`), a foreign-data wrapper (`'pg_foreign_data_wrapper'`) |
| `col_description(table, column)` | a column's comment; the column by its name, or its number from 1 |

Both give NULL when the object has no comment or there is no such object. PostgreSQL's
take an object's oid (`obj_description('t'::regclass, 'pg_class')`); flatql has no oids,
and takes the name, `db.name` for another database's. The comments are also the rows of
[`flatql.comments`](metadata.md#stored-flatql).

```sql
CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT);
COMMENT ON TABLE notes IS 'to read';
COMMENT ON COLUMN notes.title IS 'as written';
SELECT obj_description('notes'), col_description('notes', 2);
-- to read | as written
```

## Sequence functions

PostgreSQL's (`sequence.c`), on a [sequence](sql.md#sequences) named by text: `'s'` (in
`temp`, then the current database), `'db.s'`, `'"S"'` (case kept).

| Function | Result |
|---|---|
| `nextval(name)` | the sequence's next value, committed at once: `ROLLBACK` does not take it back |
| `currval(name)` | the value `nextval` last gave this connection of it (`currval of sequence "s" is not yet defined in this session` before one) |
| `lastval()` | the value `nextval` last gave this connection, of any sequence |
| `setval(name, n [, is_called])` | n; sets the sequence's value at once, the next `nextval` giving the one after n, or n itself when `is_called` is false |

They are not deterministic, so an index's expression or a generated column cannot use
them; a column's `DEFAULT (nextval('s'))` can.

```sql
CREATE SEQUENCE ticket START WITH 100 INCREMENT BY 10;
SELECT nextval('ticket'), nextval('ticket'), currval('ticket');
-- 100 | 110 | 110
SELECT setval('ticket', 500, false), nextval('ticket');
-- 500 | 500
```

## Dates and times

SQLite's date and time functions, ported from its `date.c` (3.55). A time value is text
(`'2024-01-15'`, `'2024-01-15 13:45:30.123'`, `'2024-01-15T13:45Z'`, `'13:45'`, with an
optional `+HH:MM` / `-HH:MM` / `Z` zone), a number (a julian day; seconds since 1970 with
`'unixepoch'` or `'auto'`) or `'now'`; a `DATE`, `TIMESTAMP`, ... value
([SQL](sql.md#dates-and-times)) is read as its text. Modifiers change it in order. The
result is TEXT (or a number), NULL when the value or a modifier is not one.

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

- `'now'`, `CURRENT_DATE`, `CURRENT_TIME [(p)]` and `CURRENT_TIMESTAMP [(p)]` are the
  statement's time: the same for every row and every call of one statement (SQLite reads its
  clock again at each step). So are `LOCALTIME [(p)]` and `LOCALTIMESTAMP [(p)]`, a column of
  that name coming first. They are date/time values, as in the standard: a `DATE`, a `TIMETZ`, a
  `TIMESTAMPTZ`, a `TIME` and a `TIMESTAMP`, in the [session's
  zone](sql.md#the-sessions-time-zone); p rounds the fractional seconds. A `TEXT` column [stores
  SQLite's text](sql.md#dates-and-times) of the first three. The clock has milliseconds with
  LuaJIT, seconds otherwise; tests can set it (`clock` in [`flatql.open`](lua-api.md)).
- Times are UTC, whatever `SET TIME ZONE` says; `'localtime'` and `'utc'` convert with the
  system's time zone (Lua's `os.date`).
- SQLite 3.54 adds nothing for `'+24:00'` and writes the year -44 as `-044` in
  `strftime`; flatql does as SQLite 3.55 does (a day; `-0044`).

### PostgreSQL's date/time functions

For the `DATE`, `TIME`, `TIMETZ`, `TIMESTAMP`, `TIMESTAMPTZ` and `INTERVAL` values
([SQL](sql.md#dates-and-times)), PostgreSQL's (`timestamp.c`, `date.c`), in the [session's
zone](sql.md#the-sessions-time-zone). Text where a date/time value goes is read as a
`TIMESTAMPTZ`, as PostgreSQL resolves an unknown literal; a number is `function date_part(text,
integer) does not exist`.

| Function | Result |
|---|---|
| `EXTRACT(field FROM x)` | a field of x, exact: an INTEGER when whole, else a decimal (`5.25`; PostgreSQL's numeric) |
| `date_part('field', x)` | the same as a REAL (PostgreSQL's float8); a date is read as a timestamp |
| `date_trunc('field', x [, zone])` | x at the start of its field: a timestamp, a timestamptz (a date's, text's too; at its local time in the zone, else the session's) or an interval |
| `age(a, b)`, `age(a)` | `a - b` in years, months, days and time, counting on the calendar; with one, from midnight today (the statement's day) |
| `justify_days(i)`, `justify_hours(i)`, `justify_interval(i)` | 30 days as a month, 24 hours as a day, both (the fields then of one sign) |
| `make_date(y, m, d)`, `make_time(h, mi, s)`, `make_timestamp(y, m, d, h, mi, s)`, `make_timestamptz(y, m, d, h, mi, s [, zone])` | the value of those fields; a negative year is BC, `s` may have a fraction |
| `make_interval([years [, months [, weeks [, days [, hours [, mins [, secs]]]]]]])` | an interval; fields left out are 0 (by position: PostgreSQL's `days => 10` is not taken) |
| `x AT TIME ZONE zone`, `x AT LOCAL` | a timestamp's local time in the zone as a timestamptz; a timestamptz's local time there as a timestamp (a date or text is a timestamptz); a timetz's (a time's) same time there; `AT LOCAL` is the session's zone |

- Fields: `microseconds`, `milliseconds`, `second`, `minute`, `hour`, `day`, `week` (ISO
  8601's), `month`, `quarter`, `year`, `decade`, `century`, `millennium`, with PostgreSQL's
  abbreviations (`yr`, `mins`, ...); for `EXTRACT` and `date_part` also `dow` (0 Sunday),
  `isodow` (7 Sunday), `doy`, `isoyear`, `julian`, `epoch` (seconds since 1970, of an interval
  its length with a year of 365.25 days and a month of 30), and `timezone`, `timezone_hour`,
  `timezone_minute` (the session's, a timetz's own). There is no year 0: 1 BC is -1. A field the
  type has not is `unit "hour" not supported for type date`, a name that is none `unit "foo" not
  recognized for type date`.
- Of an infinite date or timestamp, the fields that grow (`year`, `epoch`, ...) are
  `Inf` or `-Inf`, the others NULL.
- A zone is `UTC` (`GMT`, `Z`, `Zulu`, `UT`), a fixed offset as POSIX writes one (an
  optional name, then `[+-]hh[:mm[:ss]]`) or an interval of hours, minutes and seconds.
  POSIX's sign is west of Greenwich: `'+08'` and `'UTC+8'` are UTC−8, where an interval's
  is ISO 8601's (`INTERVAL '+08:00'` is UTC+8). A zone's name (`Europe/Paris`) or an
  abbreviation other than UTC's (`EST`) is `time zone "Europe/Paris" not recognized`:
  flatql has no time zone database.

```sql
SELECT EXTRACT(year FROM DATE '2024-01-31'), date_part('epoch', TIMESTAMP '1970-01-02'),
  date_trunc('month', TIMESTAMP '2024-01-31 08:00'), age(DATE '2024-03-01', DATE '2023-01-31'),
  TIMESTAMPTZ '2024-01-31 12:00+00' AT TIME ZONE INTERVAL '+08:00';
-- 2024 | 86400.0 | 2024-01-01 00:00:00 | 1 year 1 mon 1 day | 2024-01-31 20:00:00
```

## JSON

SQLite's JSON functions, ported from its `json.c` (3.55). A JSON argument is text that is
JSON or JSON5 (comments, trailing commas, unquoted keys, hexadecimal, `Infinity`, ...),
or a JSON value; anything else is `malformed JSON`. Functions that make JSON give a JSON
value (`typeof` is `'json'`, written minified, JSON5 made JSON); SQLite gives text.

A path of these functions (the standard's query functions have [another
language](#the-path-language)) starts with `$`, then `.key`, `."key"` or `[N]`, where
`N` can count from the end (`[#-1]` is the last element; `[#]` is one past it, for
appending).

| Function / operator | Result |
|---|---|
| `X -> P` | the JSON at P in X, NULL when there is none |
| `X ->> P` | the value at P as SQL: text, a number, a boolean, NULL; an array or object as JSON |
| `json(X)` | X minified |
| `json_extract(X, P, ...)` | one path: as `->>`; several: a JSON array of the values |
| `json_type(X [, P])` | `'null'`, `'true'`, `'false'`, `'integer'`, `'real'`, `'text'`, `'array'` or `'object'` |
| `json_valid(X [, F])` | 1 when X is JSON (F = 1, the default) or JSON5 (F = 2), else 0 |
| `json_error_position(X)` | the character where X stops being JSON5, 0 when it is |
| `json_array_length(X [, P])` | the elements of the array, 0 for another value |
| `json_array(V, ...)`, `json_object(K, V, ...)` | an array of the values, NULLs left out; an object of the pairs ([the standard's forms](#the-standards-constructors) have clauses) |
| `json_quote(V)` | V as JSON: text as a string, a number, `null` |
| `json_set(X, P, V, ...)` | X with V at each P, there or not |
| `json_insert(X, P, V, ...)` | X with V at each P that is not there |
| `json_replace(X, P, V, ...)` | X with V at each P that is there |
| `json_array_insert(X, P, V, ...)` | X with V inserted before the element at P |
| `json_remove(X, P, ...)` | X without the elements at the paths |
| `json_patch(X, Y)` | X merged with Y by RFC 7396 |
| `json_pretty(X [, I])` | X with one element a line, indented by I (four spaces) |

On the right of `->` and `->>` a number is an array index (`-1` the last element), other
text a key, unless it starts with `$` (a path) or `[` (`[2]`). NULL in, NULL out: a NULL
JSON argument or path gives NULL (`json_set` skips a NULL path).

In SQLite text values go into JSON as strings unless they come from a JSON function
(`json_array('[1]')` is `["[1]"]`, `json_array(json('[1]'))` is `[[1]]`); in flatql JSON
values go in as JSON, so a value of a JSON column does too. The differences:

- `->>`, `json_extract` give JSON's `true` and `false` as booleans (SQLite: 1 and 0) and
  numbers as an SQL literal of the same digits: `1.50` is a [decimal](sql.md#exact-decimals),
  so is an integer beyond ±(2⁵³−1), `1e2` is a REAL.
- Booleans go into JSON as `true` and `false`.
- `json_array(1, NULL)` is `[1]`, as the standard's `JSON_ARRAY` and PostgreSQL's give;
  SQLite gives `[1,null]`, and so did flatql until 0.12.0. `json_array(1, NULL NULL ON
  NULL)` and `jsonb_array(1, NULL)` keep the null.
- There is no JSONB: `jsonb(X)`, `jsonb_array`, `jsonb_object`, `jsonb_extract`,
  `jsonb_set`, `jsonb_insert`, `jsonb_replace`, `jsonb_array_insert`, `jsonb_remove`,
  `jsonb_patch`, the aggregates `jsonb_group_array` and `jsonb_group_object`, and
  `jsonb_each` and `jsonb_tree` are their `json_` functions (`jsonb_array` keeps NULLs,
  though), giving JSON values where
  SQLite gives JSONB blobs. A blob is not JSON (SQLite reads JSONB blobs, and
  `json_array(x'00')` gives `[null]` where flatql raises `JSON cannot hold BLOB values`);
  `json_valid(X, 4)` and `(X, 8)` are 0.
- 3.55 behavior where 3.54 differs: `json_array_insert`; keys `true`, `null`, `NaN` in
  JSON5; `json_error_position` after a complete value; `json_tree`'s `path` of its root
  row, its container's path.

`json_each(X [, P])` and `json_tree(X [, P])`, in FROM, give the elements of X (below P)
as rows: [Table-valued functions](sql.md#table-valued-functions).

### The standard's constructors

```sql
JSON_OBJECT([[KEY] k VALUE v | k : v] [, ...]
            [{NULL | ABSENT} ON NULL] [{WITH | WITHOUT} UNIQUE [KEYS]] [RETURNING type])
JSON_ARRAY([v] [, ...] [{NULL | ABSENT} ON NULL] [RETURNING type])
JSON_ARRAY(query [{NULL | ABSENT} ON NULL] [RETURNING type])
JSON_OBJECTAGG([KEY] k VALUE v | k : v
            [{NULL | ABSENT} ON NULL] [{WITH | WITHOUT} UNIQUE [KEYS]] [RETURNING type])
JSON_ARRAYAGG(v [ORDER BY ...] [{NULL | ABSENT} ON NULL] [RETURNING type])
JSON(text [{WITH | WITHOUT} UNIQUE [KEYS]])
JSON_SCALAR(v)
JSON_SERIALIZE(json [RETURNING type])
```

```sql
SELECT JSON_OBJECT('id' : 7, 'tags' : JSON_ARRAY('a', NULL, 'b'), 'note' : NULL ABSENT ON NULL);
-- {"id":7,"tags":["a","b"]}
SELECT JSON_ARRAY(SELECT x FROM (VALUES (2), (1)) AS v (x) ORDER BY x);
-- [1,2]
```

- The aggregates give an object or array of the group's rows, and NULL with no rows
  (SQLite's `json_group_object` and `json_group_array` give `{}` and `[]`). `JSON_ARRAY`
  of a query that gives no rows is `[]`.
- A NULL value is `null` in an object and left out of an array, unless the clause says
  otherwise. A NULL key is an error, as is a key that is JSON; a number, a boolean or a date
  as a key is its text.
- `WITH UNIQUE KEYS` makes a key given twice an error; without it both are written.
- Text goes in as a string, `v FORMAT JSON` as the JSON it holds. A JSON value goes in as
  JSON.
- The result is a JSON value, written without spaces (PostgreSQL's have some). `RETURNING`
  a text type gives text; another type is an error.
- `JSON_SCALAR(v)` is one value as JSON. `JSON_SERIALIZE` gives the text of JSON as it was
  written. `JSON(text)` without a clause is `json(text)`.
- After a key, `:x` is a colon and the column x; elsewhere it is a parameter.

Whether a text is JSON: [`IS JSON`](sql.md#is-json).

### The standard's query functions

```sql
JSON_VALUE(json, path [PASSING v AS name [, ...]] [RETURNING type]
           [{NULL | ERROR | DEFAULT e} ON EMPTY] [{NULL | ERROR | DEFAULT e} ON ERROR])
JSON_QUERY(json, path [PASSING v AS name [, ...]] [RETURNING type]
           [WITHOUT [ARRAY] WRAPPER | WITH [CONDITIONAL | UNCONDITIONAL] [ARRAY] WRAPPER]
           [{KEEP | OMIT} QUOTES [ON SCALAR STRING]]
           [b ON EMPTY] [b ON ERROR])   -- b: NULL | ERROR | EMPTY [ARRAY | OBJECT] | DEFAULT e
JSON_EXISTS(json, path [PASSING v AS name [, ...]]
            [{TRUE | FALSE | UNKNOWN | ERROR} ON ERROR])
```

```sql
SELECT JSON_VALUE('{"a": {"b": 5}}', '$.a.b' RETURNING INTEGER) + 1;   -- 6
SELECT JSON_QUERY('[1, 2, 3]', '$[*] ? (@ > $min)' PASSING 1 AS "min" WITH WRAPPER);   -- [2,3]
SELECT JSON_EXISTS('{"tags": ["x"]}', '$.tags[*] ? (@ == "x")');   -- 1
SELECT JSON_VALUE('{}', '$.a' DEFAULT 'none' ON EMPTY);   -- none
```

- `JSON_VALUE` gives the one scalar the path finds, as text or as the `RETURNING` type:
  `true` is `t` as text, JSON's `null` is NULL. An array, an object or several items are an
  error.
- `JSON_QUERY` gives JSON. Several items are an error without a wrapper; `WITH WRAPPER` puts
  what is found in an array, `WITH CONDITIONAL WRAPPER` only when it is not one item. With
  `RETURNING` a text type a string keeps its quotes, unless `OMIT QUOTES`.
- `JSON_EXISTS` is 1 when the path finds something, else 0.
- `ON EMPTY` is for a path that finds nothing, `ON ERROR` for an error: in a strict path, of
  a method, of a text that is not JSON (PostgreSQL raises that one), of a value that is not
  of the `RETURNING` type. Without them the result is NULL (`JSON_EXISTS`: 0). A text that is
  not a path, and a variable `PASSING` does not name, are always errors.
- `DEFAULT` takes any expression, a column too (PostgreSQL: no columns). It is computed only
  when it is needed, a constant one when the statement is prepared.
- A NULL JSON or path gives NULL, whatever the clauses.
- A name of `PASSING` without quotes is found in any case (`$Min` for `AS min`).

Rows of JSON: [`JSON_TABLE`](sql.md#json_table). A short form for a JSON column's members:
`t.doc.lines[0].qty.integer()`, the [simplified accessor](sql.md#the-simplified-accessor).

### The path language

A path is `[lax | strict]` and an expression. The path is any text: a column's too.

| In a path | |
|---|---|
| `$`, `@`, `$name` | the document; in a filter, the item; a value of `PASSING` |
| `.key`, `."a key"`, `.*` | a member; every member |
| `[0]`, `[1, 3 to last]`, `[*]` | elements, from 0; every element |
| `? (condition)` | the items for which it is true |
| `+ - * / %` | on numbers, exact at any size: `0.1 + 0.2` is `0.3` |
| `== != <> < <= > >=`, `&& \|\| !`, `(...) is unknown` | conditions; a comparison of a string with a number is unknown |
| `exists (path)`, `starts with "text"` | conditions |
| `1.5`, `0x1F`, `0o17`, `0b11`, `1_000`, `"text"`, `true`, `false`, `null` | values |
| `.type()`, `.size()`, `.keyvalue()` | the kind of an item; an array's length; an object's members as `{"key", "value", "id"}` |
| `.abs()`, `.floor()`, `.ceiling()` | of a number |
| `.date()`, `.time(p)`, `.time_tz(p)`, `.timestamp(p)`, `.timestamp_tz(p)` | a string as a date or time, `p` digits of the seconds' fraction |
| `.datetime()`, `.datetime("DD.MM.YYYY")` | the same, of the type the text or the [template](sql.md#cast--format) is of |
| `.double()`, `.number()`, `.decimal(p, s)`, `.integer()`, `.bigint()`, `.boolean()`, `.string()` | an item converted |

- `lax` (the default) takes an array as its elements where a member, a filter or a method
  needs one item, and an item as an array of one for `[...]`; a member or element that is
  not there is nothing. In `strict` each of these is an error.
- Keys are compared with their case; words such as `last` and `exists` have none.
- Without a template a date or time is `2024-01-02`, `12:34:56.789`, or both with a space or
  `T` between, a time with an offset (`+01`, `+05:30`) or `Z`. They compare with each other
  and with the dates and times of `PASSING`, not with strings; a time without a zone is in
  UTC, the session's. `JSON_VALUE` gives SQL's text (`2024-01-02 11:34:56+00`), `JSON_QUERY`
  a string of JSON (`"2024-01-02T12:34:56+01:00"`). A template's year of two digits is one
  of 1970 to 2069. Zones have no names (PostgreSQL takes `EST`).
- `@ like_regex "^a" flag "i"`: a [regular expression](sql.md#regular-expressions), the
  standard's; a backslash is written twice in a path (`"\\d+"`).
- PostgreSQL's own `.**` and string methods (`.lower()`, `.btrim()`, ...) are left out.
- SQLite's paths differ: `[#-1]` is `[last]` here, and a key with a `-` or a space needs
  quotes.

## Aggregates

| Aggregate | Result |
|---|---|
| `count(*)`, `count(X)` | the rows; the rows where X is not NULL |
| `sum(X)` | the sum; INTEGER when the values are and the sum fits, a decimal beyond that or when decimals are among them, a REAL when a REAL is, a `DECFLOAT(34)` when a DECFLOAT is; of intervals, an interval; NULL with no values |
| `total(X)` | the sum as a REAL; `0.0` with no values |
| `avg(X)` | the average: an [exact decimal](sql.md#exact-decimals) of at least 16 significant digits (of 1 and 2, `1.5000000000000000`), a REAL with a REAL among the values, a `DECFLOAT(34)` with a DECFLOAT, an interval of intervals; NULL with no values |
| `min(X)`, `max(X)` | the smallest / largest non-NULL value, as it is |
| `group_concat(X [, Y])`, `string_agg(X, Y)` | the non-NULL values joined by Y (`,` without Y) |
| `json_group_array(X)` | a JSON array of the values, NULL as `null`; `[]` with no rows |
| `json_group_object(K, V)` | a JSON object of the pairs, rows with a NULL key left out; `{}` with no rows |
| `JSON_ARRAYAGG(X [ORDER BY ...])`, `JSON_OBJECTAGG(K VALUE V)` | the [standard's](#the-standards-constructors): NULLs left out of the array; NULL with no rows |
| `median(Y)` | the middle value, or the mean of the middle two, a REAL; NULL with no values |
| `percentile(Y, P)` | the value at P percent (0 to 100) of the values in order, a REAL |
| `percentile_cont(Y, P)` | the same with P a fraction (0 to 1): `percentile(Y, P * 100)` |
| `percentile_disc(Y, P)` | the first value in order with at least the fraction P of the values up to it, as it is: a number, a text, a date |
| `listagg(X [, Y]) WITHIN GROUP (ORDER BY ...)` | the standard's `string_agg`: the values in that order joined by Y (`''` without Y); `ON OVERFLOW ERROR` after Y is accepted (no limit to overflow), `TRUNCATE` is not |
| `rank(A, ...) WITHIN GROUP (ORDER BY X, ...)`, `dense_rank`, `percent_rank`, `cume_dist` | what the [window function](#window-functions) of that name would give a row of the values A among the group's rows |
| `every(X)`, `bool_and(X)` | TRUE when each non-NULL X is true; NULL with none |
| `any(X)`, `some(X)`, `bool_or(X)` | TRUE when some non-NULL X is true; NULL with none |
| `any_value(X)` | one of the non-NULL values (the first); NULL with none |
| `array_agg(X)` | an [array](sql.md#arrays) of the values, NULLs too, in the order of its `ORDER BY`; NULL with no rows |
| `var_pop(X)`, `var_samp(X)` | the variance, of all there is or of a sample (over N − 1; NULL with fewer than two values): a decimal of INTEGERs and decimals, a REAL with a REAL among them, a `DECFLOAT(34)` with a DECFLOAT |
| `stddev_pop(X)`, `stddev_samp(X)` | the standard deviation: the square root of the variance, of its type |
| `covar_pop(Y, X)`, `covar_samp(Y, X)`, `corr(Y, X)` | the covariance and the correlation coefficient (−1 to 1), REALs |
| `regr_slope(Y, X)`, `regr_intercept(Y, X)`, `regr_r2(Y, X)` | the least-squares line through the points: its slope, where it meets the Y axis, how well it fits (0 to 1); NULL when all Xs are equal |
| `regr_count(Y, X)`, `regr_avgx(Y, X)`, `regr_avgy(Y, X)`, `regr_sxx(Y, X)`, `regr_syy(Y, X)`, `regr_sxy(Y, X)` | what the line is made of: the number of points, the means, the sums of squared differences from them and of the differences' products |
| `xmlagg(X [ORDER BY ...])` | the [XML](sql.md#xml-of-rows-and-values) values one after the other, NULLs left out; NULL with no other |
| `collect(X)` | a [multiset](sql.md#multisets) of the values, NULLs too; NULL with no rows |
| `fusion(M)` | the elements of all the multisets M in one; NULL with no multiset but NULLs |
| `intersection(M)` | a multiset with each value as often as in the M that has it least; NULL likewise |

`DISTINCT` (`count(DISTINCT x)`) counts each value once. `ORDER BY` in the arguments
(`group_concat(name, ', ' ORDER BY name DESC)`) feeds the aggregate its values in that
order, as in SQLite 3.44 and later; without it they come in the order of the rows.
NULLs are skipped by every aggregate but `count(*)`, `array_agg`, `collect`,
`json_group_array`, and `json_arrayagg` with `NULL ON NULL`; objects keep them as values. `sum` adds
integers exactly, whatever their order: an INTEGER when the sum is within ±(2⁵³−1), else
a decimal, where SQLite raises `integer overflow` past 2⁶³; decimals are added
exactly too, and one REAL makes the sum a REAL. DECFLOATs are added exactly and the sum
rounded to 34 digits once. Of infinities of both signs (`9e999` and `-9e999`) `sum`, `avg` and
`total` are NULL, as `9e999 - 9e999` is and as in SQLite; PostgreSQL has `NaN`. `avg` is the
exact sum over the count: write `round(avg(X), 2)` for fewer digits, `avg(CAST(X AS REAL))` for a
REAL. `FILTER (WHERE expr)` feeds an aggregate only the rows where expr is true; every
aggregate is also a window function ([SQL](sql.md#window-functions)).

The variances and what follows them (the standard's T621; SQLite has none) give PostgreSQL's
results. The variance of exact numbers is computed exactly and has the digits a quotient has
(`var_pop` of 60 and 49 is `30.2500000000000000`); the functions of two arguments compute with
REALs, Y, the dependent variable, first, over the rows where neither is NULL, and are NULL with no
such row (`regr_count` 0). None takes `DISTINCT` (`DISTINCT is not allowed in VAR_POP()`:
the standard's rule; PostgreSQL takes it).

```sql
SELECT region, stddev_samp(amount), regr_slope(amount, month) FROM sales GROUP BY region;
```

`median`, `percentile`, `percentile_cont` and `percentile_disc` are SQLite's
(`SQLITE_ENABLE_PERCENTILE`). They put the non-NULL Ys in order and take the place
P × (N − 1) in it (from 0): between two values, `percentile` and `percentile_cont` draw a
straight line (`percentile(Y, 25)` of 10, 20, 30, 40, 50 is `20.0`; `median` of 1, 2, 3, 4
is `2.5`); `percentile_disc` gives one of the values, as in the standard: of 1, 2, 3, 4
`percentile_disc(Y, 0.3)` is `2` (SQLite takes the lower neighbour as a REAL, `1.0`), and
its Ys may be of any type that is ordered. For the other three a Y that is text or a blob
is an error (`input to median() is not numeric`), as is an infinite one; P
must be a number in its range and the same on every row (within 0.001: `the fraction
argument to percentile() is not the same for all input rows`). The standard's form,
`percentile_cont(0.5) WITHIN GROUP (ORDER BY y)`, is the same as `percentile_cont(y, 0.5)`,
for these four only (SQLite's `SQLITE_ENABLE_ORDERED_SET_AGGREGATES`; `median() WITHIN GROUP
(ORDER BY y)` too); with `ORDER BY y DESC` P counts from the largest. They keep every value
in memory.

```sql
SELECT region, median(amount), percentile_cont(0.9) WITHIN GROUP (ORDER BY amount)
FROM sales GROUP BY region;
```

`rank(A) WITHIN GROUP (ORDER BY X)` is the standard's hypothetical set function (T612;
PostgreSQL's too, SQLite has none): where a row with the value A would stand. It takes a value for
each `ORDER BY` term, the same for all rows of a group (`the arguments of rank() are not the same
for all input rows`), compared with it as `=` does; without rows the rank is 1. NULLs stand
where `ORDER BY` has them. `FILTER` goes with it, `DISTINCT` and `OVER` do not.

```sql
-- the place an amount of 100 would have in each region
SELECT region, rank(100) WITHIN GROUP (ORDER BY amount DESC) FROM sales GROUP BY region;
```

`grouping(X, ...)`, in a query with `GROUP BY`, tells which of its arguments, each a
`GROUP BY` term, a row of [grouping sets](sql.md#grouping-sets) does not group by: a bit
for each, the last argument the lowest, 1 when the row's set leaves that term out (its
value `NULL`). `grouping(a, b)` is 0 for a row grouped by both, 1 by `a` only, 3 by none.
Without grouping sets it is 0. It is PostgreSQL's `GROUPING`, in the result, `HAVING` and
`ORDER BY` only.

## Window functions

These take `OVER` and nothing else; a row's partition is its rows in the window's order.
Only `first_value`, `last_value` and `nth_value` read the frame.

| Function | Result |
|---|---|
| `row_number()` | the row's number in its partition, from 1 |
| `rank()` | the number of its first peer (ties get the same rank, then a gap) |
| `dense_rank()` | the number of its peer group, from 1 (no gaps) |
| `percent_rank()` | (rank − 1) / (rows − 1), a REAL; `0.0` for a partition of one row |
| `cume_dist()` | (rows up to its last peer) / rows, a REAL |
| `ntile(N)` | which of N groups of nearly equal size the row falls in (the larger first); N of the partition's first row |
| `lag(X [, N [, D]])` | X of the row N (1) rows before, else D (NULL); N and D of the current row; N may be negative |
| `lead(X [, N [, D]])` | X of the row N (1) rows after, else D (NULL) |
| `first_value(X)`, `last_value(X)` | X of the frame's first / last row; NULL for an empty frame |
| `nth_value(X, N)` | X of the frame's Nth row (N of the current row, a positive integer), else NULL |

`ntile` and `nth_value` raise SQLite's errors (`argument of ntile must be a positive
integer`, `second argument to nth_value must be a positive integer`); `FILTER` with one of
these is an error, as in SQLite.

The standard's null treatment goes after the call, before `OVER`: `lag(x) IGNORE NULLS
OVER w` counts only the rows whose X is not NULL (for `lead`, `lag`, `first_value`,
`last_value` and `nth_value`; `RESPECT NULLS` is the default), and `nth_value(x, 2) FROM
LAST OVER w` counts from the frame's end (`FROM FIRST` is the default; PostgreSQL has
neither `FROM`).

Two functions stand inside an argument of an aggregate with `OVER` (the standard's nested
window functions, T619; SQLite and PostgreSQL have none):

| Function | Result |
|---|---|
| `ROW_NUMBER(marker)` | the place in its partition, from 1, of the row the marker names |
| `VALUE_OF(X AT marker [+ n \| - n] [, default])` | X on the row n after or before the one the marker names; outside the partition the default, else NULL |

The markers are `CURRENT_ROW` (the row the result is for), `FRAME_ROW` (the row of the frame
being added), `BEGIN_FRAME`, `END_FRAME`, `BEGIN_PARTITION` and `END_PARTITION`. n is a number
or a parameter: an integer, or NULL for the default.

```sql
SELECT id, sum(CASE WHEN price > VALUE_OF(price AT CURRENT_ROW) THEN 1 ELSE 0 END)
  OVER (PARTITION BY share) AS higher FROM trades;   -- how many of the share cost more
```

`EXCLUDE` counts for the frame's first and last row; `FILTER` does not. Such an aggregate is
computed again over each frame, so a large frame takes time. Elsewhere, in `FILTER`, in another
window function or in an aggregate inside the argument they are an error: `misuse of nested
window function value_of()`.

The functions of a row pattern, `prev`, `next`, `first`, `last`, `classifier` and `match_number`,
are only within [`MATCH_RECOGNIZE`](sql.md#row-pattern-recognition) and a window's `PATTERN`.

## Collations

`BINARY` (the default: bytes), `NOCASE` (ASCII letters without case) and `RTRIM`
(trailing spaces ignored), in `COLLATE` and in column declarations. A `CHAR(n)` column that
declares none compares as `RTRIM` does. `UCS_BASIC` (the standard's: by code points) and `"C"`
(PostgreSQL's) are the order of `BINARY` by other names.

`COLLATION FOR (x)` is the name of an expression's collation, `binary` when it has none, and `NULL`
for a column of two that differ. `SET COLLATION 'nocase'` makes one the session's: the statements
given after it compare all texts by it, except where they write `COLLATE`, until `SET NO
COLLATION`. The views, `CHECK`s, triggers and routines they use keep their meaning, and so do
indexes: one of another collation is not used. `FOR latin1, utf16` makes it that of the texts of
these [character sets](sql.md#character-sets) only, or of none with `SET NO COLLATION`; a text
without one is of `UTF8` and of `SQL_TEXT`, also a string that is compared with a column of
another.

```sql
SET COLLATION 'nocase';
SELECT 'a' = 'A', 'a' = 'A' COLLATE BINARY;    -- 1 | 0
SET NO COLLATION;
SELECT COLLATION FOR ('a' COLLATE ucs_basic);  -- ucs_basic
```

Which one compares two texts does not depend on which is on the left (the standard's rule, read as
PostgreSQL does): one written with `COLLATE`, else the one a column declares, else `CHAR(n)`'s, else
`BINARY`. Two of the same kind that differ are an error, until a `COLLATE` says which:

```sql
CREATE TABLE names (a TEXT COLLATE NOCASE, b TEXT, c TEXT COLLATE RTRIM);
INSERT INTO names VALUES ('Ann', 'ann', 'Ann ');
SELECT a = b, b = a FROM names;             -- 1 | 1
SELECT a = c FROM names;
-- error: could not determine which collation to use for string comparison
SELECT a = c COLLATE RTRIM FROM names;      -- 1
SELECT 'a' COLLATE NOCASE = 'A' COLLATE BINARY;
-- error: collation mismatch between explicit collations "nocase" and "binary"
```

The same goes for `IN`, `BETWEEN`, `CASE x WHEN`, `USING`, `max(a, b)`, `nullif(a, b)` and the
columns of `UNION`. A column that declares `COLLATE BINARY` declares one; a column of a subquery or
a view, and a `CAST`, have their column's. Another expression (`a || 'x'`) has none but that of a
`COLLATE` in it.

### Your own collations

`CREATE COLLATION` makes one of a database, from another: its order, with the spaces at the end
ignored (`PAD SPACE`), or not (`NO PAD`); without either, as the other has it. It is the
standard's: `FOR utf8` names the [character set](sql.md#character-sets) it is for, and may be left
out, as in PostgreSQL. It is recorded, not enforced: any text can be compared with it. An order of
another kind comes from an [extension](extensions.md#collations).

```sql
CREATE COLLATION label FROM nocase PAD SPACE;
CREATE TABLE parts (code TEXT COLLATE label UNIQUE);
INSERT INTO parts VALUES ('Bolt');
INSERT INTO parts VALUES ('BOLT ');
-- error: UNIQUE constraint failed: parts.code
SELECT code, COLLATION FOR (code) FROM parts WHERE code = 'bolt  ';  -- Bolt | main.label
```

- Its name is looked for as a [distinct type](sql.md#distinct-types)'s is: in the database of the
  object that names it, or along the [SQL path](sql.md#sql-paths) when one is set; `db.name` says
  which. A column may have one of any database of its directory, not of an attached one. A
  built-in name cannot be taken.
- It keeps the order itself: the collation it is made from may be dropped.
- `DROP COLLATION` gives the columns, domains and indexes that have it the default one again,
  `BINARY`, as the standard says; no `UNIQUE` can fail by that, since `BINARY` takes no two
  different texts for equal. A view, a trigger, a routine or an expression (`CHECK`, a generated
  column, an index's) that names it refuses the drop, and goes with it under `CASCADE`. `DROP
  SCHEMA` does the same for those of its database. (PostgreSQL refuses for a column too, and its
  `CASCADE` drops the column.)
- `CREATE TABLE ... AS` and `LIKE` give the new columns the collations of the old.
- They are kept in [`flatql.collations`](metadata.md#stored-flatql);
  `INFORMATION_SCHEMA.COLLATIONS` shows them with the built-in ones.
