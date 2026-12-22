local D = require("flatql.decimal")

local function new(text)
  return assert(D.new(text))
end

local function calc(op, a, b)
  return D.text(D[op](new(a), new(b)))
end

-- (the values are Python's decimal, division's PostgreSQL's)
describe("decimal", function()
  it("reads and writes numbers with their scale", function()
    for text, want in pairs({
      ["1.50"] = "1.50",
      ["-0"] = "0",
      ["1e3"] = "1000",
      ["1.5e-3"] = "0.0015",
      ["12345678901234567890.000000000000000001"] = "12345678901234567890.000000000000000001",
    }) do
      assert.are.equal(want, D.text(new(text)))
    end
    assert.is_nil(D.new("1e1000000"))
  end)

  it("calculates exactly", function()
    assert.are.equal("0.3", calc("add", "0.1", "0.2"))
    assert.are.equal("-0.9999999999999999999", calc("sub", "0.0000000000000000001", "1"))
    assert.are.equal("2.2000", calc("mul", "1.10", "2.00"))
    assert.are.equal(
      "121932631137021795226185032733622923332237463801111263526900",
      calc("mul", "123456789012345678901234567890", "987654321098765432109876543210")
    )
    assert.are.equal("-3", calc("mod", "-7", "4"))
    assert.are.equal("0.1", calc("mod", "5.5", "0.6"))
  end)

  it("divides to PostgreSQL's number of digits", function()
    assert.are.equal("0.33333333333333333333", calc("div", "1", "3"))
    assert.are.equal("14285.714285714286", calc("div", "100000", "7"))
  end)

  it("rounds half away from zero, up and down", function()
    assert.are.equal("1.26", D.text(D.round(new("1.255"), 2)))
    assert.are.equal("-3", D.text(D.round(new("-2.5"), 0)))
    assert.are.equal("1200", D.text(D.round(new("1234.5"), -2)))
    assert.are.equal("-2", D.text(D.floor(new("-1.5"))))
    assert.are.equal("-1", D.text(D.ceil(new("-1.5"))))
    assert.are.equal(0, D.compare(new("1.0"), new("1")))
  end)
end)
