-- DECFLOAT's arithmetic (decfloat.lua) against Python's decimal module, contexts of the same
-- precision, exponents and rounding (spec/fixtures/decfloat.tsv: operation, operands, their
-- precisions, result; OVER an overflow), and against flatql's decimals.
local F = require("flatql.decfloat")
local N = require("flatql.numeric")
local T = require("flatql.types")

local function run(op, a, b, pa, pb)
  local x = assert(F.parse(a, pa))
  assert.equal(a, x.s)
  if op == "r" then
    return F.round(x, tonumber(b)).s
  end
  local y = assert(F.parse(b, pb))
  local f = ({ ["+"] = F.add, ["-"] = F.sub, ["*"] = F.mul, ["/"] = F.div, ["%"] = F.mod })[op]
  if f then
    return f(x, y).s
  elseif op == "k" then -- equal keys for equal values, a decimal's too
    assert.equal(N.key(F.decimal(x)), F.key(x))
    assert.equal(F.compare(x, y) == 0, F.key(x) == F.key(y))
  end
  return ("%d"):format(F.compare(x, y))
end

describe("decfloat", function()
  it("computes as Python's decimal does", function()
    local n = 0
    for line in io.lines("spec/fixtures/decfloat.tsv") do
      local op, a, b, pa, pb, want = line:match("^(.-)\t(.-)\t(.-)\t(.-)\t(.-)\t(.*)$")
      local ok, got = pcall(run, op, a, b, tonumber(pa), tonumber(pb))
      if want == "OVER" then
        assert.is_false(ok)
        assert.equal("value overflows decfloat format", (got --[[@as table]]).message)
      else
        assert(ok, got)
        assert.equal(want, got, line)
      end
      n = n + 1
    end
    assert.is_true(n > 100)
  end)

  it("rounds down, up and to an integer by its sign", function()
    for _, c in ipairs({
      { "2.5", "2", "2", "3" },
      { "-2.5", "-2", "-3", "-2" },
      { "0.001", "0", "0", "1" },
      { "-0.001", "0", "-1", "0" },
      { "1E+3", "1E+3", "1E+3", "1E+3" },
      { "7", "7", "7", "7" },
    }) do
      local v = assert(F.parse(c[1], 16))
      assert.equal(c[2], F.trunc(v, 0).s)
      assert.equal(c[3], F.floor(v).s)
      assert.equal(c[4], F.ceil(v).s)
    end
  end)

  it("shares the key of the INTEGER, decimal or REAL it equals", function()
    for _, s in ipairs({
      "0",
      "1.50",
      "1E+2",
      "9007199254740991",
      "9007199254740992",
      "12345678901234568",
      "0.30000000000000004",
      "1E+300",
      "1.7976931348623157E+308",
      "2.2250738585072014E-308",
    }) do
      local v = assert(F.parse(s, 34))
      local real = T.real(assert(tonumber(s)))
      assert.equal(0, T.compare(v, real), s)
      assert.equal(T.key(real), T.key(v), s)
      assert.equal(T.key(assert(T.decimal(s))), T.key(v), s)
      assert.equal(0, T.compare(T.negate(v), T.negate(real)), s)
      assert.equal(T.key(T.negate(real)), T.key(T.negate(v)), s)
    end
    -- Two numbers of one double, whose text (SQLite's) is the longer: the shorter is the REAL.
    local short, long = T.decimal("93.6956579675431"), T.decimal("93.695657967543099")
    ---@cast short -nil
    ---@cast long -nil
    local real = T.real(93.6956579675431)
    assert.equal("93.695657967543099", T.format_real(real.n))
    assert.are_not.equal(T.key(short), T.key(long))
    assert.equal(T.key(real), T.key(short))
    assert.equal(0, T.compare(F.from(short, 34), real))
    assert.equal(-1, T.compare(F.from(long, 34), real))
    for _, s in ipairs({ "0.300000000000000041", "9007199254740993", "1E+400", "1E-400" }) do
      local v = assert(F.parse(s, 34))
      assert.equal("string", type(T.key(v)), s)
      assert.are_not.equal(0, T.compare(v, T.real(assert(tonumber(s)))), s)
    end
  end)
end)
