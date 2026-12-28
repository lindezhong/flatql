# Tables and files

> The codecs below are in; opening directories and files as databases comes with the
> storage layer (see [ARCHITECTURE.md](../ARCHITECTURE.md#status)). This chapter says how
> flatql reads your files and how it will write them back.

A table is a file: `notes.json`, `notes.jsonc`, `notes.csv`, `notes.yaml` or `notes.yml`; or a
sheet of an Excel workbook ([below](#excel)).
flatql reads any valid layout, and when SQL changes some rows it writes back only those:
the rest of the file keeps its bytes, comments included, so `git diff` shows the change
and nothing else.

## JSON

```jsonc
// notes.json: an array of objects, one per row
[
  {"id": 1, "title": "hello", "done": false},   // comments are fine
  {
    "id": 2,
    "title": null,
    "done": true,
  },                                            /* so are trailing commas */
]
```

- JSON as RFC 8259 defines it, plus `//` and `/* */` comments and trailing commas (JSONC),
  in `.json` and `.jsonc` alike. flatql never adds a comment or a trailing comma a file
  does not already use.
- A key appears once in an object; a missing key reads as the column's `DEFAULT` (NULL without
  one), and stays missing when the file is written back unless that row's value changes.
- `null`, `true` / `false`, numbers and strings map to SQL values; a nested array or
  object is a JSON value (see [SQL](sql.md#where-flatql-differs-from-sqlite)), kept as
  written until SQL changes it.

## CSV

```csv
id,title,done
1,hello,false
2,,true
3,"a ""quoted"", multi
line title",false
```

- RFC 4180: the first line names the columns; a field with the delimiter, a quote or a
  line break is quoted, and quotes inside it doubled.
- An unquoted empty field is NULL, `""` is the empty string.
- In a file of one column a NULL is an empty line, and empty lines at the end of a file are no
  rows: a table's last rows are gone when it is opened again if they are NULL. A second column, or
  another format, keeps them.
- Values are text until the table's declared types (or inference) say otherwise.
- `CREATE TABLE ... USING csv WITH (delimiter = ';')` picks another delimiter; a tab
  reads TSV. `delimiter` is the one option of csv, `schema` that of [json and
  yaml](#a-table-in-an-object): another name fails (`the csv format has no option quote`).
- Each line keeps its line ending (CRLF or LF); new files use CRLF. A byte order mark is
  kept.

## YAML

```yaml
# notes.yaml: a sequence of mappings, one per row
- id: 1
  title: hello      # comments are kept
  done: false
- id: 2
  title: |
    a block of
    two lines
  done: true
- {id: 3, title: 'flow style', done: false}
```

flatql reads a subset of YAML that covers tables:

| Supported | Refused, with a message |
|---|---|
| block mappings (`- key: value`), one-line flow mappings (`- {k: v, l: [a, b]}`) | anchors `&`, aliases `*`, merges `<<` |
| plain, `'single'` and `"double"` quoted scalars on one line | tags (`!!str`) |
| `\|` block scalars (`\|-`, `\|+`, an indentation digit) | several documents (`---` twice) |
| nested block mappings and sequences, one-line flow collections (`[a, b]`): JSON values | complex keys (`? `), `>` folded scalars |
| comments, an optional `---` at the start | scalars over several lines; `.inf` / `.nan` inside a nested value |

- Types follow YAML 1.2's core schema: only `true` / `false` are booleans (`yes` and `no`
  are text), `null`, `~` and an empty value are NULL, `0x1F` and `0o17` are integers.
- A string flatql writes is quoted whenever it could read back as something else
  (`"yes"`, `"12"`, `"2026-12-01"`, `"a: b"`); a value it replaces keeps its quoting
  style, and a `|` block stays a block.
- A nested value SQL changes stays a block if it was one (indented as it was), else is
  written as one-line flow; a nested value in a new row is a block.

## A table in an object

The records may also be the `rows` of a JSON object or of a YAML mapping that has a `$schema`. A
file that flatql makes for a new table is one, and describes the table as [JSON
Schema](schema-and-types.md#a-tables-schema-in-its-file), which editors and other programs read:

```sql
CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT);         -- an object with $schema
CREATE TABLE plain (id INTEGER) WITH (schema = 'none');          -- an array of records
CREATE TABLE team (name TEXT) USING yaml WITH (schema = 'none'); -- a sequence of mappings
```

A file that is there already stays what it is: one that is only records never gets a `$schema`,
whatever `ALTER TABLE` does to its table. The least a table in an object has:

```json
{
  "$schema": "./notes.json",
  "rows": [
    {"id": 1, "title": "hello"}
  ]
}
```

```yaml
$schema: ./notes.yaml
rows:
  - id: 1
    title: hello
```

- Both keys must be there, once each; they and any others may come in any order. Another
  object or mapping is no table: `a table is an array of objects, or an object with $schema
  and rows`.
- SQL changes the records as in the other form. What is around `rows`, comments too, keeps
  its bytes, after `VACUUM` too.
- A YAML table whose rows are all deleted has `rows: []`; nothing after `rows:` is an empty
  table too.
- YAML's mapping is written in block style; its other values may be anything flatql reads as JSON
  in a record.
- Each change of the table's structure or comments is written to the schema, by the same
  commit; without metadata the schema gives the table its columns: [A table's schema in its
  file](schema-and-types.md#a-tables-schema-in-its-file).
- flatql 0.13.0 and earlier do not read this form (`a table is an array of objects`).

## Excel

A sheet of a workbook (`.xlsx`, or `.xlsm`, with macros) is a table; the workbook is a
[database](databases.md#a-workbook).

| | A | B | C | D |
|---|---|---|---|---|
| 1 | **id** | **customer** | **day** | **total** |
| 2 | 1 | Ana | 2026-03-02 | 14 |
| 3 | 2 | Ben | 2026-03-05 | 48 |

- The first row with a value names the columns, from its first cell to its last; the rows below
  are the table's. A row whose cells are all empty is none, wherever it is.
- A sheet with an Excel table (*Insert, Table*) is that table, wherever it is on the sheet; its
  total row and the cells around it are not read.
- Any other sheet is no table: one that is empty, a chart, one with a column's name missing or
  there twice, with values beside the named columns, or with two Excel tables. It is not listed; a
  query of it says why: `sheet readme is no table: B3 has a value, but B1 names no column`.

| Cell | Value |
|---|---|
| a number | INTEGER, or REAL when a cell of the column has a fraction |
| a number with a date's format, a time's, both | DATE, TIME, TIMESTAMP (a column with dates and timestamps is TIMESTAMP) |
| `TRUE`, `FALSE` | BOOLEAN |
| text, digits too (`007`) | TEXT; its fonts are not read |
| a formula | the value Excel saved for it |
| empty; an error (`#N/A`, `#DIV/0!`) | NULL |

- What a cell shows and what it holds may differ: flatql reads what it holds. `0.5` with the
  format `0%` is `0.5`; a duration (`[h]:mm`) is a number of days.
- flatql computes no formula. A program that writes workbooks without computing them leaves
  formulas without a value (openpyxl does); such a sheet is no table until Excel saves the file.
- Both of Excel's date systems are read (since 1900, since 1904). 1900-02-29, which Excel has and
  the calendar does not, is read as its number, 60.

What a statement writes there:

| SQL | In the workbook |
|---|---|
| UPDATE a value | only that cell, in its own style; every other cell, sheet, chart and picture stays as it was |
| INSERT | a row under the last one, each cell in the style of the one above; an Excel table grows with it |
| DELETE | the row goes from the sheet, all of it, and the rows below move up, as *Delete Sheet Rows* does |
| INTEGER, REAL, BOOLEAN | a number, `TRUE` or `FALSE` |
| DECIMAL | a number; text when it has more than 15 digits, all that Excel keeps |
| DATE, TIME, TIMESTAMP | Excel's number, with a format that shows it; text for what Excel has no number for: a time zone, years before 1900, parts of a millisecond |
| TEXT, and all other types | text: `007` stays `007`; BLOB is base64, JSON and arrays their JSON |
| NULL | an empty cell |
| CREATE TABLE | a new sheet, the last one: the names in row 1, a [note](schema-and-types.md#in-the-notes-of-an-excel-sheet) on each, a number format for each column's type (`0.00`, a date's, text) |
| ALTER TABLE ... RENAME TO | the sheet's new name, in every formula and name too |
| ADD COLUMN | a column beside the last, its default in every row |
| RENAME COLUMN | the name in row 1; for an Excel table also in formulas that say `Table[column]` |
| DROP COLUMN | the column goes from the sheet, all of it, and those on its right move left, as *Delete Sheet Columns* does |
| ALTER COLUMN ... TYPE | the values, and the number format where it is the old type's |
| DROP TABLE | the sheet goes, with its charts, notes and pictures; a formula that names it says `#REF!` |

- A sheet's name has 31 characters at most, none of `[ ] : * ? / \`, no `'` at an end, and is not
  `History`: `CREATE TABLE` and `RENAME TO` fail for another.
- A new table takes the place of a blank sheet of its name. When the sheet has something, `CREATE
  TABLE` declares it, as it does a file that is there.
- A cell with a formula keeps it: an `UPDATE` that would change its value fails (`cannot update
  total: cell F2 of sheet orders has a formula`). flatql has Excel compute every formula when it
  opens the file; until it saves it, a query sees the values of before. LibreOffice shows those
  too, unless its option *Recalculation on File Load* for Excel files is *Always* (or
  *Recalculate Hard* is chosen).
- When rows or columns move, so does all that names their cells, on every sheet: formulas, names,
  merged cells, formats by condition, validations, links, filters, notes, page breaks, print
  areas, pictures, charts, what a pivot table reads. A formula of a cell that is gone says
  `#REF!`, as in Excel; an area keeps what is left of it.
- An Excel table grows above its total row, whose cells and all below move down; an area over all
  the table's rows (`SUM(C3:C6)`) has the new ones too. It never loses its last row: without rows
  it has a blank one. A new row has the values of the `INSERT` only: a column that Excel computes
  by one formula in every row is empty there, until the formula is filled down.
- A `DELETE` fails, and changes nothing, when a row has a value beside the sheet's Excel table, or
  is a part of an array formula's cells; so does `DROP COLUMN` for the column's cells above or
  below the table.
- What names a cell in a text (`INDIRECT("A5")`), in a macro or in another workbook's file is not
  changed.
- Types and constraints may be in the sheet itself, as SQL in the [notes of the cells that name the
  columns](schema-and-types.md#in-the-notes-of-an-excel-sheet): `decimal(8,2) CHECK (amount > 0)`.
- A cell has no place for a type: in a column of type ANY, 1.0 is read back as 1, and a DECIMAL
  of more than 15 digits as text. A declared type gives each its own again.
- A row whose values are all NULL is gone when the table is opened again, as in a CSV file of one
  column.
- A cell holds 32767 characters, a sheet 1048576 rows, and neither infinity nor NaN: writing more
  fails.

## Formats of extensions

A file whose extension a declared extension's format has (`CREATE EXTENSION textkit`
providing `txt`) is a table as the built-in ones are, in a directory or opened alone (the
directory's `.flatql/extensions.json`, or the file's own metadata directory, declares
it). The format says how it is written back: like the built-in ones (`cst`), whole at
each commit (`rewrite`), or not at all (`readonly`); `flatql.table_list.format_level`
shows which. Without the extension the file is not a table: `no such table: notes
(unavailable: ...)`.

## How a file is written back

| SQL | In the file |
|---|---|
| UPDATE a value | only that value's text changes; a value set to what it already is stays as written (`1.50` stays `1.50`) |
| UPDATE a key the row lacks | the key is added after the row's last key, on its line or on a line of its own, indented as the others |
| set a value to NULL | `null` (JSON, YAML), an empty field (CSV); the key stays |
| DELETE | the row goes, with the comments right above it and its comment on the same line; a comment set apart by a blank line stays |
| INSERT | rows are added at the end, one per line (YAML: a field per line), indented as the row before |

### Old versions of rows

A [system-versioned table](sql.md#system-versioned-tables) has its old versions in its file, among
the other records. A column of flatql's own says which they are: `_flatql_history`, `false` in a
current row, `true` in an old version.

```json
[
  {"id": 1, "balance": 80, "s": "2026-12-24T08:00:05+00:00",
   "e": "9999-12-31T23:59:59.999999+00:00", "_flatql_history": false},
  {"id": 1, "balance": 100, "s": "2026-12-24T08:00:00+00:00",
   "e": "2026-12-24T08:00:05+00:00", "_flatql_history": true}
]
```

- An `UPDATE` edits the row's record in place and appends the old version; a `DELETE` takes the
  record out and appends it as an old version.
- A record without the column (one written by hand) is what its end says: current when it is the
  year 9999's last moment. It needs its start and its end. One whose column says otherwise than
  its end is `CORRUPT`.
- Names of columns that start with `_flatql_` are reserved for such columns: `CREATE TABLE`, `ADD
  COLUMN` and `RENAME COLUMN` refuse them (`column name reserved for internal use`).

### VACUUM

`VACUUM` writes a file anew in the canonical form, as if every row had been inserted into
an empty file: JSON a record per line with the keys in the columns' order, YAML block
style, CSV quoted only where it must be; numbers and strings spelled as flatql spells
them (`1.50` becomes `1.5` in a REAL column, `"x\u0041"` becomes `"xA"`, a REAL column's `2` becomes
`2.0`); every column written, a missing key as its value (`null`, or the DEFAULT). The
file's line ending and byte order mark stay, as do a `$schema` and what is with it. Comments
stay too: those before and after the records where they were, and a record's own (above it,
after a value, on its line) on lines just above the record:

```jsonc
[
  // first
  {"a": 1.50,   // after a
   "b": "x"}
]
```

becomes

```jsonc
[
  // first
  // after a
  {"a": 1.5, "b": "x"}
]
```

A comment inside a nested value (an object in a field) goes with the value's old text.

Of a [workbook](#excel) it changes less, as a sheet has looks to keep: the blank rows between a
table's rows go, as if deleted (`VACUUM sales.orders`, or `VACUUM sales` for every sheet that is a
table), and each text is in the file once, as Excel saves it, and not in every cell that has it, as
flatql writes it. `VACUUM sales INTO 'copy.xlsx'` writes such a copy of the workbook, and `VACUUM
INTO 'copy.xlsx'` one of any database: a sheet for each of its tables, whatever their format.
An extension's format is written anew if it is `rewrite` (it is, at every commit), or if
it is `cst` and gives a `vacuum` hook ([Extensions](extensions.md#file-formats));
without one its files are left as they are, so that no comment is lost.

All files must be UTF-8; a file in another encoding (say GBK from Excel) or UTF-16 is
refused with the line and column, rather than read as garbage and written back.
