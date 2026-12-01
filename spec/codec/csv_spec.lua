-- The CSV codec: RFC 4180 texts written back as they were, values (NULL apart from ""),
-- errors with their place, and the edits of the CST against golden files.
local C = require("flatql.codec.csv")
local fmt = require("flatql.formats.csv")
local T = require("flatql.types")
local helpers = require("spec.helpers")
local S = require("spec.codec.support")

local SAMPLES = {
  "id,title\r\n1,hello\r\n2,world\r\n",
  "id,title\n1,hello\n2,world",
  "id,title\r\n1,a\n2,b\r\n", -- mixed line endings
  '\239\187\191name,note\r\n"Smith, J","said ""hi""\r\non two lines"\r\n',
  'a,b\r\n,\r\n"",x\r\n',
  "a\r\n\r\nx\r\n", -- one column: a blank line is a NULL
  "a,b\r\n1,2\r\n\r\n\r\n", -- blank lines at the end
  "h\r\n", -- a header only
  "a;b\r\n1;2,5\r\n",
  "a\tb\r\nx\ty z\r\n",
  "a,b\r\n1,x\ry\r\n", -- a lone CR is data
}

describe("csv codec", function()
  it("writes texts back byte for byte", function()
    for i, text in ipairs(SAMPLES) do
      local d = text:find(";") and ";" or (text:find("\t") and "\t" or ",")
      local doc = C.parse(text, { delimiter = d })
      assert.are.equal(text, C.serialize(doc), "sample " .. i)
    end
  end)

  it("reads an unquoted empty field as NULL, a quoted one as text", function()
    local t = C.decode('a,b,c\r\n,"",x\r\n"1,2","say ""hi""",\r\n')
    assert.are.same({ "a", "b", "c" }, t.columns)
    assert.are.equal(T.NULL, t.rows[1].a)
    assert.are.equal("", t.rows[1].b)
    assert.are.equal("x", t.rows[1].c)
    assert.are.equal("1,2", t.rows[2].a)
    assert.are.equal('say "hi"', t.rows[2].b)
    assert.are.equal(T.NULL, t.rows[2].c)
    assert.are.equal(1, #C.decode("a,b\r\n1,2\r\n\r\n").rows)
    assert.are.equal(2, #C.decode("a\r\n\r\nx").rows)
  end)

  it("says where the text is wrong", function()
    assert.are.equal(
      "CORRUPT 3:1 1 fields where the header has 2",
      S.err(C.parse, "a,b\r\n1,2\r\n3\r\n")
    )
    assert.are.equal(
      "CORRUPT 2:2 a quote inside an unquoted field (quote the whole field and double it)",
      S.err(C.parse, 'a\nx"y\n')
    )
    assert.are.equal("CORRUPT 2:1 a quoted field is not closed", S.err(C.parse, 'a\n"open\n'))
    assert.are.equal(
      "CORRUPT 2:4 after a closing quote comes the delimiter or the line's end",
      S.err(C.parse, 'a\n"x"y\n')
    )
    assert.are.equal(
      'CORRUPT 1:1 the column "a" appears twice in the header',
      S.err(C.parse, "a,a\n")
    )
    assert.are.equal("CORRUPT 1:1 column 2 of the header has no name", S.err(C.parse, "a,\n"))
    assert.are.equal(
      "CORRUPT 1:1 the CSV file is empty: its first line names the columns",
      S.err(C.parse, "")
    )
    assert.are.equal(
      "CORRUPT 2:3 not UTF-8 (maybe GBK or Latin-1): convert the file to UTF-8",
      S.err(C.parse, "name\r\nZh\214\208\206\196\r\n")
    )
  end)

  it("quotes only what must be", function()
    local function e(s)
      return (C.encode_value("string", s, ","))
    end
    assert.are.same(
      { "plain", '""', '"a,b"', '"say ""x"""', '"two\nlines"', '" padded"', "é" },
      { e("plain"), e(""), e("a,b"), e('say "x"'), e("two\nlines"), e(" padded"), e("é") }
    )
    assert.are.equal("", (C.encode_value("null")))
    assert.are.equal('"a;b"', (C.encode_value("string", "a;b", ";")))
  end)

  it("edits a table in place (golden)", function()
    helpers.golden(
      "codec/csv",
      table.concat({
        S.script(
          fmt,
          "CRLF, quoted fields",
          'id,title,note\r\n1,hello,"kept ""as"" is"\r\n2,,x\r\n3,"a\r\nb",y\r\n',
          {
            { "set", 1, "title", "string", "now, with a comma" },
            { "set", 2, "title", "string", "" },
            { "set", 3, "note", "null" },
            { "delete", 2 },
            { "append", { { "number", "4" }, { "string", "four" }, { "null" } } },
            { "delete", 3 },
          }
        ),
        S.script(fmt, "LF, no line ending at the end", "a,b\n1,2", {
          { "append", { { "number", "3" }, { "number", "4" } } },
          { "delete", 2 },
          { "delete", 1 },
        }),
        S.script(fmt, "a header only, without a line ending", "a,b", {
          { "append", { { "string", "x" }, { "null" } } },
        }),
        S.script(fmt, "JSON in a field", 'id,meta\r\n1,"{""a"": 1}"\r\n', {
          { "set", 1, "meta", "json", '{"a": [1, "x, y"]}' },
          { "append", { { "number", "2" }, { "json", "[1,2]" } } },
        }),
        S.script(fmt, "blank lines at the end", "a\r\n1\r\n\r\n", {
          { "append", { { "number", "2" } } },
          { "delete", 1 },
        }),
      }, "\n")
    )
  end)

  it("makes new files with a header and CRLF", function()
    local doc = C.new_document({ "id", "a,b" })
    assert.are.equal('id,"a,b"\r\n', C.serialize(doc))
  end)
end)
