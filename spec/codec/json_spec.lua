-- The JSON(C) codec: JSONTestSuite (deps/test/, make deps-test), values, errors with their
-- place, and the edits of the CST against golden files.
local J = require("flatql.codec.json")
local fmt = require("flatql.formats.json")
local T = require("flatql.types")
local helpers = require("spec.helpers")
local S = require("spec.codec.support")

local SUITE = "deps/test/JSONTestSuite/test_parsing/"

-- n_ cases JSONC accepts on purpose (design 8.2), each with its reason.
local JSONC = {
  ["n_array_extra_comma.json"] = "trailing comma",
  ["n_array_number_and_comma.json"] = "trailing comma",
  ["n_object_trailing_comma.json"] = "trailing comma",
  ["n_object_trailing_comment.json"] = "comment",
  ["n_object_trailing_comment_slash_open.json"] = "comment",
  ["n_structure_object_with_comment.json"] = "comment",
}

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

describe("json codec", function()
  it("passes JSONTestSuite: y_ accepted and written back byte for byte, n_ refused", function()
    local p = assert(io.popen("ls " .. SUITE))
    local bad, count = {}, 0
    for name in p:lines() do
      count = count + 1
      local text = read(SUITE .. name)
      local ok, doc = pcall(J.parse, text, { file = name })
      local kind = name:sub(1, 1)
      if ok and J.serialize(doc) ~= text then
        bad[#bad + 1] = name .. ": not written back as it was"
      elseif kind == "y" and not ok then
        bad[#bad + 1] = name .. ": refused: " .. tostring(doc)
      elseif kind == "n" and ok and not JSONC[name] then
        bad[#bad + 1] = name .. ": accepted"
      elseif kind == "n" and not ok and JSONC[name] then
        bad[#bad + 1] = name .. ": refused, JSONC accepts it (" .. JSONC[name] .. ")"
      elseif ok == false and not require("flatql.error").is(doc, "CORRUPT") then
        bad[#bad + 1] = name .. ": not a CORRUPT error: " .. tostring(doc)
      end
    end
    p:close()
    assert.is_true(count > 300)
    assert.are.same({}, bad)
  end)

  it("decodes a table: columns in first-seen order, missing keys apart from null", function()
    local numbers = {}
    local t = J.decode(
      '[{"id": 1, "n": -2.5e3, "s": "a\\u00e9\\ud83d\\ude00\\n"},'
        .. ' {"s": null, "x": [1, {"y": 2}], "t": true, "f": false}]',
      {
        number = function(lit)
          numbers[#numbers + 1] = lit
          return "N" .. lit
        end,
      }
    )
    assert.are.same({ "id", "n", "s", "x", "t", "f" }, t.columns)
    assert.are.same({ "1", "-2.5e3" }, numbers)
    assert.are.equal("N1", t.rows[1].id)
    assert.are.equal("aé😀\n", t.rows[1].s)
    assert.are.equal(T.NULL, t.rows[2].s)
    assert.is_nil(t.rows[2].id)
    assert.are.equal('[1, {"y": 2}]', t.rows[2].x)
    assert.are.same({ true, false }, { t.rows[2].t, t.rows[2].f })
    assert.are.same({ columns = {}, rows = {} }, J.decode("// nothing\n[ ]\n"))
    assert.are.same({ "a" }, J.decode('\239\187\191[{"a": 1,},]').columns)
  end)

  it("takes a record's comma after a line break or a comment, as JSON does", function()
    local text = '[{"a": 1}\n,{"a": 2}\n  /* c */ , {"a": 3}\n]\n'
    local doc = J.parse(text)
    assert.are.equal(3, #doc.records)
    assert.are.equal(text, J.serialize(doc))
    assert.are.same({ "a" }, J.decode(text).columns)
    assert.are.equal("CORRUPT 2:1 ',' or ']' expected", S.err(J.parse, '[{"a": 1}\n{"a": 2}]'))
  end)

  it("parses JSON that is no table, and does not decode it", function()
    local doc = J.parse('{"a": 1}')
    assert.is_nil(doc.records)
    assert.are.equal('{"a": 1}', J.serialize(doc))
    assert.are.equal(
      "CORRUPT 1:2 a table is an array of objects (this element is no object)",
      S.err(J.decode, "[1]")
    )
  end)

  it("says where the text is wrong", function()
    assert.are.equal(
      'CORRUPT 2:19 the key "a" appears twice in a record',
      S.err(J.parse, '[{"a": 1},\n {"b": 1, "a": 2, "a": 3}]')
    )
    assert.are.equal("CORRUPT 1:7 ':' expected", S.err(J.parse, '[{"a" 1}]'))
    assert.are.equal("CORRUPT 3:1 ']' expected, the text ended", S.err(J.parse, '[\n{"a": 1},\n'))
    assert.are.equal("CORRUPT 1:2 unterminated comment", S.err(J.parse, "[/* open"))
    assert.are.equal(
      "CORRUPT 1:9 not UTF-8 (maybe GBK or Latin-1): convert the file to UTF-8",
      S.err(J.parse, '[{"a": "\196\227"}]')
    )
    assert.are.equal(
      "CORRUPT 1:1 the file is UTF-16 (a byte order mark): convert it to UTF-8",
      S.err(J.parse, "\255\254[\0]\0")
    )
    assert.are.equal(
      "CORRUPT 1:10 a lone surrogate in a \\u escape",
      S.err(J.parse, '[{"a": "x\\ud800"}]')
    )
    assert.are.equal("CORRUPT 1:513 nested more than 512 deep", S.err(J.parse, ("["):rep(600)))
  end)

  it("edits a table in place (golden)", function()
    helpers.golden(
      "codec/json",
      table.concat({
        S.script(
          fmt,
          "layouts kept, comments with their records",
          [[
// notes
[
  {"id": 1, "title": "hello", "price": 1.50},  // first
  // about two
  {
    "id": 2,
    "title": null,
    "price": 2e1
  },

  // independent of three

  {"id": 3, "title": "x", "price": 3}
]
]],
          {
            { "set", 1, "title", "string", 'a "quoted", unicode é\n' },
            { "add", 1, "done", "true" },
            { "add", 2, "done", "false" },
            { "set", 2, "title", "null" },
            { "delete", 2 },
            { "append", { { "number", "4" }, { "string", "four" }, { "number", "4.0" } } },
            { "delete", 3 },
          }
        ),
        S.script(fmt, "compact, one line", '[{"a":1,"b":"x"},{"a":2,"b":"y"}]', {
          { "add", 1, "c", "null" },
          { "delete", 2 },
          { "append", { { "number", "3" }, { "string", "z" } } },
        }),
        S.script(fmt, "trailing commas and CRLF", '[\r\n  {"a": 1,},\r\n  {"a": 2},\r\n]\r\n', {
          { "add", 1, "b", "number", "5" },
          { "append", { { "number", "3" } } },
          { "delete", 1 },
        }),
        S.script(fmt, "empty", "[]", {
          { "append", { { "number", "1" } }, { "a" } },
          { "append", { { "number", "2" } }, { "a" } },
          { "delete", 1 },
          { "delete", 1 },
        }),
        S.script(fmt, "nested values", '[\n  {"id": 1, "meta": {"a": [1,2]}}\n]\n', {
          { "set", 1, "meta", "tree", '{"a": [1, 2, 3], "b": {"c": null}}' },
          { "add", 1, "tags", "tree", '["x"]' },
          { "append", { { "number", "2" }, { "tree", "{}" }, { "tree", '[{"k": 1}]' } } },
        }),
        S.script(fmt, "a record with no fields", "[\n  {}\n]\n", {
          { "add", 1, "a", "number", "1" },
        }),
      }, "\n")
    )
  end)
end)
