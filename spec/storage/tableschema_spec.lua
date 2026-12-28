-- A table's structure as JSON Schema and back (tableschema.lua), and files whose $schema gives an
-- undeclared table its columns.
local catalog = require("flatql.catalog")
local flatql = require("flatql")
local helpers = require("spec.helpers")
local jsonvalue = require("flatql.jsonvalue")
local tableschema = require("flatql.tableschema")

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function text_of(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

-- The rows of a query, a string each.
local function rows(db, sql)
  local out = {}
  for r in db:rows(sql) do
    local line = {}
    for i = 1, r.n or #r do
      line[i] = tostring(r[i])
    end
    out[#out + 1] = table.concat(line, "|")
  end
  return out
end

local function options(name)
  return {
    file = name,
    collation = function()
      return true
    end,
  }
end

-- A table's schema, as JSON, and what it gives back as CREATE TABLE, with the database's domains
-- and without them.
local function there_and_back(db, name)
  local cat = db.dbs.catalog
  local text = jsonvalue.encode(tableschema.of_def(cat:def("main", name)), true)
  local tree = assert(jsonvalue.parse(text))
  local bare = catalog.new()
  bare:set_types(cat.types)
  local function sql(c)
    return catalog.create_sql(assert(tableschema.to_def(tree, "main", name, c, options(name))))
  end
  return text, sql(cat), sql(bare)
end

local TYPES = {
  "integer int bigint smallint real float text clob any json jsonb boolean bool blob date time",
  "timetz timestamp timestamptz interval decimal decfloat xml posint price usd addr",
}
local LONG = {
  "double precision",
  "varchar(20)",
  "character varying(5)",
  "char(3)",
  "varbinary(10)",
  "timestamp with time zone",
  "timestamptz(3)",
  "interval year to month",
  "numeric(10)",
  "decimal(8,2)",
  "decfloat(16)",
  "xml(sequence)",
  "integer array",
  "decimal(8,2) array[3]",
  "text multiset",
  "row(a integer, b varchar(5))",
  "row(a date) array",
  "price array",
  "varchar(5) character set latin1",
}

describe("a table's schema", function()
  it("gives every declared type back", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec([[
      CREATE DOMAIN posint AS integer CHECK (value > 0);
      CREATE DOMAIN price AS decimal(8,2);
      CREATE TYPE usd AS decimal(9,2) FINAL;
      CREATE TYPE addr AS (street text, no integer)]]))
    local types = {}
    for _, line in ipairs(TYPES) do
      for t in line:gmatch("%S+") do
        types[#types + 1] = t
      end
    end
    for _, t in ipairs(LONG) do
      types[#types + 1] = t
    end
    local base = { posint = "integer", price = "decimal(8,2)", usd = "decimal(9,2)", addr = "json" }
    base["price array"] = "decimal(8,2) array"
    for i, t in ipairs(types) do
      local name = "t" .. i
      assert(db:exec(("CREATE TABLE %s (a %s, b %s NOT NULL)"):format(name, t, t)))
      local _, with, without = there_and_back(db, name)
      local want = ("create table %s (a %s, b %s not null)"):format(name, t, t)
      assert.are.equal(want, with:lower())
      local b = base[t] or t
      want = ("create table %s (a %s, b %s not null)"):format(name, b, b)
      assert.are.equal(want, without:lower())
    end
    db:close()
  end)

  it("has the keys, defaults, checks and comments", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec([[CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT COLLATE nocase DEFAULT 'it''s',
      b INTEGER DEFAULT (1+2), c DECIMAL(4,2) DEFAULT 1.50 NOT NULL, d INTEGER AS (b * 2) STORED,
      e DATE DEFAULT '2024-01-01', f BLOB DEFAULT x'00', g BOOLEAN DEFAULT false,
      h TEXT DEFAULT null, i, UNIQUE (a, b), CONSTRAINT k CHECK (b > 0))]]))
    local text, sql = there_and_back(db, "t")
    assert.are.equal(
      '{"type": "object", "properties": {"rows": {"type": "array", "items": {"type": "object", '
        .. '"properties": {"id": {"type": "integer"}, "a": {"type": ["string", "null"], '
        .. '"default": "it\'s", "x-collate": "nocase"}, "b": {"type": ["integer", "null"], '
        .. '"x-default": "(1+2)"}, "c": {"type": "number", "x-sql-type": "DECIMAL(4,2)", '
        .. '"default": 1.50}, "d": {"type": ["integer", "null"], "x-generated": "(b * 2) STORED"}, '
        .. '"e": {"type": ["string", "null"], "format": "date", "default": "2024-01-01"}, '
        .. '"f": {"type": ["string", "null"], "contentEncoding": "base64", "x-default": "x\'00\'"}, '
        .. '"g": {"type": ["boolean", "null"], "default": false}, '
        .. '"h": {"type": ["string", "null"], "default": null}, "i": {}}, "required": ["id"], '
        .. '"x-primary-key": ["id"], "x-unique": [["a", "b"]], "x-check": ["b > 0"]}}}}',
      text
    )
    assert.are.equal(
      "CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT DEFAULT 'it''s' COLLATE nocase, "
        .. "b INTEGER DEFAULT (1+2), c DECIMAL(4,2) NOT NULL DEFAULT 1.50, "
        .. "d INTEGER AS (b * 2) STORED, e DATE DEFAULT '2024-01-01', f BLOB DEFAULT x'00', "
        .. "g BOOLEAN DEFAULT false, h TEXT DEFAULT NULL, i, UNIQUE (a, b), CHECK (b > 0))",
      sql
    )
    local tree = tableschema.of_def(
      db.dbs.catalog:def("main", "t"),
      { table = "all", columns = { id = "one" } }
    )
    local def = assert(tableschema.to_def(tree, "main", "t", catalog.new(), options("t")))
    assert.are.same({ table = "all", columns = { id = "one" } }, def.comments)
    db:close()
  end)

  it("written by hand is read for what it says", function()
    local function columns(props, more)
      local text = '{"properties": {"rows": {"items": {"properties": {%s}%s}}}}'
      local tree = assert(jsonvalue.parse(text:format(props, more or "")))
      local cat = catalog.new()
      return catalog.create_sql(
        assert(tableschema.to_def(tree, "main", "t", cat, options("t.json")))
      )
    end
    assert.are.equal(
      "CREATE TABLE t (a REAL, b JSON, c ANY, d TIMESTAMPTZ, e JSON, f TEXT DEFAULT 'x', g)",
      columns([["a": {"type": ["integer", "number"]}, "b": {"type": "array"},
        "c": {"type": ["string", "integer"]}, "d": {"type": "string", "format": "date-time"},
        "e": {"type": ["object", "array", "null"]}, "f": {"type": ["string", "null"],
        "format": "email", "title": "F", "default": "x"}, "g": {"title": "any"}]])
    )
    -- Without "null" a column is NOT NULL when its key must be there, or has a default.
    assert.are.equal(
      "CREATE TABLE t (a INTEGER, b INTEGER NOT NULL, c INTEGER NOT NULL DEFAULT 1)",
      columns(
        [["a": {"type": "integer"}, "b": {"type": "integer"}, "c": {"type": "integer", "default": 1}]],
        ', "required": ["b"]'
      )
    )
    for _, c in ipairs({
      {
        [["a": {"x-sql-type": "integer, b text"}]],
        "column a: x-sql-type integer, b text is no type",
      },
      {
        [["a": {"x-default": "1, b text"}]],
        "column a: x-default 1, b text is no DEFAULT",
      },
      {
        [["a": {"x-generated": "nothing"}]],
        "column a: x-generated nothing is no generated column",
      },
      { [["a": {}]], "x-check a) CHECK (b is no expression", ', "x-check": ["a) CHECK (b"]' },
      { [["a": {}]], "no such column: b", ', "x-primary-key": ["b"]' },
      { [["a": {}, "A": {}]], "duplicate column name: A" },
    }) do
      local ok, err = pcall(columns, c[1], c[3])
      assert.is_false(ok)
      ---@cast err any
      assert.are.equal("CORRUPT", err.code)
      assert.are.equal(c[2], err.message)
      assert.are.equal("t.json", err.file)
    end
  end)
end)

local NOTES = [[
{
  "$schema": "./notes.json",
  "description": "What to remember",
  "properties": {
    "rows": {
      "items": {
        "properties": {
          "id": {"type": "integer"},
          "title": {"type": "string", "maxLength": 5, "description": "Shown in lists"},
          "price": {"type": ["number", "null"], "x-sql-type": "decimal(8,2)"},
          "odd": {"$ref": "#/x"}
        },
        "required": ["id", "title"],
        "x-primary-key": ["id"]
      }
    }
  },
  "rows": [
    {"id": 1, "title": "hello", "price": 1.50, "odd": 3, "extra": "e"}%s
  ]
}
]]

describe("a file that no metadata declares", function()
  it("has the columns its $schema gives", function()
    local dir = helpers.tmpdir()
    write(dir .. "/notes.json", NOTES:format(""))
    for _, path in ipairs({ dir, dir .. "/notes.json" }) do
      local db = assert(flatql.open(path))
      assert.are.same(
        { "id|INTEGER", "title|VARCHAR(5)", "price|decimal(8,2)", "odd|", "extra|" },
        rows(db, "SELECT name, type FROM pragma_table_info('notes')")
      )
      assert.are.same({ "1|hello|1.50|3|e" }, rows(db, "SELECT * FROM notes"))
      assert.are.same(
        { "What to remember|Shown in lists" },
        rows(db, "SELECT obj_description('notes'), col_description('notes', 2)")
      )
      assert.are.same(
        { "schema" },
        rows(db, "SELECT type_source FROM flatql.table_list WHERE name = 'notes'")
      )
      for sql, message in pairs({
        ["INSERT INTO notes VALUES (1, 'x', 1, 1, 'e')"] = "UNIQUE constraint failed: notes.id",
        ["INSERT INTO notes(title) VALUES (NULL)"] = "NOT NULL constraint failed: notes.title",
        ["INSERT INTO notes(title) VALUES ('too long')"] = "value too long for type character "
          .. "varying(5)",
      }) do
        local ok, err = db:exec(sql) ---@type any, any
        assert.is_nil(ok)
        assert.are.equal(message, err.message)
      end
      db:close()
    end
    -- A type the values gave widens; what the schema declares does not.
    local db = assert(flatql.open(dir .. "/notes.json"))
    assert(db:exec("INSERT INTO notes(title, price, odd) VALUES ('b', 2, 'text')"))
    assert.is_nil((db:exec("INSERT INTO notes(title, price) VALUES ('c', 'text')")))
    db:close()
    local row = ',\n    {"id": 2, "title": "b", "price": 2.00, "odd": "text", "extra": null}'
    assert.are.equal(NOTES:format(row), text_of(dir .. "/notes.json"))
  end)

  it("is imported, shown and saved by the command line with that schema", function()
    local dir = helpers.tmpdir()
    helpers.mkdir(dir .. "/db")
    local text = [[$schema: "#"
properties:
  rows:
    items:
      properties:
        id: {type: integer}
        double: {type: [integer, "null"], x-generated: (id * 2) STORED}
      required: [id]
      x-primary-key: [id]
rows:
  - id: 4
    double: 8
]]
    write(dir .. "/a.yaml", text)
    write(dir .. "/db/b.yaml", text)
    local out = {}
    local function put(_, ...)
      out[#out + 1] = table.concat({ ... })
      return true
    end
    require("flatql.cli").main({
      dir .. "/db",
      ".import " .. dir .. "/a.yaml c",
      ".save " .. dir .. "/copy",
      ".schema",
      "SELECT * FROM c",
      ".open " .. dir .. "/copy",
      "SELECT * FROM b",
      ".schema b",
    }, { stdout = { write = put }, stderr = { write = put } })
    local columns = " (id INTEGER PRIMARY KEY, double INTEGER AS (id * 2) STORED) USING "
    assert.are.equal(
      "-- by the $schema of b.yaml\nCREATE TABLE b"
        .. columns
        .. "yaml;\nCREATE TABLE c"
        .. columns
        .. "json;\n4|8\n4|8\nCREATE TABLE b"
        .. columns
        .. "yaml;\n",
      table.concat(out)
    )
  end)

  it("may have it in another file of the database", function()
    local dir = helpers.tmpdir()
    helpers.mkdir(dir .. "/sub")
    write(dir .. "/notes.json", NOTES:format(""))
    write(dir .. "/a.yaml", "$schema: ./notes.json#/x\nrows:\n  - id: 7\n    title: a\n")
    write(dir .. "/sub/b.json", '{"$schema": "../s%31.yaml", "rows": [{"d": "2024-01-01"}]}')
    local other = "---\nproperties:\n  rows:\n    items:\n      properties:\n        d: %s\n"
    write(dir .. "/s1.yaml", other:format("{type: string, format: date}"))
    write(dir .. "/web.json", '{"$schema": "https://example.com/s.json", "rows": [{"a": 1}]}')
    write(dir .. "/none.json", '{"$schema": "./gone.json", "rows": [{"a": 1}]}')
    write(dir .. "/out.json", '{"$schema": "../gone.json", "rows": [{"a": 1}]}')
    local db = assert(flatql.open(dir))
    assert.are.same({ "7|a|NULL|NULL" }, rows(db, "SELECT id, title, price, odd FROM a"))
    assert.are.same({ "date" }, rows(db, "SELECT typeof(d) FROM sub.b"))
    write(dir .. "/s1.yaml", other:format("{type: string}"))
    assert.are.same({ "text" }, rows(db, "SELECT typeof(d) FROM sub.b"))
    assert.are.same({ "integer" }, rows(db, "SELECT typeof(a) FROM web"))
    for name, message in pairs({
      none = "$schema ./gone.json: there is no such file",
      out = "$schema ../gone.json is outside the database's directory",
    }) do
      local ok, err = db:exec("SELECT * FROM " .. name) ---@type any, any
      assert.is_nil(ok)
      assert.are.equal("CORRUPT", err.code)
      assert.are.equal(message, err.message)
      -- Declared, the table does not ask.
      assert(db:exec(("CREATE TABLE %s (a INTEGER)"):format(name)))
      assert.are.same({ "1" }, rows(db, "SELECT a FROM " .. name))
    end
    db:close()
  end)
end)
