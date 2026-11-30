local B = require("flatql.bigint")

describe("bigint", function()
  it("holds integral doubles beyond 2^53 exactly", function()
    assert.are.equal(
      "1000000000000000052504760255204420248704468581108159154915854115511802457988908195786371375080447864043704443832883878176942523235360430575644792184786706982848387200926575803737830233794788090059368953234970799945081119038967640880074652742780142494579258788820056842838115669472196386865459400540160",
      B.digits(B.from_double(1e300))
    )
    assert.are.equal("9007199254740992", B.digits(B.from_double(2 ^ 53)))
    assert.are.equal("0", B.digits(B.from_double(0)))
  end)

  it("reads decimal digits and takes remainders", function()
    local x = B.from_digits("12345678901234567890123")
    assert.are.equal("12345678901234567890123", B.digits(x))
    assert.are.equal("963201", B.digits(B.mod(x, B.from_digits("1000003")))) -- Python
    assert.are.equal("0", B.digits(B.mod(B.from_digits("1000"), B.from_digits("10"))))
    assert.are.equal("7", B.digits(B.mod(B.from_digits("7"), B.from_double(1e300))))
  end)

  it("converts back to the nearest double", function()
    assert.are.equal(1e300, B.tonumber(B.from_double(1e300)))
    assert.are.equal(2 ^ 60, B.tonumber(B.from_digits("1152921504606846976")))
  end)
end)
