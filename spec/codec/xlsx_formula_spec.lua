-- Formulas of a workbook (codec/xlsx/formula.lua): their references once rows or columns were
-- taken out or put in, as Excel changes them, and copied to other cells.
local formula = require("flatql.codec.xlsx.formula")

describe("codec/xlsx/formula", function()
  local gone = { r = formula.map({ { gone = { 3, 4, 7 } } }, formula.ROWS) }
  local put = { r = formula.map({ { at = 5, n = 2 } }, formula.ROWS) }
  local cols = { c = formula.map({ { gone = { 2 } } }, formula.COLUMNS) }

  it("follows rows taken out", function()
    for _, c in ipairs({
      { "A1", "A1" },
      { "A5+$B$6*C$8", "A3+$B$4*C$5" },
      { "A3", "#REF!" },
      { "SUM(A1:A3)", "SUM(A1:A2)" },
      { "SUM(A3:A4)", "SUM(#REF!)" },
      { "SUM(A3:A5,A4:B9)", "SUM(A3:A3,A3:B6)" },
      { "SUM(A9:A1)", "SUM(A6:A1)" },
      { "SUM(B:B)+SUM(5:9)+SUM($3:$4)", "SUM(B:B)+SUM(3:6)+SUM(#REF!)" },
      { "SUM(A1:A1048576)", "SUM(A1:A1048576)" },
      { '"A5"&A5&"say ""A5"""', '"A5"&A3&"say ""A5"""' },
      { "LOG10(A5)+TAX2024X+A5B+_A5+A5.x", "LOG10(A3)+TAX2024X+A5B+_A5+A5.x" },
      { "Other!A5+T!A5+'T'!A5:B6+t!a5", "Other!A5+T!A3+'T'!A3:B4+t!A3" },
      { "'Other one'!A5+'It''s'!A5", "'Other one'!A5+'It''s'!A5" },
      { "[1]T!A5+'[b.xlsx]T'!A5+T:U!A5", "[1]T!A5+'[b.xlsx]T'!A5+T:U!A5" },
      { "Table1[[#This Row],[A5]]*A5", "Table1[[#This Row],[A5]]*A3" },
      { "Table1[@[a']b]]+A5", "Table1[@[a']b]]+A3" },
      { "#REF!+A5+#N/A", "#REF!+A3+#N/A" },
      { "INDEX(A5:B9,1,2):C5", "INDEX(A3:B6,1,2):C3" },
      { "1.5E+3*A5%-2^A6", "1.5E+3*A3%-2^A4" },
      { "IF(A5<>1,{1,2;3,4},TRUE)", "IF(A3<>1,{1,2;3,4},TRUE)" },
      { "XFD5+XFE5+A1048577", "XFD3+XFE5+A1048577" },
    }) do
      assert.are.equal(c[2], formula.moved(c[1], true, "T", gone), c[1])
    end
  end)

  it("follows only the sheet's name from another sheet", function()
    assert.are.equal("A5+T!A3", formula.moved("A5+T!A5", false, "T", gone))
    assert.are.equal(
      "T!$A$1:$F$6,T!$1:$1,#REF!",
      formula.moved("T!$A$1:$F$9,T!$1:$1,T!$A$3", false, "T", gone)
    )
    assert.are.equal("1+#REF!", formula.moved("1+'It''s'!A3", false, "It's", gone))
    assert.are.equal("'It''s'!A3", formula.moved("'It''s'!A5", false, "It's", gone))
  end)

  it("follows rows put in, and columns", function()
    assert.are.equal(
      "A4+A7+SUM(A1:A4)+SUM(A1:A7)",
      formula.moved("A4+A5+SUM(A1:A4)+SUM(A1:A5)", true, "T", put)
    )
    assert.are.equal(
      "A1+#REF!+B1+SUM(A1:B1)+SUM(#REF!)+SUM(B:C)+2:2",
      formula.moved("A1+B1+C1+SUM(A1:C1)+SUM(B:B)+SUM(C:D)+2:2", true, "T", cols)
    )
  end)

  it("makes one change after another", function()
    local map = formula.map({ { gone = { 2 } }, { at = 2, n = 3 } }, formula.ROWS)
    assert.is_nil(map.area(2, 2))
    assert.are.same({ 5, 5 }, { map.area(3, 3) })
    assert.are.same({ 1, 6 }, { map.area(1, 4) })
    assert.are.equal(5, map.near(2))
  end)

  it("copies a formula to another cell", function()
    assert.are.equal("B4+$A3+B$1+$A$1+T!C5", formula.copied("A2+$A1+A$1+$A$1+T!B3", 2, 1))
    assert.are.equal("#REF!", formula.copied("A1", -1, 0))
    assert.are.equal("SUM(B3:C4)", formula.copied("SUM(A1:B2)", 2, 1))
  end)

  it("follows the names of sheets and of a table's columns", function()
    local function sheet(name)
      return ({ T = "New one", ["It's"] = "Its", gone = false })[name]
    end
    local function tables(name)
      if name == "Old" then
        return false
      end
      return name == "Tab"
          and function(column)
            return ({ a = "b]", ["x#y"] = "z", lost = false })[column]
          end
        or nil
    end
    for _, c in ipairs({
      { "T!A1+U!A1+A1+'T'!B2:C3", "'New one'!A1+U!A1+A1+'New one'!B2:C3" },
      { "'It''s'!A1&\"T!A1\"", "'Its'!A1&\"T!A1\"" },
      { "SUM(T:U!A1)+SUM('T:It''s'!A1:B2)", "SUM('New one:U'!A1)+SUM('New one:Its'!A1:B2)" },
      { "gone!A1+SUM(gone!$A$1:B2)+gone!name+1", "#REF!+SUM(#REF!)+#REF!+1" },
      { "[1]T!A1+'[1]T'!A1", "[1]T!A1+'[1]T'!A1" },
      { "SUM(Tab[a])+Tab[c]", "SUM(Tab[b']])+Tab[c]" },
      { "Tab[[#This Row],[a]]*Tab[[a]:[x'#y]]", "Tab[[#This Row],[b']]]*Tab[[b']]:[z]]" },
      { "Tab[@a]+Tab[#Totals]+Tab", "Tab[@b']]+Tab[#Totals]+Tab" },
      { "SUM(Tab[lost])+Tab[[#Data],[lost]]", "SUM(#REF!)+#REF!" },
      { "SUM(Old[a])+ROWS(Old)+Old(1)", "SUM(#REF!)+ROWS(#REF!)+Old(1)" },
    }) do
      assert.are.equal(c[2], formula.names(c[1], sheet, tables), c[1])
    end
  end)
end)
