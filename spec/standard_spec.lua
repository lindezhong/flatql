-- The SQL standard (ISO/IEC 9075): spec/standard/*.test (spec/standardtest.lua says how),
-- results from PostgreSQL (`make golden`), against spec/standard/features.tsv, flatql's
-- status of each of the standard's features (spec/standardcheck.lua says what agrees).
-- Each feature's records run on a new :memory: database. A record passes, or fails where
-- an `xfail flatql` line says it does; a feature marked yes has no such record, one marked
-- partial or no has one at least, or a note saying why it has no records. Nothing here
-- changes the table: a mismatch fails, and the table is changed by hand. `make test`
-- prints a report after (scripts/standard_report.lua).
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

describe("the check of the statuses", function()
  -- What it says of one feature; t: its records and how many of them are marked xfail.
  local function problems(status, note, t)
    local e = { id = "Z001", name = "Z", status = status, note = note }
    return table.concat(check.status_problems({ e }, { Z001 = t }), "\n")
  end
  local passes, fails = { records = 2, xfails = 0 }, { records = 2, xfails = 1 }

  it("wants records of each feature, or the reason why it has none", function()
    for _, status in ipairs({ "partial", "no" }) do
      assert.matches(
        "Z001 is " .. status .. " and has no records: write some",
        problems(status, "no Z")
      )
      assert.are.equal("", problems(status, "no Z; no records: nothing shows it"))
      assert.matches("a note with `no records:`", problems(status, "no records: why", fails))
      assert.are.equal("", problems(status, "no Z", fails))
      assert.matches("none of its 2 records is marked xfail", problems(status, "no Z", passes))
    end
    assert.matches("is yes and has no records", problems("yes", ""))
    assert.are.equal("", problems("yes", "", passes))
    assert.are.equal("", problems("host", "modules"))
    assert.are.equal("", problems("network", "connections"))
  end)

  it("takes a feature's subfeatures' records for its own", function()
    local list2 = {
      { id = "Z001", name = "Z", status = "no", note = "no Z" },
      { id = "Z001-01", name = "Z1", status = "no", note = "no Z" },
    }
    assert.are.same({}, check.status_problems(list2, { ["Z001-01"] = fails }))
    assert.are.equal(1, #check.status_problems(list2, {}))
  end)
end)
