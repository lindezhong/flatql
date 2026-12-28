-- Rows taken out of a sheet, and put in above what is under an Excel table: the rows below move,
-- and with them everything in the workbook that names a cell of the sheet.
local flatql = require("flatql")
local helpers = require("spec.helpers")
local W = require("spec.xlsxbook")
local zip = require("flatql.codec.zip")

local TABLE = '<table xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" id="1" '
  .. 'name="T" displayName="T" ref="B2:C5" totalsRowCount="1"><autoFilter ref="B2:C4"/>'
  .. '<tableColumns count="2"><tableColumn id="1" name="id"/><tableColumn id="2" name="n"/>'
  .. "</tableColumns></table>"

local function f(text, v, attrs)
  return ("<c%%s><f%s>%s</f><v>%s</v></c>"):format(attrs or "", text, v)
end

describe("rows of a workbook's sheet deleted", function()
  local dir, path, db
  before_each(function()
    dir = helpers.tmpdir()
    path = dir .. "/b.xlsx"
  end)
  after_each(function()
    if db then
      db:close()
      db = nil
    end
    helpers.rmdir(dir)
  end)

  local function open(o)
    local file = assert(io.open(path, "wb"))
    file:write(W.make(o))
    file:close()
    db = assert(flatql.open(path))
  end
  local function part(name)
    local file = assert(io.open(path, "rb"))
    local bytes = file:read("*a")
    file:close()
    return (zip.data(assert(zip.read(bytes)), name))
  end
  local function run(...)
    for _, sql in ipairs({ ... }) do
      local ok, err = db:exec(sql)
      assert(ok, err and err.message)
    end
  end
  local function fails(sql)
    local ok, err = db:exec(sql)
    assert(not ok, "no error: " .. sql)
    return assert(err).message
  end
  local function all(sql)
    local out = {}
    for row in db:rows(sql) do
      local t = {}
      for i = 1, #row do
        t[i] = tostring(row[i])
      end
      out[#out + 1] = table.concat(t, "|")
    end
    return out
  end
  -- The formulas of a sheet, each with its cell.
  local function formulas(n)
    local out = {}
    for ref, text in
      part(("xl/worksheets/sheet%d.xml"):format(n)):gmatch('<c r="(%u+%d+)"[^>]*><f[^>]*>([^<]*)')
    do
      out[#out + 1] = ref .. "=" .. text
    end
    return table.concat(out, " ")
  end

  it("moves the rows below up, blank ones too, and renames their cells in formulas", function()
    open({
      sheets = {
        {
          name = "a",
          rows = {
            { "id", "n", "twice" },
            { 1, 10, f("B2*2", 20) },
            { 2, 20, f("B3*2", 40) },
            { r = 5, 3, 30, f("SUM(B$2:B5)", 60) },
            { r = 9, 4, 40, f("B5+B3", 50) },
          },
        },
        { name = "b", rows = { { "x" }, { f("a!B9", 40) }, { f("SUM(a!B2:B9)+B9", 100) } } },
      },
    })
    assert.are.same({ "40.0", "100.0" }, all("SELECT x + 0.0 FROM b"))
    run("DELETE FROM a WHERE id = 2")
    assert.are.equal("C2=B2*2 C4=SUM(B$2:B4) C8=B4+#REF!", formulas(1))
    assert.are.equal("A2=a!B8 A3=SUM(a!B2:B8)+B9", formulas(2))
    assert.are.same({ "1|10", "3|30", "4|40" }, all("SELECT id, n FROM a"))
    -- The same handle goes on, on both sheets; so does a new one.
    run("INSERT INTO a (id, n) VALUES (5, 50)", "DELETE FROM a WHERE id IN (1, 3)")
    assert.are.same({ "4|40", "5|50" }, all("SELECT id, n FROM a"))
    assert.are.equal("A2=a!B6 A3=SUM(a!B2:B6)+B9", formulas(2))
    db:close()
    db = assert(flatql.open(path))
    assert.are.same({ "4|40", "5|50" }, all("SELECT id, n FROM a"))
  end)

  it("deletes, adds and changes rows in one transaction, on sheets that name each other", function()
    open({
      sheets = {
        {
          name = "a",
          rows = { { "id", "v" }, { 1, f("b!A3", 2) }, { 2, f("b!A4", 3) }, { 3, 1 } },
        },
        {
          name = "b",
          rows = { { "id", "v" }, { 1, f("a!A4", 3) }, { 2, f("a!A3", 2) }, { 3, 1 } },
        },
      },
    })
    run(
      "BEGIN",
      "DELETE FROM a WHERE id = 1",
      "INSERT INTO a VALUES (4, 5)",
      "DELETE FROM b WHERE id = 1",
      "UPDATE b SET v = 9 WHERE id = 3",
      "COMMIT"
    )
    assert.are.equal("B2=b!A3", formulas(1))
    assert.are.equal("B2=a!A2", formulas(2))
    assert.are.same({ "2|3", "3|1", "4|5" }, all("SELECT * FROM a"))
    assert.are.same({ "2|2", "3|9" }, all("SELECT * FROM b"))
    run("BEGIN", "DELETE FROM a", "ROLLBACK")
    assert.are.equal("B2=b!A3", formulas(1))
    run("BEGIN", "DELETE FROM a", "INSERT INTO a VALUES (7, 8)", "COMMIT")
    assert.are.same({ "7|8" }, all("SELECT * FROM a"))
    assert.is_truthy(part("xl/worksheets/sheet1.xml"):find('<row r="2"[^>]*><c r="A2"'))
    assert.are.equal("B2=#REF!", formulas(2))
  end)

  it("writes a formula that cells share in each of them", function()
    open({
      sheets = {
        {
          name = "a",
          rows = {
            { "id", "n" },
            { 1, f("A2*$A$4", 3, ' t="shared" ref="B2:B5" si="0"') },
            { 2, '<c%s><f t="shared" si="0"/><v>6</v></c>' },
            { 3, '<c%s><f t="shared" si="0"/><v>9</v></c>' },
            { 4, '<c%s><f t="shared" si="0"/><v>12</v></c>' },
          },
        },
      },
    })
    run("DELETE FROM a WHERE id IN (1, 2)") -- the first of them has the formula
    assert.are.equal("B2=A2*$A$2 B3=A3*$A$2", formulas(1))
    assert.is_nil(part("xl/worksheets/sheet1.xml"):find("shared"))
  end)

  it("drops the order Excel computed formulas in, which names cells", function()
    open({
      sheets = { { name = "a", rows = { { "id", "n" }, { 1, 5 }, { 2, f("A3*2", 4) } } } },
      parts = { ["xl/calcChain.xml"] = '<calcChain><c r="B3" i="1"/></calcChain>' },
      types = { ["xl/calcChain.xml"] = "calcChain" },
      rels = '<Relationship Id="calc" Type="http://schemas.openxmlformats.org/officeDocument/'
        .. '2006/relationships/calcChain" Target="calcChain.xml"/>',
    })
    assert.is_truthy(part("xl/_rels/workbook.xml.rels"):find("calcChain", 1, true))
    run("UPDATE a SET n = 6 WHERE id = 1") -- no cell moves: it stays
    assert.is_truthy(part("xl/calcChain.xml"))
    run("DELETE FROM a WHERE id = 1")
    assert.are.equal("B2=A2*2", formulas(1))
    assert.is_nil(part("xl/calcChain.xml"))
    assert.is_nil(part("xl/_rels/workbook.xml.rels"):find("calcChain", 1, true))
    assert.is_nil(part("[Content_Types].xml"):find("calcChain", 1, true))
    assert.is_truthy(part("xl/workbook.xml"):find('fullCalcOnLoad="1"', 1, true))
    run("DELETE FROM a")
    assert.are.same({}, all("SELECT * FROM a"))
  end)

  it("keeps an array formula whole", function()
    open({
      sheets = {
        {
          name = "a",
          rows = {
            { "id", "n" },
            { 1, 5 },
            { 2, f("A3:A4*2", 4, ' t="array" ref="B3:B4"') },
            { 3, 6 },
            { 4, 7 },
          },
        },
      },
    })
    local before = part("xl/worksheets/sheet1.xml")
    run("BEGIN")
    assert.are.equal(
      "cannot delete a part of the array formula B3:B4 of sheet a",
      fails("DELETE FROM a WHERE id = 3")
    )
    run("COMMIT") -- the transaction goes on
    assert.are.equal(before, part("xl/worksheets/sheet1.xml"))
    run("DELETE FROM a WHERE id = 1")
    assert.is_truthy(part("xl/worksheets/sheet1.xml"):find('ref="B2:B3">A2:A3*2<', 1, true))
    run("DELETE FROM a WHERE id IN (2, 3)")
    assert.are.same({ "4|7" }, all("SELECT * FROM a"))
  end)

  it("moves what else names cells of the sheet", function()
    open({
      sheets = {
        {
          name = "My a",
          rows = { { "id", "n" }, { 1, 1 }, { 2, 2 }, { 3, 3 }, { 4, 4 }, { 5, 5 } },
          after = '<mergeCells count="3"><mergeCell ref="D2:E3"/><mergeCell ref="D4:E4"/>'
            .. '<mergeCell ref="D5:D6"/></mergeCells>'
            .. '<conditionalFormatting sqref="A3 A4:B4 B2:B6"><cfRule type="expression" priority="1">'
            .. "<formula>$A2&gt;$B$5</formula></cfRule></conditionalFormatting>"
            .. '<conditionalFormatting sqref="A4"><cfRule type="expression" priority="2">'
            .. "<formula>TRUE</formula></cfRule></conditionalFormatting>"
            .. '<dataValidations count="2"><dataValidation type="list" sqref="A4">'
            .. '<formula1>"x"</formula1></dataValidation><dataValidation type="list" sqref="A5">'
            .. "<formula1>$B$2:$B$6</formula1></dataValidation></dataValidations>"
            .. '<hyperlinks><hyperlink ref="A6" location="\'My a\'!B5"/></hyperlinks>',
        },
        { name = "b", rows = { { "x" }, { 1 } } },
      },
      workbook = "<definedNames><definedName name=\"all\">'My a'!$A$1:$B$6</definedName>"
        .. "<definedName name=\"one\">'My a'!$A$4</definedName>"
        .. '<definedName name="other">b!$A$4</definedName></definedNames>',
    })
    run('DELETE FROM "My a" WHERE id = 3')
    local text = part("xl/worksheets/sheet1.xml")
    for _, s in ipairs({
      '<mergeCells count="2"><mergeCell ref="D2:E3"/><mergeCell ref="D4:D5"/></mergeCells>',
      '<conditionalFormatting sqref="A3 B2:B5">',
      "<formula>$A2&gt;$B$4</formula>",
      '<dataValidations count="1"><dataValidation type="list" sqref="A4">',
      "<formula1>$B$2:$B$5</formula1>",
      '<hyperlink ref="A5" location="\'My a\'!B4"/>',
    }) do
      assert.is_truthy(text:find(s, 1, true), s .. "\n" .. text)
    end
    assert.is_nil(text:find("TRUE", 1, true))
    text = part("xl/workbook.xml")
    assert.is_truthy(text:find("\">'My a'!$A$1:$B$5<", 1, true))
    assert.is_truthy(text:find('"one">#REF!<', 1, true))
    assert.is_truthy(text:find('"other">b!$A$4<', 1, true))
  end)

  it("moves notes with their cells, whatever wrote their shapes", function()
    local note = '<ns1:shape xmlns:ns1="urn:schemas-microsoft-com:vml"><ns2:ClientData '
      .. 'ObjectType="Note"><ns2:Anchor>1, 15, %d, 2, 3, 15, %d, 4</ns2:Anchor><ns2:Row>%d</ns2:Row>'
      .. "<ns2:Column>0</ns2:Column></ns2:ClientData></ns1:shape>"
    local vml = '<xml><ns0:shapelayout xmlns:ns0="urn:schemas-microsoft-com:office:office"/>'
    open({
      sheets = {
        {
          name = "a",
          rows = { { "id" }, { 1 }, { 2 }, { 3 } },
          after = '<legacyDrawing r:id="v"/>',
          rels = { { "c", "comments", "../comments1.xml" }, { "v", "vmlDrawing", "../n.vml" } },
        },
      },
      parts = {
        ["xl/comments1.xml"] = '<comments xmlns="http://schemas.openxmlformats.org/spreadsheetml/'
          .. '2006/main"><authors><author>x</author></authors><commentList><comment ref="A3" '
          .. 'authorId="0"><text><t>two</t></text></comment><comment ref="A4" authorId="0"><text>'
          .. "<t>three</t></text></comment></commentList></comments>",
        ["xl/n.vml"] = vml .. note:format(1, 4, 2) .. note:format(2, 5, 3) .. "</xml>",
      },
      types = {},
    })
    run("DELETE FROM a WHERE id = 2")
    local text = part("xl/comments1.xml")
    assert.is_truthy(
      text:find('<commentList><comment ref="A3" authorId="0"><text><t>three', 1, true)
    )
    assert.is_nil(text:find("two", 1, true))
    assert.are.equal(vml .. note:format(2, 5, 2) .. "</xml>", part("xl/n.vml"))
  end)

  -- An Excel table at B2, its total in row 5, and a sum under it.
  local function under(beside)
    open({
      sheets = {
        {
          name = "a",
          rows = {
            {},
            { false, "id", "n" },
            { false, 1, 10, beside or false },
            { false, 2, 20 },
            { false, "Total", f("SUM(C3:C4)", 30) },
            { r = 7, false, "x", f("C5+SUM(D3:D4)+SUM(C3:C3)", 30) },
          },
          after = '<tableParts count="1"><tablePart r:id="rId1"/></tableParts>',
          rels = { { "rId1", "table", "../tables/table1.xml" } },
        },
        { name = "b", rows = { { "s" }, { f("SUM(a!C3:C4)", 30) } } },
      },
      parts = { ["xl/tables/table1.xml"] = TABLE },
      types = {
        ["xl/tables/table1.xml"] = "table",
      },
    })
  end

  it("adds rows above an Excel table's total, which counts them", function()
    under()
    run("INSERT INTO a VALUES (3, 30), (4, 40)")
    assert.are.equal("C7=SUM(C3:C6) C9=C7+SUM(D3:D4)+SUM(C3:C3)", formulas(1))
    assert.are.equal("A2=SUM(a!C3:C6)", formulas(2))
    assert.is_truthy(part("xl/tables/table1.xml"):find('ref="B2:C7" .-<autoFilter ref="B2:C6"'))
    assert.are.same({ "1|10", "2|20", "3|30", "4|40" }, all("SELECT * FROM a"))
    run("DELETE FROM a WHERE id < 4")
    assert.are.equal("C4=SUM(C3:C3) C6=C4+SUM(#REF!)+SUM(#REF!)", formulas(1))
    run("DELETE FROM a") -- Excel wants a row in it, blank
    assert.is_truthy(part("xl/tables/table1.xml"):find('ref="B2:C4" .-<autoFilter ref="B2:C3"'))
    assert.are.same({}, all("SELECT * FROM a"))
    run("INSERT INTO a VALUES (9, 90)")
    assert.are.equal("C4=SUM(C3:C3) C6=C4+SUM(#REF!)+SUM(#REF!)", formulas(1))
    assert.are.same({ "9|90" }, all("SELECT * FROM a"))
  end)

  it("deletes no row with a value beside its Excel table", function()
    under("mine")
    run("BEGIN")
    assert.are.equal(
      "cannot delete row 3 of sheet a: cell D3, beside its table, has a value",
      fails("DELETE FROM a WHERE id = 1")
    )
    run("DELETE FROM a WHERE id = 2", "COMMIT")
    assert.are.same({ "1|10" }, all("SELECT * FROM a"))
  end)
end)
