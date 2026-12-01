-- JSON values' structure (design 13.11): the same texts as the codec accepts
-- (JSONTestSuite), jsonb's order and equality, exact numbers, Lua tables both ways.
local V = require("flatql.jsonvalue")
local J = require("flatql.codec.json")

local SUITE = "deps/test/JSONTestSuite/test_parsing/"

local function tree(s)
  return assert(V.parse(s))
end

describe("jsonvalue", function()
  it("accepts exactly what the JSON codec accepts (JSONTestSuite)", function()
    local p = assert(io.popen("ls " .. SUITE))
    local bad = {}
    for name in p:lines() do
      local f = assert(io.open(SUITE .. name, "rb"))
      local text = f:read("*a")
      f:close()
      local mine = V.parse(text) ~= nil
      local codec = pcall(J.parse, text)
      if mine ~= codec then
        bad[#bad + 1] = ("%s: jsonvalue %s, codec %s"):format(name, tostring(mine), tostring(codec))
      end
    end
    p:close()
    assert.are.same({}, bad)
  end)

  it("orders as jsonb: null < string < number < boolean < array < object", function()
    local order = {
      "null",
      '"z"',
      "-1",
      "0",
      "1e100",
      "false",
      "true",
      "[]",
      "[9]",
      "[1,2]",
      "{}",
      '{"b":1}',
      '{"a":1,"b":2}',
    }
    for i = 1, #order - 1 do
      assert.are.equal(
        -1,
        V.compare(tree(order[i]), tree(order[i + 1])),
        order[i] .. " < " .. order[i + 1]
      )
      assert.are.equal(1, V.compare(tree(order[i + 1]), tree(order[i])))
    end
  end)

  it("finds equal what jsonb finds equal, numbers exactly", function()
    local same = {
      { "1", "1.0" },
      { "1e2", "100" },
      { "0", "-0.0" },
      { "0.5", "5e-1" },
      { '{"a":1,"b":2}', '{"b":2,"a":1}' },
      { '{"a":1,"a":2}', '{"a":2}' },
      { "123456789012345678901234567890", "1.2345678901234567890123456789e29" },
    }
    for _, c in ipairs(same) do
      assert.are.equal(0, V.compare(tree(c[1]), tree(c[2])), c[1] .. " = " .. c[2])
      assert.are.equal(V.key(tree(c[1])), V.key(tree(c[2])))
    end
    local differ = {
      { "12345678901234567890", "12345678901234567891" },
      { "[1,2]", "[2,1]" },
      { '"a"', '"A"' },
      { "1", '"1"' },
    }
    for _, c in ipairs(differ) do
      assert.are_not.equal(0, V.compare(tree(c[1]), tree(c[2])))
      assert.are_not.equal(V.key(tree(c[1])), V.key(tree(c[2])))
    end
  end)

  it("converts Lua tables both ways, keeping [] and {} apart", function()
    local null = {}
    assert.are.equal(
      '{"a":[1,2.5,null],"b":"x"}',
      V.from_lua({ b = "x", a = { 1, 2.5, null } }, null)
    )
    assert.are.equal("{}", V.from_lua(setmetatable({}, V.OBJECT_MT), null))
    local back = V.to_lua(tree('{"a": [], "b": {}, "c": null, "d": 1.5}'), null)
    assert.are.equal(V.ARRAY_MT, getmetatable(back.a))
    assert.are.equal(V.OBJECT_MT, getmetatable(back.b))
    assert.are.equal(null, back.c)
    assert.are.equal(1.5, back.d)
    assert.is_nil((V.from_lua({ 1, nil, 3, x = 1 }, null)))
  end)

  it("says why a text is not JSON", function()
    local t, err = V.parse("[1,")
    assert.is_nil(t)
    assert.is_truthy(tostring(err):find("byte"))
  end)
end)
