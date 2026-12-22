-- Exact decimals as SQL's values: the small form (a double's integer and a scale) and the
-- large one (decimal.lua's limbs) are one number, and compare() agrees with key().
local N = require("flatql.numeric")
local T = require("flatql.types")
local D = require("flatql.decimal")

local function new(text)
  return assert(N.parse(text), text)
end

local TEXTS = {
  "0",
  "0.00",
  "1",
  "-1",
  "1.0",
  "1.50",
  "1.5",
  "-0.5",
  "0.1",
  "0.30",
  "1.005",
  "-7.25",
  "99999.99999",
  "4503599627370496.5",
  "9007199254740990",
  "9007199254740991",
  "9007199254740991.0",
  "9007199254740992",
  "-9007199254740992",
  "9007199254740993",
  "0.9007199254740993",
  "12345678901234567890.000000000000000001",
  "0.00000000000000000001",
  "-99999999999999999999999999999999999999",
}

describe("numeric", function()
  it("keeps the text of a number, its scale included", function()
    for _, text in ipairs(TEXTS) do
      assert.are.equal(text, new(text).s)
    end
    for text, want in pairs({
      ["+1.5"] = "1.5",
      [".5"] = "0.5",
      ["5."] = "5",
      ["-0.0"] = "0.0",
      ["007"] = "7",
      ["1e3"] = "1000",
      ["1.5e-3"] = "0.0015",
      ["12E20"] = "1200000000000000000000",
    }) do
      assert.are.equal(want, new(text).s)
    end
    for _, text in ipairs({ "", ".", "-", "1x", "0x10", "1e", "inf", "nan", "1 2", "1.2.3" }) do
      assert.is_nil((N.parse(text)))
    end
  end)

  it("calculates as the limbs do, whatever the size", function()
    for _, a in ipairs(TEXTS) do
      for _, b in ipairs(TEXTS) do
        local x, y = new(a), new(b)
        local p, q = assert(D.new(a)), assert(D.new(b))
        for _, op in ipairs({ "add", "sub", "mul" }) do
          assert.are.equal(D.text(D[op](p, q)), N[op](x, y).s, a .. " " .. op .. " " .. b)
        end
        if not N.is_zero(y) then
          assert.are.equal(D.text(D.div(p, q)), N.div(x, y).s, a .. " / " .. b)
          assert.are.equal(D.text(D.mod(p, q)), N.mod(x, y).s, a .. " % " .. b)
        end
      end
    end
  end)

  it("rounds halves away from zero", function()
    for _, c in ipairs({
      { "2.345", 2, "2.35" },
      { "-2.345", 2, "-2.35" },
      { "2.344", 2, "2.34" },
      { "0.5", 0, "1" },
      { "-0.4", 0, "0" },
      { "1.5", 3, "1.500" },
      { "1250", -2, "1300" },
      { "49", -2, "0" },
      { "9007199254740991.5", 0, "9007199254740992" },
      { "123456789012345678901234567890.55", 1, "123456789012345678901234567890.6" },
    }) do
      assert.are.equal(c[3], N.round(new(c[1]), c[2]).s, c[1])
    end
  end)

  it("compares and keys the same values as equal", function()
    ---@type any[]
    local values = { 0, 1, -1, 2, 9007199254740991, -9007199254740991 }
    for _, text in ipairs(TEXTS) do
      values[#values + 1] = new(text)
    end
    for _, a in ipairs(values) do
      for _, b in ipairs(values) do
        local c = T.compare(a, b)
        assert.are.equal(-c, T.compare(b, a))
        assert.are.equal(c == 0, T.key(a) == T.key(b), T.totext(a) .. " " .. T.totext(b))
      end
    end
    -- A REAL's key is that of the decimal with its digits, up to 15 of them.
    for _, text in ipairs({ "0.1", "1.50", "-7.25", "99999.99999", "123456.789012345" }) do
      local real = T.real(tonumber(text) --[[@as number]])
      assert.are.equal(0, T.compare(new(text), real))
      assert.are.equal(T.key(real), T.key(new(text)))
    end
  end)

  it("holds PostgreSQL's most digits, and no more", function()
    local most = new("1e131071")
    assert.are.equal(131072, #most.s)
    for _, f in ipairs({
      function()
        N.parse("1e131072")
      end,
      function()
        N.mul(most, 10)
      end,
    }) do
      local ok, e = pcall(f)
      assert.is_false(ok)
      assert.are.equal("value overflows numeric format", (e --[[@as table]]).message)
    end
    assert.are.equal("0", N.sub(most, most).s)
  end)

  it("is a value of flatql", function()
    local v = new("1.50")
    assert.are.equal("decimal", T.typeof(v))
    assert.are.equal("1.50", T.totext(v))
    assert.are.equal(1.5, T.realvalue(v))
    assert.are.equal(1, T.intvalue(v))
    assert.is_true(T.truth(v))
    assert.is_false(T.truth(new("0.00")))
    assert.are.equal(T.MAXINT, T.intvalue(new("99999999999999999999")))
    assert.are.equal(-T.MAXINT, T.intvalue(new("-99999999999999999999")))
  end)
end)
