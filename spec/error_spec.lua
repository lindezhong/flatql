local E = require("flatql.error")

describe("flatql.error", function()
  it("raises errors with a code and a message", function()
    local ok, e = pcall(E.raise, "CONSTRAINT", "NOT NULL constraint failed: %s", "notes.title")
    ---@cast e flatql.Error
    assert.is_false(ok)
    assert.is_true(E.is(e))
    assert.is_true(E.is(e, "CONSTRAINT"))
    assert.is_false(E.is(e, "BUSY"))
    assert.are.equal("NOT NULL constraint failed: notes.title", e.message)
    assert.are.equal("flatql: NOT NULL constraint failed: notes.title (CONSTRAINT)", tostring(e))
  end)

  it("keeps a message without arguments as it is", function()
    local _, e = pcall(E.raise, "ERROR", "100% done")
    ---@cast e flatql.Error
    assert.are.equal("100% done", e.message)
  end)

  it("says where, when it knows", function()
    local _, e =
      pcall(E.raise_at, "SYNTAX", { file = "<sql>", line = 1, col = 8 }, "near %q", "FORM")
    assert.are.equal('flatql: <sql>:1:8: near "FORM" (SYNTAX)', tostring(e))
  end)

  it("refuses unknown codes", function()
    assert.has_error(function()
      E.new("NOPE", "x")
    end)
  end)

  it("turns any other error into an ERROR", function()
    local ok, e = E.pcall(function()
      error("boom", 0)
    end)
    assert.is_false(ok)
    assert.are.equal("ERROR", e.code)
    assert.are.equal("boom", e.message)
    local ok2, a, b = E.pcall(function(x)
      return x, nil
    end, 1)
    assert.are.same({ true, 1 }, { ok2, a, b })
  end)
end)
