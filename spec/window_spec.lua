-- Window functions (window.lua) beside what spec/sql/window*.test has: how much they read.
local window = require("flatql.window")

describe("a window function", function()
  it("reads one row of the frame for last_value, not all of them", function()
    local rows = {}
    for i = 1, 200 do
      rows[i] = { i }
    end
    local none = { fs = {}, terms = {} }
    for _, exclude in ipairs({ false, "current row" }) do
      local reads = 0
      local w = {
        partition = none,
        order = none,
        frame = {
          type = "rows",
          start = { kind = "unbounded" },
          finish = { kind = "unbounded" },
          exclude = exclude or nil,
        },
        offsets = function()
          return {}
        end,
      }
      local value = function(row)
        reads = reads + 1
        return row[1]
      end
      local out = window.compute(
        rows,
        { { window = w, name = "last_value", args = { value } } },
        function() -- (no terms: all rows are equal)
          return function()
            return 0
          end
        end
      )
      assert.are.equal(200, out[rows[1]][1])
      assert.are.equal(exclude and 199 or 200, out[rows[200]][1])
      assert.are.equal(200, reads)
    end
  end)
end)
