-- The stable merge sort (design 14.5).
local sort = require("flatql.sort")

describe("sort", function()
  it("sorts, keeping equal elements in their order", function()
    local seed = 11
    for _, n in ipairs({ 0, 1, 2, 7, 8, 9, 31, 100, 257 }) do
      local list = {}
      for i = 1, n do
        seed = (seed * 1103515245 + 12345) % 2147483648
        list[i] = { k = seed % 10, i = i }
      end
      sort.sort(list, function(a, b)
        return a.k - b.k
      end)
      for i = 2, n do
        local a, b = list[i - 1], list[i]
        assert.is_true(a.k < b.k or (a.k == b.k and a.i < b.i))
      end
      assert.are.equal(n, #list)
    end
  end)
end)
