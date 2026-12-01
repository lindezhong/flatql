-- LIKE and GLOB against SQLite's results (spec/golden/sqlite/pattern.tsv, make golden).
local pattern = require("flatql.pattern")

local function unquote(s)
  return (s:match("^'(.*)'$"):gsub("''", "'"))
end

describe("pattern", function()
  it("matches as SQLite's LIKE, LIKE ... ESCAPE and GLOB", function()
    local bad, n = {}, 0
    for line in io.lines("spec/golden/sqlite/pattern.tsv") do
      if line:sub(1, 1) ~= "#" then
        n = n + 1
        local p, s, like, esc, glob = line:match("^(.-)\t(.-)\t(.-)\t(.-)\t(.-)$")
        p, s = unquote(p), unquote(s)
        local got = {
          pattern.like(p, s) and "1" or "0",
          pattern.like(p, s, 92) and "1" or "0",
          pattern.glob(p, s) and "1" or "0",
        }
        local want = { like, esc, glob }
        for k = 1, 3 do
          if got[k] ~= want[k] then
            bad[#bad + 1] = ("%q vs %q: %s got %s, SQLite %s"):format(
              p,
              s,
              ({ "LIKE", "LIKE ESCAPE", "GLOB" })[k],
              got[k],
              want[k]
            )
          end
        end
      end
    end
    assert.is_true(n > 300)
    assert.are.same({}, bad)
  end)
end)
