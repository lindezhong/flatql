-- The YAML subset: texts written back byte for byte, the core schema, block scalars,
-- what is refused and how, quoting that reads back, and the edits against golden files.
local Y = require("flatql.codec.yaml")
local fmt = require("flatql.formats.yaml")
local T = require("flatql.types")
local helpers = require("spec.helpers")
local S = require("spec.codec.support")

local SAMPLES = {
  "- id: 1\n  title: hello\n",
  "# notes\n---\n- id: 1   # one\n  title: 'it''s'\n\n# two\n- id: 2\n  title: \"a\\tb\"\n",
  "- id: 1\n  body: |\n    line 1\n\n    line 3\n  tail: x\n",
  "- {id: 1, tags: [a, b], meta: {k: v}}\n- {}\n",
  "-\n  id: 1\n  # inside\n  title: x\n",
  "  - a: 1\n    b: 2\n  - a: 3\n    b: 4",
  "[]\n",
  "# only a comment\n",
  "",
  "- a: 1\r\n  b: ~\r\n",
  "\239\187\191- a: é\n",
  "- note: |+\n    kept\n\n- note: |-\n    stripped\n",
}

describe("yaml codec", function()
  it("writes texts back byte for byte", function()
    for i, text in ipairs(SAMPLES) do
      assert.are.equal(text, Y.serialize(Y.parse(text)), "sample " .. i)
    end
  end)

  it("reads the core schema: only true / false are booleans", function()
    local nums = {}
    local t = Y.decode(
      "- a: ~\n  b: null\n  c:\n  d: true\n  e: yes\n  f: 0x1F\n  g: -12\n  h: 1.5e3\n"
        .. "  i: .inf\n  j: 'single'\n  k: \"esc\\u00e9\\n\"\n  l: 2026-12-01\n  m: [1, 2]\n",
      {
        number = function(lit, kind)
          nums[#nums + 1] = kind .. ":" .. lit
          return lit
        end,
      }
    )
    local r = t.rows[1]
    assert.are.same({ T.NULL, T.NULL, T.NULL, true, "yes" }, { r.a, r.b, r.c, r.d, r.e })
    assert.are.same({ "int:31", "int:-12", "float:1.5e3", "float:inf" }, nums)
    assert.are.same({ "single", "escé\n", "2026-12-01", "[1, 2]" }, { r.j, r.k, r.l, r.m })
  end)

  it("reads block scalars with their chomping", function()
    local t = Y.decode(
      "- clip: |\n    a\n    b\n\n  strip: |-\n    a\n\n  keep: |+\n    a\n\n  ind: |2\n     x\n"
    )
    local r = t.rows[1]
    assert.are.same({ "a\nb\n", "a", "a\n\n", " x\n" }, { r.clip, r.strip, r.keep, r.ind })
  end)

  it("refuses what it does not support, saying what", function()
    local cases = {
      { "- a: &x 1\n", "CORRUPT 1:6 anchors (&) are not supported" },
      { "- a: *x\n", "CORRUPT 1:6 aliases (*) are not supported" },
      { "- a: !!str 1\n", "CORRUPT 1:6 tags (!) are not supported" },
      { "- a: >\n    x\n", "CORRUPT 1:6 folded block scalars (>) are not supported yet; use |" },
      { "- a: 1\n---\n- a: 2\n", "CORRUPT 2:1 several documents in one file are not supported" },
      {
        "- a: x\n    y\n",
        "CORRUPT 2:5 bad indentation (or a value over several lines: not supported)",
      },
      {
        "- a: 1\n  b:\n    c: 1\n   d: 2\n",
        "CORRUPT 4:4 bad indentation (or a value over several lines: not supported)",
      },
      { "- a: [.inf]\n", "CORRUPT 1:7 inf is not a JSON number" },
      {
        "a: 1\n",
        "CORRUPT 1:1 a YAML table is a sequence of mappings (- key: value), or a mapping with $schema and rows",
      },
      { "- 1\n", "CORRUPT 1:3 a 'key: value' line expected" },
      { '- a: "open\n', "CORRUPT 1:6 a quoted value over several lines is not supported" },
      { "- a: 1\n  a: 2\n", 'CORRUPT 2:1 the key "a" appears twice in a record' },
      { "- a: 1\n\t b: 2\n", "CORRUPT 2:1 a tab in indentation (YAML indents with spaces)" },
      { "- a: b: c\n", "CORRUPT 1:6 a ': ' in a plain value (quote the value)" },
    }
    local bad = {}
    for _, c in ipairs(cases) do
      local got = S.err(Y.parse, c[1])
      if got ~= c[2] then
        bad[#bad + 1] = ("%q: %s"):format(c[1], got)
      end
    end
    assert.are.same({}, bad)
  end)

  it("quotes a new string when it could read back as something else", function()
    local values = {
      "plain",
      "two words",
      "",
      "yes",
      "No",
      "true",
      "null",
      "~",
      "12",
      "1.5",
      "0x1F",
      ".inf",
      "2026-12-01",
      "- dash",
      "a: b",
      "# hash",
      "x #y",
      " lead",
      "tab\there",
      "line\nbreak",
      "quote ' and \"",
      "é ü",
      "[x]",
      "{y}",
      "@at",
    }
    local bad = {}
    for _, v in ipairs(values) do
      local text = Y.encode_value("string", v)
      local back = Y.decode("- k: " .. text .. "\n").rows[1].k
      if back ~= v then
        bad[#bad + 1] = ("%q written %s read %q"):format(v, text, tostring(back))
      end
    end
    assert.are.same({}, bad)
    assert.are.equal("plain", (Y.encode_value("string", "plain")))
    assert.are.equal('"yes"', (Y.encode_value("string", "yes")))
    assert.are.equal("'it''s'", (Y.encode_value("string", "it's", { kind = "single" })))
  end)

  it("edits a table in place (golden)", function()
    helpers.golden(
      "codec/yaml",
      table.concat({
        S.script(
          fmt,
          "block records, comments with their records",
          [[
# notes
- id: 1
  title: hello   # greeting
  done: false
# about two
- id: 2
  title: |
    line one
    line two
  done: true

# independent of three

- id: 3
  title: 'quoted'
  done: false
]],
          {
            { "set", 1, "title", "string", "hello again" },
            { "set", 3, "title", "string", "it's" },
            { "set", 2, "title", "string", "line one\nline 2 changed\n" },
            { "set", 2, "title", "string", "yes" },
            { "add", 1, "extra", "number", "42" },
            { "delete", 2 },
            { "append", { { "number", "4" }, { "string", "four: 4" }, { "true" } } },
            { "delete", 3 },
          }
        ),
        S.script(
          fmt,
          "flow records, no line ending at the end",
          "- {a: 1, b: x}\n- {a: 2, b: y}",
          {
            { "add", 1, "c", "null" },
            { "set", 2, "b", "string", "z w" },
            { "append", { { "number", "3" }, { "string", "v" } } },
          }
        ),
        S.script(fmt, "empty, as []", "# none yet\n[]\n", {
          { "append", { { "number", "1" }, { "string", "one" } }, { "a", "b" } },
          { "append", { { "number", "2" }, { "null" } }, { "a", "b" } },
        }),
        S.script(
          fmt,
          "nested values",
          [[
- id: 1
  meta:   # about it
    author: ann
    tags:
      - a
      - b
  flow: {x: 1}
  plain: 3
]],
          {
            { "set", 1, "meta", "tree", '{"author": "bob", "tags": ["a"], "more": {"k": [1, 2]}}' },
            { "set", 1, "flow", "tree", '{"x": 2, "y": [true]}' },
            { "set", 1, "plain", "tree", "[1, 2]" },
            { "add", 1, "extra", "tree", '{"deep": {"x": null}}' },
            {
              "append",
              {
                { "number", "2" },
                { "tree", '{"a": [1, {"b": 2}]}' },
                { "tree", "[]" },
                { "null" },
              },
              { "id", "meta", "flow", "plain" },
            },
          }
        ),
        S.script(fmt, "indented items", "  - a: 1\n    b: 2\n", {
          { "append", { { "number", "3" }, { "number", "4" } } },
          { "add", 1, "c", "number", "5" },
        }),
      }, "\n")
    )
  end)

  it("puts a value on its key's line where a block or nothing was", function()
    local flatql = require("flatql")
    local dir = helpers.tmpdir()
    local function change(text, value)
      local db = assert(flatql.open(dir))
      assert(db:exec("DROP TABLE IF EXISTS t"))
      assert(db:exec("CREATE TABLE t (id int, j json, k int) USING yaml"))
      db:close()
      local f = assert(io.open(dir .. "/t.yaml", "wb"))
      f:write(text)
      f:close()
      db = assert(flatql.open(dir))
      assert(db:exec("UPDATE t SET j = " .. value))
      db:close()
      f = assert(io.open(dir .. "/t.yaml", "rb"))
      local now = f:read("*a")
      f:close()
      db = assert(flatql.open(dir)) -- it is read again
      local row = assert(db:rows("SELECT CAST(j AS text), k FROM t")())
      assert.equal(7, row[2])
      assert.equal(value, row[1] == flatql.NULL and "NULL" or "'" .. row[1] .. "'")
      db:close()
      return now
    end
    local block = "- id: 1\n  j:\n    - 1\n    - 2\n  k: 7\n"
    assert.equal("- id: 1\n  j: []\n  k: 7\n", change(block, "'[]'"))
    assert.equal("- id: 1\n  j: {}\n  k: 7\n", change(block, "'{}'"))
    assert.equal("- id: 1\n  j: null\n  k: 7\n", change(block, "NULL"))
    assert.equal("- id: 1\n  j:\n    - 3\n  k: 7\n", change(block, "'[3]'"))
    local noted = "- id: 1\n  j:  # note\n    - 1\n  k: 7\n"
    assert.equal("- id: 1\n  j: 5 # note\n  k: 7\n", change(noted, "'5'"))
    assert.equal("- id: 1\n  j: [1]\n  k: 7\n", change("- id: 1\n  j:\n  k: 7\n", "'[1]'"))
    assert.equal(
      "- id: 1\n  j: 5 # note\n  k: 7\n",
      change("- id: 1\n  j: # note\n  k: 7\n", "'5'")
    )
    helpers.rmdir(dir)
  end)

  it("reads and keeps collections in a record of one line in braces", function()
    local flatql = require("flatql")
    local dir = helpers.tmpdir()
    local path = dir .. "/t.yaml"
    local function run(text, ...)
      local f = assert(io.open(path, "wb"))
      f:write(text)
      f:close()
      local db = assert(flatql.open(dir))
      local out = {}
      for _, sql in ipairs({ ... }) do
        local ok, err = pcall(function()
          for row in db:rows(sql) do
            out[#out + 1] = tostring(row[1]) .. " " .. tostring(row[2])
          end
        end)
        out[#out + 1] = not ok and tostring(err):gsub("^.*/", "") or nil
      end
      db:close()
      f = assert(io.open(path, "rb"))
      local now = f:read("*a")
      f:close()
      return table.concat(out, "\n"), now
    end
    local text = "- {a: 1, b: [1, x], c: {k: [y, {m: 'q, r'}]}}  # note\n- {a: 2, b: []}\n"
    local got, now = run(
      text,
      "SELECT b, c FROM t",
      "UPDATE t SET a = 5 WHERE a = 1",
      "UPDATE t SET b = '[7]' WHERE a = 2",
      "SELECT a, b FROM t"
    )
    assert.equal('[1, "x"] {"k": ["y", {"m": "q, r"}]}\n[] NULL\n5 [1, "x"]\n2 [7]', got)
    assert.equal((text:gsub("a: 1", "a: 5"):gsub("%[%]", "[7]")), now)
    -- An error says where, as in a record of more lines.
    got = run("- {a: 1, b: [1, .nan]}\n", "SELECT a, b FROM t")
    assert.equal("t.yaml:1:17: nan is not a JSON number (CORRUPT)", got)
    helpers.rmdir(dir)
  end)
end)
