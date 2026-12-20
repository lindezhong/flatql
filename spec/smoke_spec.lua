-- The library loads, on the interpreter the run asked for (scripts/test.lua sets FLATQL_RT).
local helpers = require("spec.helpers")

describe("flatql", function()
  it("loads and has a version", function()
    local flatql = require("flatql")
    assert.are.equal("0.10.0", flatql._VERSION)
    local db = assert(flatql.open(":memory:"))
    assert.are.equal(flatql._VERSION, db:rows("SELECT sqlite_version() AS v")().v)
    db:close()
  end)

  it("runs on the requested interpreter", function()
    local want = os.getenv("FLATQL_RT")
    if want then
      assert.are.equal(want, helpers.runtime())
    end
  end)
end)
