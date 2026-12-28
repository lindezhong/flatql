# Schema and types

A column's type is declared by `CREATE TABLE`, or, for a file nobody declared, given by the
file's own [schema](#a-tables-schema-in-its-file), else inferred from its data. Either way it
decides what the column holds and how it compares.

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

Without a declaration and without a schema in the file, the columns are the keys of the records
in the order they first appear (a CSV file: its header), and each gets the narrowest type that
holds all its values:

| The column's values (NULLs aside) | JSON / YAML | CSV |
|---|---|---|
| integers | INTEGER | INTEGER, when each text is the integer as flatql writes it (`7`, not `007` or `+7`) |
| integers and numbers with a point | REAL | REAL, the same way (`2.5`, not `1.50`) |
| `true` / `false` | BOOLEAN | BOOLEAN (`true`, `false` exactly) |
| strings | TEXT | TEXT |
| nested objects and arrays | JSON | (never: CSV text stays TEXT) |
| anything else, or nothing | ANY | TEXT |

A [workbook](tables-and-files.md#excel)'s sheet is as JSON, with DATE, TIME and TIMESTAMP for the
numbers its cells show as such.

An inferred type widens on a write instead of refusing it: INTEGER to REAL, else to ANY
(TEXT in CSV). It is inferred again at the next open.

## A table's schema in its file

A JSON or YAML file whose [records are its `rows`](tables-and-files.md#a-table-in-an-object) may
describe them, as [JSON Schema](https://json-schema.org/) in the same object. When no `CREATE
TABLE` declared the table, its columns are the ones described there, so that the file alone is
enough:

```json
{
  "$schema": "./notes.json",
  "type": "object",
  "description": "What to remember",
  "properties": {
    "rows": {
      "type": "array",
      "items": {
        "type": "object",
        "properties": {
          "id": {"type": "integer"},
          "title": {"type": "string", "maxLength": 20, "description": "Shown in lists"},
          "price": {"type": ["number", "null"], "x-sql-type": "decimal(8,2)"},
          "done": {"type": ["boolean", "null"], "default": false}
        },
        "required": ["id", "title"],
        "x-primary-key": ["id"]
      }
    }
  },
  "rows": [
    {"id": 1, "title": "hello", "price": 1.50, "done": false}
  ]
}
```

This is the file flatql makes for a new table (after `COMMENT ON TABLE` and `COMMENT ON
COLUMN`); YAML has the same keys in block style. It is the table `CREATE TABLE notes (id INTEGER
PRIMARY KEY, title VARCHAR(20) NOT NULL, price decimal(8,2), done BOOLEAN DEFAULT false)`,
checked on writes and when the file is read as a declared one is.

| JSON Schema | SQL |
|---|---|
| `type`: `integer`, `number`, `string`, `boolean` | `INTEGER`, `REAL`, `TEXT`, `BOOLEAN` |
| `string` with `maxLength` | `VARCHAR(n)` |
| `string` with `format`: `date`, `date-time` | `DATE`, `TIMESTAMPTZ` |
| `string` with `contentEncoding`: `base64` | `BLOB` |
| `array`, `object` | `JSON` |
| several types (`null` aside); no `type` | `ANY`; no type |
| `x-sql-type` | the type as SQL writes it, whatever the rest says |
| `x-base-type` | the type in place of `x-sql-type` where its domain, its type or its extension is not there |
| a `type` without `null`, for a key that is in `required` or has a default | `NOT NULL` |
| `default`; `x-default` | `DEFAULT`: a constant; an SQL expression (`"current_date"`) |
| `description`: at the top, of a column | the table's comment, the column's (`obj_description`, `col_description`) |
| `x-primary-key`: `["a", "b"]` | `PRIMARY KEY (a, b)` |
| `x-unique`: `[["a"], ["b", "c"]]` | `UNIQUE (a), UNIQUE (b, c)` |
| `x-check`: `["price > 0"]` | `CHECK (price > 0)` |
| `x-collate`: `"nocase"` | `COLLATE nocase`; left out when there is no such collation |
| `x-generated`: `"(price * 2) STORED"` | `AS (price * 2) STORED` |

- A column described by other means (`$ref`, `anyOf`, `enum` without a `type`...), and a key of the
  records that the schema does not list, get the type their values have, as above; other words of
  JSON Schema (`minimum`, `pattern`...) are not checked.
- An `x-` key that is not what the table says is an error (`column a: x-sql-type foo( is no type`).
- `$schema` may name another file instead, JSON or YAML, relative to this one: when the file has
  no `properties.rows` of its own, that file's are used. It must be inside the database's
  directory; a missing one is an error. An address (`https://...`) is never fetched: the types are
  inferred.
- Once the table is declared (`CREATE TABLE` adopts the file), the metadata has the say and the
  schema is not read. Until then it cannot be altered or indexed.
- `flatql.comments` lists the comments the metadata has, not these.

The schema of a declared table is written by flatql:

- Every statement that changes the table's structure or its comments (`CREATE TABLE` over the
  file, `ALTER TABLE`, `COMMENT ON`, `ALTER DOMAIN`...) writes it again, in the same commit; the
  records keep their bytes. `RENAME TO` puts the file's new name into `$schema`.
- What the table does not decide stays: other keys (`title`, `examples`, `minimum`...), a
  column's as long as the column, and a column's description that means what the table says,
  as it is written. A comment inside a value written again goes.
- A schema edited by hand changes nothing: the metadata has the say, and the next change of the
  structure writes over it. `PRAGMA integrity_check` tells: `the $schema of mydb/notes.json is
  not table notes: column title`.
- `$schema` naming anything but the file itself is set to the file at the next change of the
  structure, with the whole schema; the other file is not written.
- Foreign keys, indexes, triggers, the names of constraints, `AUTOINCREMENT`, identities,
  periods and `WITHOUT ROWID` are only in the metadata; so are the constraints of domains.
- In a table that is only records (an array) nothing of this is written.
- A row may lack a key that has a default (`ADD COLUMN` does not write the rows), so that key is
  not `required`. The dates `infinity` and those before the year 1 are text that JSON Schema's
  `format` does not allow, though the table does.

### In the notes of an Excel sheet

A [sheet](tables-and-files.md#excel) says the same in the notes of the cells that name its columns
(*Review, New Note*; old versions of Excel call them comments), as SQL:

| Cell | Its note |
|---|---|
| A1 `id` | `INTEGER PRIMARY KEY`<br>`TABLE: UNIQUE (customer, amount)`<br>`TABLE: -- All orders` |
| B1 `customer` | `VARCHAR(20) NOT NULL` |
| C1 `amount` | `decimal(8,2) CHECK (amount > 0)`<br>`-- With tax` |
| D1 `paid` | `BOOLEAN DEFAULT false` |

- A note is what `CREATE TABLE` has after the column's name: a type, `PRIMARY KEY`, `NOT NULL`,
  `UNIQUE`, `DEFAULT`, `CHECK`, `COLLATE`, `AS (...)`. A line that begins with `--` is the column's
  comment.
- The first column's note may have the table's own lines, which begin with `TABLE:`: a constraint
  of several columns, or after `--` the table's comment.
- A name on a first line of its own (`Ana:`), as Excel begins a note, is passed over.
- Any other note is its reader's: `in EUR`, `Total amount`, a type flatql does not have. It says
  nothing of the table and is never changed; the column's type is inferred. So is that of a column
  without a note.
- Notes that are SQL but do not fit the sheet (`UNIQUE` of a column that is not there) fail the
  read.

What is said above of `$schema` holds for notes: the metadata has the say once the table is
declared, every change of the structure or of a comment writes the notes that differ in the same
commit, `PRAGMA integrity_check` tells of others (`the notes of mydb/sales.xlsx are not table
orders: column amount`), and foreign keys, indexes and the names of constraints are not in them. A
column of a domain, or of an extension's type, has the type it is made of. A sheet that `CREATE
TABLE` makes has notes, but `WITH (schema = 'none')`; one that is there already and has no such
notes gets none, but `WITH (schema = 'self')`.

Notes are flatql's check of what statements write, and of the file in `integrity_check`. Excel does
not check them; its own data validation is another thing, which flatql keeps and does not read.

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
