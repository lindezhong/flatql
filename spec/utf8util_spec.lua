local U = require("flatql.utf8util")

describe("utf8util", function()
  it("encodes code points as SQLite's char()", function()
    assert.are.equal("A", U.encode(65))
    assert.are.equal("é", U.encode(0xE9))
    assert.are.equal("中", U.encode(0x4E2D))
    assert.are.equal("😀", U.encode(0x1F600))
    assert.are.equal("\239\191\189", U.encode(-1))
    assert.are.equal("\239\191\189", U.encode(0x110000))
    assert.are.equal("\237\160\128", U.encode(0xD800)) -- written as it is
  end)

  it("reads characters as READ_UTF8, invalid ones too", function()
    assert.are.same({ 0x4E2D, 4 }, { U.read("中", 1) })
    assert.are.same({ 0x80, 2 }, { U.read("\128", 1) }) -- a stray continuation byte
    assert.are.same({ 0xFFFD, 3 }, { U.read("\192\129", 1) }) -- overlong 7-bit value
    assert.are.same({ 0xFFFD, 4 }, { U.read("\237\160\128", 1) }) -- a surrogate
    assert.are.same({ 0xE9, 3 }, { U.read("\195\169a", 1) })
  end)

  it("skips as SQLITE_SKIP_UTF8", function()
    assert.are.equal(4, U.skip("中x", 1))
    assert.are.equal(2, U.skip("\128\128", 1)) -- continuation lead: one byte
    assert.are.equal(2, U.skip("a", 1))
  end)

  it("counts characters as length()", function()
    assert.are.equal(3, U.length("abc"))
    assert.are.equal(2, U.length("中文"))
    assert.are.equal(1, U.length("a\0bc"))
    assert.are.equal(1, U.length("\128\128\128")) -- one lead taking the rest
    assert.are.equal(2, U.length("a\128"))
  end)

  it("checks UTF-8 strictly", function()
    assert.is_true(U.valid("plain"))
    assert.is_true(U.valid("中文 é 😀"))
    assert.are.same({ false, 2 }, { U.valid("a\128") })
    assert.are.same({ false, 1 }, { U.valid("\192\129") })
    assert.are.same({ false, 1 }, { U.valid("\237\160\128") })
    assert.are.same({ false, 1 }, { U.valid("\244\144\128\128") })
    assert.are.same({ false, 3 }, { U.valid("ab\228\184") })
    assert.are.same({ false, 1 }, { U.valid("\214\208\206\196") }) -- GBK for 中文
  end)

  it("maps ASCII case only", function()
    assert.are.equal("ABC É", U.upper("abc É"))
    assert.are.equal("abc é", U.lower("ABC é"))
    assert.are.equal("Ä", U.upper("Ä"))
  end)
end)
