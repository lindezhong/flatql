-- A table in an object (JSON) or a mapping (YAML): $schema and other keys around its rows. What
-- is around them comes back byte for byte, whatever happens to the rows.
local cst = require("flatql.codec.cst")
local flatql = require("flatql")
local helpers = require("spec.helpers")
local jsonvalue = require("flatql.jsonvalue")
local S = require("spec.codec.support")

local FORMATS = { json = require("flatql.formats.json"), yaml = require("flatql.formats.yaml") }

-- { format, text, rows, the keys but rows }
local TEXTS = {
  {
    "json",
    '{\n  "$schema": "./a.json", // itself\n  "rows": [\n    {"id": 1}, // one\n    {"id": 2}\n'
      .. '  ],\n  "after": [1, 2.50,]\n}\n',
    2,
    '{"$schema":"./a.json","after":[1,2.50]}',
  },
  { "json", '/* c */ {"rows":[{"id":1}],"$schema":"x"}', 1, '{"$schema":"x"}' },
  { "json", '\239\187\191{\r\n\t"$schema": "x",\r\n\t"rows": []\r\n}\r\n', 0, '{"$schema":"x"}' },
  { "json", '{"$schema": "x", "rows": [{"id": 1,},],}', 1, '{"$schema":"x"}' },
  {
    "yaml",
    "# top\n---\n$schema: ./a.yaml\nproperties:\n  rows:\n    items: {type: object}\n"
      .. 'rows: # here\n  # first\n  - id: 1 # c\n    a: x\n\n  - {id: 2}\n# after\n"z": |\n  text\n',
    2,
    '{"$schema":"./a.yaml","properties":{"rows":{"items":{"type":"object"}}},"z":"text\\n"}',
  },
  { "yaml", '$schema: "#x"\nrows:\n- id: 1\n- id: 2\nz: 1', 2, '{"$schema":"#x","z":1}' },
  { "yaml", "rows: []  # none\n$schema: x\n", 0, '{"$schema":"x"}' },
  { "yaml", "$schema: x\nrows:\n# c\nz: 1\n", 0, '{"$schema":"x","z":1}' },
  { "yaml", "$schema: x\nrows:", 0, '{"$schema":"x"}' },
  { "yaml", "$schema: x\r\nrows:\r\n  - id: 1\r\n", 1, '{"$schema":"x"}' },
}

describe("a table in an object", function()
  it("is read, and written back as it was", function()
    for _, c in ipairs(TEXTS) do
      local fmt, text = FORMATS[c[1]], c[2]
      local t = fmt.decode(text, {})
      assert.are.equal(c[3], #t.rows, text)
      assert.are.equal(c[4], jsonvalue.encode(t.schema), text)
      local doc = fmt.parse(text, {})
      assert.are.equal(c[3], #doc.records, text)
      assert.are.equal(c[4], jsonvalue.encode(doc.schema), text)
      assert.are.equal(text, fmt.serialize(doc))
    end
  end)

  it("keeps its other keys when its rows go, come and are laid out anew", function()
    for _, c in ipairs(TEXTS) do
      local fmt, text = FORMATS[c[1]], c[2]
      local function check(doc, n)
        local again = fmt.decode(fmt.serialize(doc), {})
        assert.are.equal(n, #again.rows, text)
        assert.are.equal(c[4], jsonvalue.encode(again.schema), text)
        return again
      end
      local doc = fmt.parse(text, {})
      local laid, finish = fmt.vacuum(doc)
      for _ = 1, c[3] do
        cst.append(fmt, laid, { "id" }, { S.lit(fmt, laid, "number", "5") })
      end
      finish(doc.records)
      check(laid, c[3])
      for i = #doc.records, 1, -1 do
        cst.delete(doc, i)
        check(doc, i - 1)
      end
      for i = 1, 2 do
        cst.append(fmt, doc, { "id" }, { S.lit(fmt, doc, "number", "7") })
        assert.are.equal("7", check(doc, i).rows[i].id)
      end
    end
  end)

  it("gets other members in the text around its rows", function()
    local function s(v)
      return { t = "s", v = v }
    end
    local tree = assert(jsonvalue.parse('{"rows": {"items": {"properties": {"a": {}}}}}'))
    local full = { { "$schema", s("./n") }, { "type", s("object") }, { "description", s("d") } }
    full[4] = { "properties", tree }
    local less = { full[1], full[2], { "description", false }, full[4] }
    local props = '"properties": {\n  "rows": {\n    "items": {\n      "properties": {\n'
      .. '        "a": {}\n      }\n    }\n  }\n}'
    local function deeper(text)
      return (text:gsub("\n", "\n  "))
    end
    for _, c in ipairs({
      -- { format, text (R: the rows), with full, with less }
      {
        "json",
        '{\n  "$schema": "x", // s\n  "rows": R\n}\n',
        '{\n  "$schema": "./n", // s\n  "type": "object",\n  "description": "d",\n  ' .. deeper(
          props
        ) .. ',\n  "rows": R\n}\n',
        '{\n  "$schema": "./n", // s\n  "type": "object",\n  '
          .. deeper(props)
          .. ',\n  "rows": R\n}\n',
      },
      {
        "json",
        '{"description": "o", "rows": R, "$schema": "x"}',
        '{"description": "d",\n' .. props .. ', "rows": R, "$schema": "./n",\n"type": "object"}',
        '{"rows": R, "$schema": "./n",\n"type": "object",\n' .. props .. "}",
      },
      {
        "json",
        '{"rows": R, "$schema": "x", /* s */ "type": "object", "description": "o"}',
        '{"rows": R, "$schema": "./n", /* s */ "type": "object", "description": "d",\n'
          .. props
          .. "}",
        '{"rows": R, "$schema": "./n", /* s */ "type": "object",\n' .. props .. "}",
      },
      {
        "yaml",
        "# t\n$schema: x\ndescription: |\n  o\n  p\n\n# r\nrows: R\nz: 1",
        "# t\n$schema: ./n\ntype: object\ndescription: d\nproperties:\n  rows:\n    items:\n"
          .. "      properties:\n        a: {}\n\n# r\nrows: R\nz: 1",
        "# t\n$schema: ./n\ntype: object\nproperties:\n  rows:\n    items:\n"
          .. "      properties:\n        a: {}\n\n# r\nrows: R\nz: 1",
      },
      {
        "yaml",
        "rows: R\n$schema: x",
        "rows: R\n$schema: ./n\ntype: object\ndescription: d\nproperties:\n  rows:\n    items:\n"
          .. "      properties:\n        a: {}\n",
        "rows: R\n$schema: ./n\ntype: object\nproperties:\n  rows:\n    items:\n"
          .. "      properties:\n        a: {}\n",
      },
    }) do
      local fmt = FORMATS[c[1]]
      local records = c[1] == "json" and '[\n {"id": 1} // one\n]' or "\n  - id: 1 # one"
      local function text(form)
        return (
          form:gsub(c[1] == "json" and "R" or " R", function()
            return records
          end)
        )
      end
      for i, members in ipairs({ full, less }) do
        local doc = fmt.parse(text(c[2]), {})
        doc.head, doc.tail = fmt.describe(doc.head, doc.tail, members)
        local got = fmt.serialize(doc)
        assert.are.equal(text(c[2 + i]), got)
        -- Once more changes nothing.
        doc = fmt.parse(got, {})
        assert.are.same({ doc.head, doc.tail }, { fmt.describe(doc.head, doc.tail, members) })
      end
    end
  end)

  it("is no table without $schema or rows, or with rows of something else", function()
    local json = "a table is an array of objects, or an object with $schema and rows"
    local yaml = "a YAML table is a sequence of mappings (- key: value), or a mapping with $schema "
      .. "and rows"
    for _, c in ipairs({
      { "json", '{"rows": []}', "1:1 " .. json },
      { "json", ' {"$schema": "x"}', "1:2 " .. json },
      { "json", '{"$schema": 1, "rows": []}', "1:1 " .. json },
      {
        "json",
        '{"$schema": "x", "rows": {}}',
        "1:26 a table's rows are an array of objects (a [ was expected)",
      },
      {
        "json",
        '{"$schema": "x", "rows": [1]}',
        "1:27 a table is an array of objects (this element is no object)",
      },
      { "json", '{"rows": [], "rows": []}', '1:14 a table\'s object has the key "rows" once' },
      { "json", '{"$schema": "x", "rows": []} 1', "1:30 text after the JSON value" },
      { "yaml", "a: 1\nrows:\n  - b: 1\n", "1:1 " .. yaml },
      { "yaml", "$schema: x\n", "1:1 " .. yaml },
      {
        "yaml",
        "$schema: x\nrows: 5\n",
        "2:7 a table's rows are a sequence of mappings (- key: value)",
      },
      {
        "yaml",
        "$schema: x\nrows: []\nrows: []\n",
        '3:1 a table\'s mapping has the key "rows" once',
      },
      {
        "yaml",
        "$schema: x\nrows:\n  - id: 1\n  z: 1\n",
        "4:3 a sequence item (- ...) expected at column 3",
      },
    }) do
      assert.are.equal("CORRUPT " .. c[3], S.err(FORMATS[c[1]].decode, c[2], {}))
    end
  end)

  it("is changed by SQL in its rows and what describes them only", function()
    local dir = helpers.tmpdir()
    local function text(name)
      local f = assert(io.open(dir .. "/" .. name, "rb"))
      local got = f:read("*a")
      f:close()
      return got
    end
    local function write(name, s)
      local f = assert(io.open(dir .. "/" .. name, "wb"))
      f:write(s)
      f:close()
    end
    local json = '{\n  "$schema": "x", // s\n  "rows": [\n    %s\n  ],\n  "z": 1\n}\n'
    local yaml = "$schema: x # s\nrows:\n%sz: 1\n"
    write("a.json", json:format('{"id": 1, "t": "x"}'))
    write("b.yaml", yaml:format("  - id: 1\n    t: x\n"))
    local db = assert(flatql.open(dir))
    for name, format in pairs({ a = "json", b = "yaml" }) do
      local create = "CREATE TABLE %s (id INTEGER PRIMARY KEY, t TEXT) USING %s"
      assert(db:exec(create:format(name, format)))
      assert(db:exec(("INSERT INTO %s VALUES (2, 'z')"):format(name)))
      assert(db:exec(("DELETE FROM %s WHERE id = 1"):format(name)))
      assert(db:exec(("ALTER TABLE %s RENAME COLUMN t TO u"):format(name)))
    end
    assert.are.equal(
      [[
{
  "$schema": "./a.json", // s
  "type": "object",
  "properties": {
    "rows": {
      "type": "array",
      "items": {
        "type": "object",
        "properties": {
          "id": {"type": "integer"},
          "u": {"type": ["string", "null"]}
        },
        "required": ["id"],
        "x-primary-key": ["id"]
      }
    }
  },
  "rows": [
    {"id": 2, "u": "z"}
  ],
  "z": 1
}
]],
      text("a.json")
    )
    assert.are.equal(
      [[
$schema: ./b.yaml
type: object
properties:
  rows:
    type: array
    items:
      type: object
      properties:
        id:
          type: integer
        u:
          type: [string, "null"]
      required: [id]
      x-primary-key: [id]
rows:
  - id: 2
    u: z
z: 1
]],
      text("b.yaml")
    )
    -- As a foreign table too.
    assert(db:exec("CREATE FOREIGN DATA WRAPPER f HANDLER file_fdw_handler"))
    assert(db:exec("CREATE SERVER s FOREIGN DATA WRAPPER f"))
    for file, format in pairs({ ["a.json"] = "json", ["b.yaml"] = "yaml" }) do
      local create = "CREATE FOREIGN TABLE f_%s (id INTEGER, u TEXT) SERVER s "
        .. "OPTIONS (filename '%s/%s', format '%s')"
      assert(db:exec(create:format(format, dir, file, format)))
      for row in db:rows("SELECT id, u FROM f_" .. format) do
        assert.are.same({ 2, "z" }, { row.id, row.u })
      end
    end
    db:close()
  end)
end)
