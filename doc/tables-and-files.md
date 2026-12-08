# Tables and files

> The codecs below are in; opening directories and files as databases comes with the
> storage layer (see [ARCHITECTURE.md](../ARCHITECTURE.md#status)). This chapter says how
> flatql reads your files and how it will write them back.

A table is a file: `notes.json`, `notes.jsonc`, `notes.csv`, `notes.yaml` or `notes.yml`.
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
- A key appears once in an object; a missing key reads as NULL, and stays missing when
  the file is written back unless that row's value changes.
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
- Values are text until the table's declared types (or inference) say otherwise.
- `CREATE TABLE ... USING csv WITH (delimiter = ';')` picks another delimiter; a tab
  reads TSV. `delimiter` is the one option of csv (json and yaml have none): another
  name fails (`the csv format has no option quote`).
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
| block mappings (`- key: value`), one-line flow mappings (`- {k: v}`) | anchors `&`, aliases `*`, merges `<<` |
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

All files must be UTF-8; a file in another encoding (say GBK from Excel) or UTF-16 is
refused with the line and column, rather than read as garbage and written back.
