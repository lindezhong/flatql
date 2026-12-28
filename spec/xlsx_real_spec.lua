-- Workbooks that real Excel saved (Apache POI's test data, scripts/pins.sh): what flatql reads
-- there, and that all else is as it was after a change.
local flatql = require("flatql")
local helpers = require("spec.helpers")
local zip = require("flatql.codec.zip")

local FROM = "deps/test/xlsx/"

describe("workbooks Excel saved", function()
  local dir, db
  before_each(function()
    dir = helpers.tmpdir()
  end)
  after_each(function()
    if db then
      db:close()
      db = nil
    end
    helpers.rmdir(dir)
  end)
  local function bytes(path)
    local f = assert(io.open(path, "rb"))
    local s = f:read("*a")
    f:close()
    return s
  end
  local function open(name)
    if db then
      db:close()
    end
    local f = assert(io.open(dir .. "/" .. name .. ".xlsx", "wb"))
    f:write(bytes(FROM .. name .. ".xlsx"))
    f:close()
    db = assert(flatql.open(dir .. "/" .. name .. ".xlsx"))
  end
  local function all(sql)
    local out = {}
    for row in db:rows(sql) do
      local t = {}
      for i = 1, #row do
        t[i] = type(row[i]) == "number" and ("%.14g"):format(row[i]) or tostring(row[i])
      end
      out[#out + 1] = table.concat(t, "|")
    end
    return out
  end

  it("reads them", function()
    for _, c in ipairs({
      { "StructuredReferences", "Table", "1|one|1", "121|eleven|11" },
      { "ExcelTables", "ExcelTable", "Anton|44|4", "C\195\164sar|21|2" },
      { "TablesWithDifferentHeaders", "FloatHeaders", "AB|CD", "AB|CD" },
      { "TablesWithDifferentHeaders", "NoExplicitHeaders", "12|34", "AB|CD" }, -- (no header row)
      { "SimpleWithComments", "Sheet1", "2|two", "3|three" },
      { "tableStyle", "Sheet1", "a|j|x|1", "d|m|zz|4" },
    }) do
      open(c[1])
      local rows = all("SELECT * FROM [" .. c[2] .. "]")
      assert.are.equal(c[3], rows[1])
      assert.are.equal(c[4], rows[#rows])
      assert.are.same({ "ok" }, all("PRAGMA integrity_check"))
    end
    open("WithVariousData")
    assert.are.same(
      { "26.7|Link to http://poi.apache.org/" },
      all("SELECT A1, C1 FROM Sheet1 WHERE B1 = 'Foo Foo'")
    )
  end)

  it("changes one cell, and leaves every other part as it was", function()
    for _, c in ipairs({
      { "WithChart", "Sheet1", "10", 5, "xl/worksheets/sheet1.xml" },
      { "tableStyle", "Sheet1", "value", 5, "xl/worksheets/sheet1.xml" },
    }) do
      open(c[1])
      assert(db:exec(("UPDATE [%s] SET [%s] = %d"):format(c[2], c[3], c[4])))
      local was = assert(zip.read(bytes(FROM .. c[1] .. ".xlsx")))
      local now = assert(zip.read(bytes(dir .. "/" .. c[1] .. ".xlsx")))
      assert.are.equal(#was.entries, #now.entries)
      for i, e in ipairs(was.entries) do
        assert.are.equal(e.name, now.entries[i].name)
        -- (xl/workbook.xml: has Excel compute the formulas)
        if e.name ~= c[5] and e.name ~= "xl/workbook.xml" then
          assert.are.equal(zip.data(was, e.name), zip.data(now, e.name), e.name)
        end
      end
    end
  end)
end)
