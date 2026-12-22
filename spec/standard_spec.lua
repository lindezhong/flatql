-- The SQL standard (ISO/IEC 9075): spec/standard/*.test (spec/standardtest.lua says how),
-- results from PostgreSQL (`make golden`), against spec/standard/features.tsv, flatql's
-- status of each of the standard's features (spec/standardcheck.lua says what agrees).
-- Each feature's records run on a new :memory: database. A record passes, or fails where
-- an `xfail flatql` line says it does; a feature marked yes has no such record, one marked
-- partial or no has one at least (if it has records). Nothing here changes the table: a
-- mismatch fails, and the table is changed by hand. `make test` prints a report after
-- (scripts/standard_report.lua).
local check = require("spec.standardcheck")
local std = require("spec.standardtest")

local list, by_id = std.features(check.FEATURES)
local tested = {} -- feature id -> what its records gave (standardcheck.run_file)

describe("the SQL standard", function()
  it("lists each feature once, with a known status and a note when not yes", function()
    assert.are.same({}, check.table_problems(list))
  end)

  for _, path in ipairs(check.files()) do
    it(path:match("^spec/standard/(.+)%.test$"), function()
      assert.are.same({}, check.run_file(path, by_id, tested))
    end)
  end

  it("is what INFORMATION_SCHEMA.SQL_FEATURES says (scripts/sqlfeatures.lua, by hand)", function()
    local features = require("scripts.sqlfeatures")
    local f = assert(io.open(features.PATH, "rb"))
    local text = f:read("*a")
    f:close()
    -- (not are.equal: the two texts are long)
    assert(text == features.text(list), features.PATH .. ": run scripts/sqlfeatures.lua")
  end)

  it("has statuses that agree with the records' xfail marks", function()
    assert.are.same({}, check.status_problems(list, tested))
  end)
end)
