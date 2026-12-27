# Schema and types

A column's type is declared by `CREATE TABLE`, or, for a file nobody declared, inferred
from its data. Either way it decides what the column holds and how it compares.

## Declared types

The declared type is enforced on every write and when the file is read: a value is
converted when nothing is lost, refused otherwise (as SQLite's `STRICT` tables). The type
names and what they accept are in [SQL](sql.md#types). A value in the file that does not
fit fails the read with the file, line and column:

```
notes.json:12:3: column age: TEXT value x does not fit its type INTEGER
```

A key in the data that the table does not declare is an error too (flatql never drops
data silently), and so is a key that differs from a column only in case: the file's
keys are matched exactly.

A key a record lacks reads as the column's `DEFAULT` (or NULL), and stays absent when the
file is written back unless that record's value changes.

`CHECK` constraints are checked on writes, not on reads: a row of the file that breaks
one is read (and found by queries); `CREATE TABLE` over an existing file checks every
row, and an `UPDATE` of a row checks it again. A [domain](sql.md#domains)'s constraints
are checked the same way; its column holds its base type's values in the file.

## Inferred types

Without a declaration, the columns are the keys of the records in the order they first
appear (a CSV file: its header), and each gets the narrowest type that holds all its
values:

| The column's values (NULLs aside) | JSON / YAML | CSV |
|---|---|---|
| integers | INTEGER | INTEGER, when each text is the integer as flatql writes it (`7`, not `007` or `+7`) |
| integers and numbers with a point | REAL | REAL, the same way (`2.5`, not `1.50`) |
| `true` / `false` | BOOLEAN | BOOLEAN (`true`, `false` exactly) |
| strings | TEXT | TEXT |
| nested objects and arrays | JSON | (never: CSV text stays TEXT) |
| anything else, or nothing | ANY | TEXT |

An inferred type widens on a write instead of refusing it: INTEGER to REAL, else to ANY
(TEXT in CSV). It is inferred again at the next open.

## In the files

| SQL | JSON | YAML | CSV |
|---|---|---|---|
| NULL | `null` | `null` | an empty field |
| INTEGER, REAL | a number (a REAL that is whole is `1.0`) | the same | its text |
| DECIMAL | a number with the digits of its scale (`1.50`) | the same | its text |
| DECFLOAT | a number with its digits and exponent (`1.50`, `1E+400`) | the same | its text |
| TEXT | a string | a string, quoted when it could read as something else | its text, quoted when needed |
| BOOLEAN | `true` / `false` | `true` / `false` | `true` / `false` |
| JSON | nested, as written | a nested block or flow collection | the JSON text |
| [XML](sql.md#xml) | a string: its text | a string, quoted when needed | its text |
| `XML(SEQUENCE)` | a list of its items by their kinds: `[{"element": "<a/>"}, {"xs:integer": "1"}]` | the same list | the list as JSON |
| BLOB | base64 text | base64 text | base64 text |
| an [array](sql.md#arrays) | an array of its elements, each as in this table | a nested block or flow collection | the JSON array's text |
| a [row](sql.md#rows), a value of a [structured type](sql.md#structured-types) | an object of its fields or attributes, each as in this table | a nested block or flow collection | the JSON object's text |
| a [reference](sql.md#references) | the integer or the string it is | the same | the same |
| DATE, TIME, TIMETZ, TIMESTAMP, TIMESTAMPTZ, INTERVAL | a string: its text | a string, quoted when needed | its text |

Integers in a file must be within ±(2⁵³−1): a larger one is an error, but in a `DECIMAL`
column, or one declared `ANY` (write it with a point or as text).

A [`DECIMAL`](sql.md#types) column is read from the digits in the file, never through a
double: `0.10` is 0.10, and 30 digits are 30 digits. In a `DECIMAL(6, 2)` a `7` reads as
`7.00` and stays `7` in the file until it is changed; a number with more digits (`1.2345`)
is kept as it is. In a column declared `ANY`, a number with a point is a decimal and one with an
exponent a REAL, so flatql writes a REAL there with one: `1.5e0`. A `DECFLOAT` column is read
from its digits and exponent too; in one declared `ANY` a DECFLOAT is written without exponent,
and read as the decimal it is.

A JSON column's string in a JSON or YAML file is a JSON string: `"5"` is the text 5, not a number,
and `"[1]"` no array. In CSV the field is JSON's text: `5` a number, `"""5"""` a string.

### Dates and times in the files

A [date/time](sql.md#dates-and-times) column's value is written as the text PostgreSQL's JSON
gives it (`to_json`): `2024-01-31`, `08:05:00.5`, `2024-01-31T08:00:00`,
`2024-01-31T00:00:00+00:00` (a `TIMESTAMPTZ` in UTC), `08:05:00+05:30` (a `TIMETZ`), `1 day
02:00:00`, `0044-03-15 BC`, `infinity`. Reading takes any text the type reads (`20240131`,
`2024-01-31 08:00`, an offset, `P1DT2H`), and a record not written by a statement keeps its text
as it was. Text that is no value of the type fails the read with the file and line (`column d:
TEXT value 2024-13-01 does not fit its type date`). Inference is unchanged: such text in a file
nobody declared is TEXT.
