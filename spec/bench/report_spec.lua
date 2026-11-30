-- The benchmark report's JSON: what it writes it reads back (bench/report.lua).
local report = require("bench.report")

describe("bench report JSON", function()
  it("round-trips a run", function()
    local run = {
      runtime = "jit",
      results = {
        { name = 'a "quoted" case', ns = 2136.29, kb = 8.07031, samples = 11, ops = 16384 },
        { name = "noop", ns = 0.25, kb = 0, samples = 11, ops = 134217728 },
      },
    }
    assert.are.same(run, report._decode(report._encode(run)))
  end)

  it("reads an empty result list", function()
    assert.are.same(
      { runtime = "5.4", results = {} },
      report._decode('{ "results": [], "runtime": "5.4" }')
    )
  end)
end)
