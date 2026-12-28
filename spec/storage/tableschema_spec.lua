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

-- Statements that change what a table is, each run on its own.
local SETUP = {
  "CREATE DOMAIN d AS integer DEFAULT 1",
  "CREATE TYPE usd AS decimal(9, 2)",
  "CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b INTEGER, c d, e usd) USING %s%s",
  "INSERT INTO t (id, a, b, e) VALUES (1, 'x', 2, CAST(3 AS usd)), (2, 'y', 3, NULL)",
}
local CHANGES = {
  "ALTER TABLE t ADD COLUMN f VARCHAR(5) DEFAULT 'n'",
  "ALTER TABLE t ADD COLUMN g INTEGER GENERATED ALWAYS AS IDENTITY",
  "ALTER TABLE t RENAME COLUMN a TO name",
  "ALTER TABLE t ALTER COLUMN b SET DEFAULT 4",
  "ALTER TABLE t ALTER COLUMN b SET NOT NULL",
  "ALTER TABLE t ALTER COLUMN b DROP DEFAULT",
  "ALTER TABLE t ALTER COLUMN b DROP NOT NULL",
  "ALTER TABLE t ALTER COLUMN b TYPE REAL",
  "ALTER TABLE t ADD CONSTRAINT k CHECK (b > 0)",
  "ALTER TABLE t DROP CONSTRAINT k",
  "ALTER TABLE t ADD CONSTRAINT u UNIQUE (name, b)",
  "ALTER TABLE t DROP CONSTRAINT u",
  "COMMENT ON TABLE t IS 'a table'",
  "COMMENT ON COLUMN t.name IS 'a: \"name\"'",
  "ALTER DOMAIN d SET NOT NULL",
  "ALTER DOMAIN d SET DEFAULT 5",
  "ALTER DOMAIN d RENAME TO d2",
  "COMMENT ON COLUMN t.name IS NULL",
  "COMMENT ON TABLE t IS NULL",
  "DROP TYPE usd CASCADE",
  "ALTER TABLE t DROP COLUMN f",
  "UPDATE flatql.columns SET name = 'n2' WHERE tbl_name = 't' AND name = 'name'",
  "ALTER TABLE t DROP CONSTRAINT t_pkey",
}

-- What a table's file must say, and what it says: as JSON.
local function said_and_meant(db, dir, name, format)
  local cat, comments = db.dbs.catalog, { columns = {} }
  for row in db:rows("SELECT objtype, objname, description FROM flatql.comments") do
    if row[1] == "table" then
      comments.table = row[3]
    elseif row[1] == "column" then
      comments.columns[row[2]] = row[3]
    end
  end
  local text = text_of(("%s/%s.%s"):format(dir, name, format))
  local tree = require("flatql.formats." .. format).decode(text, {}).schema
  local want = tableschema.of_def(cat:def("main", name), comments)
  assert.are.equal(("./%s.%s"):format(name, format), tree.map["$schema"].v)
  local function part(t, k)
    return t.map[k] and jsonvalue.encode(t.map[k]) or "none"
  end
  return part(tree, "description") .. part(tree, "properties"),
    part(want, "description") .. part(want, "properties")
end

describe("a declared table's file", function()
  for _, format in ipairs({ "json", "yaml" }) do
    it("says what the table is after every change: " .. format, function()
      local dir = helpers.tmpdir()
      local db = assert(flatql.open(dir))
      for _, sql in ipairs(SETUP) do
        assert(db:exec(sql:format(format, "")))
      end
      local path = dir .. "/t." .. format
      for _, sql in ipairs(CHANGES) do
        local before = text_of(path)
        assert(db:exec("BEGIN; " .. sql .. "; ROLLBACK"))
        assert.are.equal(before, text_of(path))
        assert(db:exec(sql))
        local said, meant = said_and_meant(db, dir, "t", format)
        assert.are.equal(meant, said, sql)
        assert.are.same({ "ok" }, rows(db, "PRAGMA integrity_check"))
      end
      assert(db:exec("ALTER TABLE t RENAME TO w; CREATE INDEX i ON w (b)"))
      local said, meant = said_and_meant(db, dir, "w", format)
      assert.are.equal(meant, said)
      local want = rows(db, "SELECT * FROM w")
      db:close()
      -- Another handle, that reads values only, changes the text around them alone.
      db = assert(flatql.open(dir))
      path = dir .. "/w." .. format
      local mark = format == "json" and '\n  "rows":' or "\nrows:"
      local records = text_of(path):match(mark .. ".*$")
      assert(db:exec("COMMENT ON TABLE w IS 'again'"))
      assert.are.equal(records, text_of(path):match(mark .. ".*$"))
      assert(db:exec("INSERT INTO w (id, b) VALUES (9, 9)"))
      said, meant = said_and_meant(db, dir, "w", format)
      assert.are.equal(meant, said)
      db:close()
      -- The file alone: the same rows, columns and comment.
      helpers.mkdir(dir .. "/alone")
      write(dir .. "/alone/w." .. format, text_of(path))
      db = assert(flatql.open(dir .. "/alone/w." .. format))
      assert.are.same(want, rows(db, "SELECT * FROM w WHERE id < 9"))
      assert.are.same({ "again" }, rows(db, "SELECT obj_description('w')"))
      db:close()
    end)

    it("that is only records stays so: " .. format, function()
      local dir = helpers.tmpdir()
      local db = assert(flatql.open(dir))
      for _, sql in ipairs(SETUP) do
        assert(db:exec(sql:format(format, " WITH (schema = 'none')")))
      end
      for _, sql in ipairs(CHANGES) do
        assert(db:exec(sql))
        local text = text_of(dir .. "/t." .. format)
        assert.is_nil(text:find("$schema", 1, true))
        assert.are.equal(format == "json" and "[" or "-", text:sub(1, 1))
      end
      assert(db:exec("ALTER TABLE t RENAME TO w; DELETE FROM w; VACUUM"))
      assert.is_nil(text_of(dir .. "/w." .. format):find("schema", 1, true))
      db:close()
    end)
  end

  it("keeps what the table does not decide, and is named by its $schema again", function()
    local dir = helpers.tmpdir()
    write(
      dir .. "/t.json",
      [[
{
  "$schema": "./other.json",
  "title": "T", // mine
  "properties": {
    "$schema": {"type": "string"},
    "rows": {
      "minItems": 1,
      "items": {
        "additionalProperties": false,
        "properties": {
          "id": {"type": "integer", "minimum": 1},
          "a": {"title": "A", "type": "string", "format": "email"},
          "b": {"type": "object", "properties": {"x": {"type": "integer"}}}
        },
        "required": ["id"]
      }
    }
  },
  "rows": [
    {"id": 1, "a": "x", "b": {"x": 1}}
  ]
}
]]
    )
    local before = text_of(dir .. "/t.json")
    write(dir .. "/other.json", "{}")
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TABLE t (id INTEGER NOT NULL, a TEXT, b JSON)"))
    -- It said that already: only its name changes.
    assert.are.equal((before:gsub("other", "t")), text_of(dir .. "/t.json"))
    assert(db:exec("ALTER TABLE t RENAME COLUMN a TO mail; ALTER TABLE t ADD COLUMN c DATE"))
    assert(db:exec("ALTER TABLE t ALTER COLUMN mail SET NOT NULL"))
    assert.are.equal(
      [[
{
  "$schema": "./t.json",
  "type": "object",
  "title": "T", // mine
  "properties": {
    "$schema": {"type": "string"},
    "rows": {
      "minItems": 1,
      "items": {
        "additionalProperties": false,
        "properties": {
          "id": {"type": "integer", "minimum": 1},
          "mail": {"title": "A", "type": "string", "format": "email"},
          "b": {"type": "object", "properties": {"x": {"type": "integer"}}},
          "c": {"type": ["string", "null"], "format": "date"}
        },
        "required": ["id", "mail"],
        "type": "object"
      },
      "type": "array"
    }
  },
  "rows": [
    {"id": 1, "mail": "x", "b": {"x": 1}}
  ]
}
]],
      text_of(dir .. "/t.json")
    )
    assert.are.equal("{}", text_of(dir .. "/other.json"))
    db:close()
  end)

  it("edited by hand has no say, and PRAGMA integrity_check tells", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(
      db:exec("CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT); INSERT INTO t VALUES (1, 'x')")
    )
    db:close()
    local text = text_of(dir .. "/t.json")
    for change, why in pairs({
      ['%["string", "null"%]|"integer"'] = "column a",
      [',%s*"x%-primary%-key": %["id"%]|'] = "x-primary-key",
      ['"integer"}|"integer", "x-sql-type": "nothing("}'] = "column id: x-sql-type nothing( is no type",
      ['"type": "object",\n  "prop|"type": "object",\n  "description": "d",\n  "prop'] = "description",
    }) do
      local from, to = change:match("^(.*)|(.*)$")
      local edited, n = text:gsub(from, (to:gsub("%%", "%%%%")), 1)
      assert.are.equal(1, n, change)
      write(dir .. "/t.json", edited)
      db = assert(flatql.open(dir))
      assert.are.same({ "1|x" }, rows(db, "SELECT * FROM t"))
      assert.are.same(
        { ("the $schema of %s/t.json is not table t: %s"):format(dir, why) },
        rows(db, "PRAGMA integrity_check")
      )
      assert.are.equal(edited, text_of(dir .. "/t.json"))
      assert(db:exec("COMMENT ON COLUMN t.a IS 'c'; COMMENT ON COLUMN t.a IS NULL"))
      assert.are.same({ "ok" }, rows(db, "PRAGMA integrity_check"))
      db:close()
    end
  end)

  it("takes its option, and a name that is no URI", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    local ok, err = db:exec("CREATE TABLE t (a) WITH (schema = 'other')") ---@type any, any
    assert.is_nil(ok)
    assert.are.equal("the json format's option schema is self or none, not other", err.message)
    assert(db:exec([[CREATE TABLE "a b#笔" (a INTEGER); INSERT INTO "a b#笔" VALUES (1)]]))
    local text = text_of(dir .. "/a b#笔.json")
    assert.are.equal('"./a%20b%23%E7%AC%94.json"', text:match('"$schema": (%b"")'))
    db:close()
    db = assert(flatql.open(dir .. "/a b#笔.json"))
    assert.are.same({ "integer" }, rows(db, [[SELECT typeof(a) FROM "a b#笔"]]))
    db:close()
  end)

  it("is in a copy too: VACUUM INTO", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TABLE t (a INTEGER PRIMARY KEY); INSERT INTO t VALUES (1)"))
    assert(db:exec("COMMENT ON TABLE t IS 'c'; VACUUM INTO '" .. dir .. "/one'"))
    db:close()
    db = assert(flatql.open(dir .. "/one/t.json"))
    assert.are.same({ "c" }, rows(db, "SELECT obj_description('t')"))
    assert(db:exec("CREATE TABLE t (a INTEGER PRIMARY KEY); VACUUM INTO '" .. dir .. "/u.json'"))
    assert.is_truthy(text_of(dir .. "/u.json"):find('"$schema": "./u.json"', 1, true))
    db:close()
  end)
end)
