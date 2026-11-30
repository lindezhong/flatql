-- flatql.fpdecode: SQLite's approximate digits of a double (sqlite3Fp2Convert10). The full
-- comparison with SQLite is spec/golden_types_spec.lua (format_real.tsv).
local F = require("flatql.fpdecode")

describe("fpdecode.digits18", function()
  it("gives SQLite's 18 digits and exponent", function()
    assert.are.same({ "1000000000000000056", -19 }, { F.digits18(0.1) })
    assert.are.same({ "500000000000000000", -18 }, { F.digits18(0.5) })
    assert.are.same({ "100000000000000000", -17 }, { F.digits18(1) })
  end)

  it("handles the extremes of the double range", function()
    local d, p = F.digits18(5e-324)
    assert.are.equal(-341, p)
    assert.are.equal("494065645841246544", d:sub(1, 18))
    d, p = F.digits18(1.7976931348623157e308)
    assert.are.equal("179769313486231570", d:sub(1, 18))
    assert.are.equal(290, p)
  end)
end)
