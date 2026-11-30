-- The benchmark machinery itself: a call that does nothing, and a small table workload.
-- Real cases (design 14.8: open, first query, cached query, one-row commit, bulk insert,
-- primary key lookup, peak memory) come with the features of each phase.
local measure = require("bench.helpers").measure

describe("bench machinery #noop", function()
  it("an empty call", function()
    local r = measure("noop", function() end)
    assert.is_true(r.ns >= 0 and r.ops >= 1)
  end)

  it("insert 1000 values into a table", function()
    local r = measure("table insert 1k", function()
      local t = {}
      for i = 1, 1000 do
        t[i] = i
      end
      return t
    end)
    assert.is_true(r.kb > 0)
  end)
end)
