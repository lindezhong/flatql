-- Workbooks read: their sheets, the values of cells as each program writes them (shared, inline
-- and computed strings, numbers, booleans, dates by their formats, errors), what makes a sheet a
-- table and what does not.
local book = require("flatql.codec.xlsx.book")
local sheet = require("flatql.codec.xlsx.sheet")
local styles = require("flatql.codec.xlsx.styles")
local xml = require("flatql.codec.xlsx.xml")
local zip = require("flatql.codec.zip")
local T = require("flatql.types")
local W = require("spec.xlsxbook")

-- A table's values as text, the type of each: "integer:1".
local function shown(t)
  local out = {}
  for i, row in ipairs(t.rows) do
    local cells = {}
    for k, c in ipairs(t.columns) do
      local v = row[c]
      cells[k] = v == T.NULL and "NULL" or T.typeof(v) .. ":" .. tostring(T.totext(v))
    end
    out[i] = table.concat(cells, " | ")
  end
  return out
end

local function read(o, name)
  local b = book.open(W.make(o), "t.xlsx")
  local s = name and b.by_name[name] or b.sheets[1]
  local t, why, blank = b:decode(s)
  return t, why, blank
end

local function rows(list, more)
  local o = more or {}
  o.sheets = { { name = "t", rows = list } }
  return read(o)
end

local function err(f, ...)
  local ok, e = pcall(f, ...)
  assert.is_false(ok)
  return e.code .. " " .. e.message
end

describe("codec/xlsx", function()
  it("names columns and places", function()
    for n, s in pairs({
      [1] = "A",
      [26] = "Z",
      [27] = "AA",
      [702] = "ZZ",
      [703] = "AAA",
      [16384] = "XFD",
    }) do
      assert.are.equal(s, sheet.letters(n))
      assert.are.equal(n, sheet.column(s))
    end
    assert.are.same({ 2, 7 }, { sheet.place("$B$7") })
    assert.are.same({ 1, 1, 3, 5 }, { sheet.area("A1:C5") })
  end)

  it("reads the values of cells", function()
    local t = assert(rows({
      { "a", "b", "c", "d" },
      { 1, "x", true, 1.5 },
      { -7, " y ", '<c%s t="b"><v>0</v></c>', 0.1 + 0.2 },
      { 9007199254740991, "<&>", "<c%s><v>8.1999999999999993</v></c>", "<c%s><v>1E+15</v></c>" },
      {
        '<c%s t="inlineStr"><is><t>in</t></is></c>',
        '<c%s t="inlineStr"><is><r><t>r</t></r><r><rPr><b/></rPr><t xml:space="preserve">un </t></r></is></c>',
        '<c%s t="str"><f>A1&amp;"x"</f><v>ax</v></c>',
        "<c%s><f>1+1</f><v>2</v></c>",
      },
      {
        '<c%s t="inlineStr"><is><t></t></is></c>',
        '<c%s t="str"><v>a_x000D_b</v></c>',
        '<c%s t="e"><v>#N/A</v></c>',
        false,
      },
    }))
    assert.are.same({ "a", "b", "c", "d" }, t.columns)
    assert.are.same({
      "integer:1 | text:x | boolean:true | decimal:1.5",
      "integer:-7 | text: y  | boolean:false | decimal:0.30000000000000004",
      "integer:9007199254740991 | text:<&> | decimal:8.2 | integer:1000000000000000",
      "text:in | text:run  | text:ax | integer:2",
      "text: | text:a\rb | NULL | NULL",
    }, shown(t))
  end)

  it("reads dates by their formats, in both date systems", function()
    local list = {
      { "d", "t", "ts", "h", "c" },
      {
        '<c%s s="1"><v>45658</v></c>',
        '<c%s s="2"><v>0.5</v></c>',
        '<c%s s="3"><v>45658.75</v></c>',
        '<c%s s="4"><v>1.5</v></c>',
        '<c%s s="6"><v>61</v></c>',
      },
      {
        '<c%s s="1"><v>45658.25</v></c>',
        '<c%s s="2"><v>0.99999999999</v></c>',
        '<c%s s="3"><v>45658.000011574</v></c>',
        '<c%s s="4"><v>1</v></c>',
        '<c%s s="6"><v>1</v></c>',
      },
      { '<c%s s="1"><v>60</v></c>', '<c%s s="1"><v>-1</v></c>', '<c%s s="1"/>', 1, 1 },
    }
    assert.are.same({
      "date:2025-01-01 | time:12:00:00 | timestamp:2025-01-01 18:00:00 | decimal:1.5 | date:1900-03-01",
      "timestamp:2025-01-01 06:00:00 | timestamp:1900-01-01 00:00:00 | timestamp:2025-01-01 00:00:01"
        .. " | integer:1 | date:1900-01-01",
      "integer:60 | integer:-1 | NULL | integer:1 | integer:1",
    }, shown((assert(rows(list)))))
    local t =
      assert(rows({ { "d" }, { '<c%s s="1"><v>0</v></c>' }, { '<c%s s="1"><v>44196</v></c>' } }, {
        pr = 'date1904="1"',
      }))
    assert.are.same({ "date:1904-01-01", "date:2025-01-01" }, shown(t))
  end)

  it("knows formats of dates from those of numbers", function()
    local kinds = {
      ["General"] = "nil",
      ["0.00"] = "nil",
      ["0.00E+00"] = "nil",
      ['#,##0.00 "days"'] = "nil",
      ["[Red]0"] = "nil",
      ["[h]:mm:ss"] = "nil",
      ["@"] = "nil",
      ["yyyy-mm-dd"] = "date",
      ["[$-409]d-mmm-yy;@"] = "date",
      ["mmmm"] = "date",
      ['yyyy"年"m"月"d"日"'] = "date",
      ["h:mm AM/PM"] = "time",
      ["mm:ss.0"] = "time",
      ["yyyy\\-mm\\-dd hh:mm:ss"] = "timestamp",
    }
    for code, kind in pairs(kinds) do
      assert.are.equal(kind, tostring(styles.kind_of(code)), code)
    end
  end)

  it("takes the first row with a value as the names, and passes over blank rows", function()
    local t = assert(rows({
      { r = 3, false, "a", 2024 },
      { r = 4, false, 1, 2 },
      { r = 5, false, '<c%s s="1"/>' },
      { r = 9, false, false, 3 },
    }))
    assert.are.same({ "a", "2024" }, t.columns)
    assert.are.same({ "integer:1 | integer:2", "NULL | integer:3" }, shown(t))
    assert.are.same({ 4, 9 }, t.at)
  end)

  it("reads cells and rows without their references", function()
    local t = assert(read({
      sheets = {
        {
          name = "t",
          xml = '<worksheet xmlns="x"><sheetData><row><c t="str"><v>a</v></c><c t="str"><v>b</v></c></row>'
            .. '<row><c/><c><v>5</v></c></row><row r="7"><c><v>6</v></c></row></sheetData></worksheet>',
        },
      },
    }))
    assert.are.same({ "NULL | integer:5", "integer:6 | NULL" }, shown(t))
    assert.are.same({ 2, 7 }, t.at)
  end)

  it("reads parts whose elements have a prefix", function()
    local t = assert(read({
      sheets = {
        {
          name = "t",
          xml = '<?xml version="1.0"?><x:worksheet xmlns:x="'
            .. xml.MAIN
            .. '"><x:sheetData><x:row r="1">'
            .. '<x:c r="A1" t="str"><x:v>a</x:v></x:c></x:row><x:row r="2"><x:c r="A2"><x:v>5</x:v></x:c>'
            .. "</x:row></x:sheetData></x:worksheet>",
        },
      },
    }))
    assert.are.same({ "integer:5" }, shown(t))
  end)

  it("says why a sheet is no table", function()
    local function why(list)
      local t, reason, blank = rows(list)
      assert.is_nil(t)
      return reason .. (blank and " (blank)" or "")
    end
    assert.are.equal("it is empty (blank)", why({}))
    assert.are.equal("it is empty (blank)", why({ { '<c%s s="1"/>' } }))
    assert.are.equal("B1, a column's name, is empty", why({ { "a", false, "c" } }))
    assert.are.equal("A1 and C1 both name a column A", why({ { "a", "b", "A" } }))
    assert.are.equal(
      "C3 has a value, but C1 names no column",
      why({ { "a", "b" }, { 1 }, { 1, 2, 3 } })
    )
    assert.are.equal(
      "the formula in A2 has no value: open the workbook in Excel and save it",
      why({ { "a" }, { "<c%s><f>1+1</f></c>" } })
    )
  end)

  it("takes an Excel table's columns and rows, not its totals nor what is around it", function()
    local o = {
      sheets = {
        {
          name = "t",
          rows = {
            { "A report", false, false, false, "x" },
            { false, "id", "n", false, "y" },
            { false, 1, 10 },
            { false, 2, 20, false, "z" },
            { false, "Total", 30 },
            { "note" },
          },
          rels = { { "rId1", "table", "../tables/table1.xml" } },
          after = '<tableParts count="1"><tablePart r:id="rId1"/></tableParts>',
        },
      },
      parts = {
        ["xl/tables/table1.xml"] = W.table(1, "T1", "B2:C5", { "id", "n" }, ' totalsRowCount="1"'),
      },
      types = { ["xl/tables/table1.xml"] = "table" },
    }
    local t = assert(read(o))
    assert.are.same({ "id", "n" }, t.columns)
    assert.are.same({ "integer:1 | integer:10", "integer:2 | integer:20" }, shown(t))
    o.parts["xl/tables/table1.xml"] =
      W.table(1, "T1", "B2:C5", { "id", "n" }, ' headerRowCount="0"')
    assert.are.same({ nil, "its Excel table T1 has no header row" }, { read(o) })
  end)

  it("lists sheets in their order, chart sheets and hidden ones too", function()
    local b = book.open(W.make({
      sheets = { { name = "B & C" }, { name = "a", state = "hidden" } },
    }))
    assert.are.equal("B & C", b.sheets[1].name)
    assert.is_true(b.by_name.a.hidden)
    b.sheets[2].part = nil
    assert.are.same({ nil, "it is a chart" }, { b:decode(b.sheets[2]) })
    assert.are.same({ false, "it is empty", true }, { b:check(b.sheets[1]) })
  end)

  it("refuses what is no workbook", function()
    assert.are.equal(
      "CORRUPT not a workbook: not a ZIP archive, or cut short",
      err(book.open, "a,b\n1,2\n")
    )
    assert.are.equal(
      "CORRUPT not an .xlsx workbook: one with a password, or of Excel's format before 2007",
      err(book.open, "\208\207\17\224\161\177\26\225" .. ("\0"):rep(100))
    )
    assert.are.equal(
      "CORRUPT not a workbook: it has no xl/workbook.xml",
      err(book.open, zip.write(nil, { a = "b" }, { "a" }))
    )
    local s = W.make({ sheets = { { name = "t", rows = { { "a" }, { 1 } } } } })
    local at = assert(zip.read(s)).by_name["xl/worksheets/sheet1.xml"].at
    local b = book.open(s:sub(1, at + 20) .. "\255\255" .. s:sub(at + 23))
    assert.is_truthy(err(b.decode, b, b.sheets[1]):find("^CORRUPT xl/worksheets/sheet1.xml: "))
  end)

  it("escapes a cell's text and reads it back", function()
    for _, s in ipairs({ "a<b>&\"'", "\1\31\127", "_x0041_", "_x_x0041_x", "a\r\nb\tc", "é中" }) do
      assert.are.equal(s, xml.cell_text(xml.of_text(s)))
    end
    assert.are.equal("_x0001_", xml.of_text("\1"))
    assert.are.equal("_x005F_x0041_", xml.of_text("_x0041_"))
    assert.are.equal(
      '<c r="B2" s="1"/>',
      xml.set_attr('<c r="A1" s="1"/>', "r", "B2"):gsub("  ", " ")
    )
    assert.are.equal('<c s="1">', xml.set_attr("<c>", "s", 1))
    assert.are.equal("<c>", xml.set_attr('<c s="1">', "s", nil))
  end)
end)
