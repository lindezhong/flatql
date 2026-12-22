-- What spec/sql/jsonpath.test does not see: the parser's forms and its errors' words.
local P = require("flatql.jsonpath")
local jsonvalue = require("flatql.jsonvalue")

local function items(path, doc, vars)
  local found = P.run(P.parse(path), jsonvalue.parse(doc) --[[@as table]], function(name)
    return vars[name]
  end, true, true)
  ---@cast found table
  local out = {}
  for i = 1, found.n do
    out[i] = jsonvalue.encode(found[i])
  end
  return table.concat(out, " ")
end

describe("jsonpath", function()
  it("reads names, strings and escapes", function()
    assert.are.equal("1", items([[$."a b"]], '{"a b": 1}'))
    assert.are.equal("1", items([[$.\u0061b]], '{"ab": 1}'))
    assert.are.equal('"\240\159\152\128"', items([["\uD83D\uDE00"]], "1"))
    assert.are.equal('"\240\159\152\128"', items([["\u{1F600}"]], "1"))
    assert.are.equal('"A\\n"', items([["\x41\n"]], "1"))
    assert.are.equal("1", items("$ /* a comment */ .\n é", '{"é": 1}'))
    assert.are.equal("7", items([[$"x y"]], "1", { ["x y"] = { t = "n", v = "7" } }))
  end)

  it("reads keywords in any case, null, true and false in lower case", function()
    assert.are.equal("1", items("LAX $[LAST]", "[0, 1]"))
    assert.are.equal("null", items("null", "1"))
    assert.has_error(function()
      P.parse("NULL")
    end)
  end)

  it("takes a method's name without () as a key", function()
    assert.are.equal("5", items("$.size", '{"size": 5}'))
    assert.are.equal("1", items("$.size()", '{"size": 5}'))
  end)

  it("binds the operators", function()
    assert.are.equal("7", items("1 + 2 * 3", "1"))
    assert.are.equal("-3", items("-$[0] - 2", "[1]"))
    assert.are.equal("true", items("1 == 2 || 1 == 1 && !(1 == 2)", "1"))
  end)

  it("names the place of an error", function()
    for path, want in pairs({
      ["$.a b"] = 'syntax error at or near "b" of a JSON path',
      [""] = "syntax error at the end of a JSON path",
      ["$ +"] = "syntax error at the end of a JSON path",
      ["1a"] = 'trailing junk after numeric literal at or near "1a" of a JSON path',
      ['"a'] = "unterminated string at the end of a JSON path",
      ["$ ? (@.a)"] = 'syntax error at or near ")" of a JSON path',
      ["$.**"] = 'syntax error at or near "*" of a JSON path',
      ["$ ? (@ like_regex $a)"] = 'syntax error at or near "$a)" of a JSON path',
      ['$ ? (@ like_regex "a(")'] = "invalid regular expression: a ( without its )",
    }) do
      local ok, e = pcall(P.parse, path)
      assert.is_false(ok)
      assert.are.equal(want, e.message)
    end
  end)
end)
